# Traspaso: kernel propio de TISMA OS (sesión «kernel»)

Documento para continuar este trabajo en una sesión local (Claude Code en tu equipo) o para probarlo a mano.
Resume qué se hizo, dónde está, cómo se prueba y qué falta. Rama: **`kernel-experimentos`**.

---

## 1. Objetivo y reglas

**Objetivo del usuario:** un kernel lo más propio posible, con el máximo rendimiento general, y como prioridad
**compatibilidad 100 % con Linux**: mismos drivers, mismos programas. Se logra con Linux estable como base y
piezas propias encima: configuración, Rust, planificador, ranuras intercambiables y VM de análisis.

**Reglas que no se negocian:**
- **La seguridad es lo primero:** nunca desactivar mitigaciones de CPU; se mantienen lockdown (integrity) y la
  firma obligatoria de módulos.
- **Claves y certificados:** la clave privada de Secure Boot (MOK) nunca va al repositorio ni al chat; se crea en
  el equipo y queda en `/root/tisma-mok`. El CA del proxy de construcción nunca va en una ISO.
- **Comunicación:** responder al usuario en español, simple y corto.
- **Commits y PRs:** sin identificadores de modelo en los commits; no abrir PRs sin pedido.
- **Ramas:** no commitear en `ccr-8ab6bd04-4px8f0`, la rama de la sesión principal, que es dueña del espacio de
  usuario: Escudo, centinela, la ISO y las apps. Trabajar en ramas propias.
- **Estilo del código:** «al estilo Marlin», según `CLAUDE.md`. Los comentarios y la documentación del código van
  en **inglés**; los textos que ve el usuario, en español. Se aplica al código nuevo y a lo que se toque.

**Equipo de prueba:** ThinkPad A275, con AMD A12 (Bristol Ridge/Excavator; las parejas de núcleos comparten FPU
y L2), gráfica amdgpu DCE 11, 16 GB en un solo canal a ~7 GB/s, Debian trixie y KDE Plasma 6. Hoy arranca con
el kernel firmado de Debian.

---

## 2. Qué hay en la rama `kernel-experimentos`

### 2.1 Kernel (Linux 7.3.4)

| Pieza | Archivo | Qué hace |
|---|---|---|
| Rust en el kernel | `kernel/fragments/80-rust.config` | `CONFIG_RUST`. El binder de Android (Waydroid) es la versión en Rust, que sustituye a la de C e incluye su binderfs. |
| Rendimiento por vatio | `kernel/fragments/90-eficiencia.config` | NO_HZ_IDLE, preempción lazy, RCU lazy en todas las CPU, workqueues eficientes, cpuidle «teo» (único), SATA LPM 3 y ahorro de audio HDA a 1 s. |
| Requisitos de sched_ext | `30-telemetry.config`, `40-modular.config` | FUNCTION_TRACER con DYNAMIC_FTRACE y KALLSYMS_ALL, ambos como en Debian. `/proc/kallsyms` sigue oculto por `kptr_restrict=2`. |
| Script de compilación | `kernel/build-kernel.sh` | Exige la cadena de Rust; versión 7.3.4 por defecto; depuración comprimida en `generic`; aviso de espacio; perfil nuevo `analisis`. |

Perfiles: `minimal` (VM), `generic` (config de Debian + fragmentos: hardware real), `analisis` (VM de Escudo)
y `tailored`.

### 2.2 `tisma-ranuras` — piezas intercambiables en marcha (`kernel/ranuras/`, Rust sin dependencias)

Ranuras: `planificador` (eevdf o scx_*), `frecuencia`, `reposo`, `disco`, `red`, `compresion`, `memoria`,
`paginas` (THP de 2 MB) y `paginas_medianas` (mTHP de 16 kB a 1 MB).

Cómo trabaja:
- Las opciones se leen del propio kernel (vocabulario cerrado).
- Cada cambio se verifica, y el planificador debe tomar el control y seguir activo.
- `aplicar` es todo o nada, y `revertir` vuelve al estado original.
- No toca seguridad.
- Los planificadores solo se aceptan desde `/usr/bin`, `/usr/sbin` y `/usr/local/sbin`.

### 2.3 `scx_tisma` — planificador propio (`kernel/planificador/`)

Es `scx_bpfland` (sched-ext/scx v1.1.4, GPL-2.0) más una **clase de fondo**:
- Las tareas de `background.slice`, `tisma-segundo-plano.slice` y `tisma-fondo.slice` solo usan la CPU sobrante.
- El primer plano les quita la CPU al instante.
- Una tarea de fondo que espera más de 250 ms pasa delante una vez.

Se compila con `kernel/planificador/compilar.sh`, que necesita **clang ≥ 20**: con 18 y 19 el verificador lo
rechaza (probado).

### 2.4 VM de análisis de Escudo (`kernel/analisis/`, `rootfs/usr/lib/tisma/init-analisis`)

- **VM rápida:** microvm con el kernel `analisis` (sin módulos ni BPF), el squashfs como raíz y sin systemd.
- **VM precalentada:** foto de la memoria que se restaura en ~0,1 s. La semilla nueva más RNDRESEEDCRNG evita que
  todos los análisis compartan el estado aleatorio.
- **Muestra por discos con número de serie,** sin 9p: lectura y escritura directas, sin caché.
- **Cloud Hypervisor** (VMM en Rust) como alternativa a QEMU: `compilar-ch.sh` (v54.1 fijada) y la prueba
  `tests/analisis-ch-test.py`. **Necesita KVM: sin probar.**
- La sesión principal ya integró la microvm y la precalentada (rama `kernel-analisis`); la VM se descarga aparte,
  no va en la ISO.

### 2.5 Para armarlo en tu equipo

`kernel/armar-local.sh` reúne todos los pasos: comprobar, dependencias, rust, kernel, planificador, ranuras,
clave, instalar y verificar.

---

## 3. Resultados medidos (VM sin KVM, emulación TCG)

| Prueba | Resultado |
|---|---|
| Kernel generic 7.3.4 | Arranca con lockdown, firma de módulos obligatoria, todas las mitigaciones, LSM completos, binder en Rust (transacción entre procesos), sched_ext y scx_lavd |
| Páginas medianas | 64 MB de memoria normal: 1024 páginas de 64 kB (o 32 de 2 MB con `paginas always`) |
| scx_tisma, 2 primer plano + 2 fondo en 2 CPU | primer plano 99 % / fondo ~0 % (eevdf y bpfland: 50/50) |
| scx_tisma, 1 primer plano + 2 fondo | 50 / 50 (eevdf: 33/66) |
| VM de análisis | clásica 15,2 s y 1,5 GB → microvm 6,8 s y 512 MB → precalentada 4,4–5,1 s (restauración 0,06–0,14 s) |

**Sin medir todavía:** rendimiento, vatios y batería en el A275. Las estimaciones son de ~0–10 % más batería
en uso ligero, ~5–15 % en IA local por las páginas de 64 kB y menos tirones en juegos.

---

## 4. Cómo reproducir las pruebas

Herramientas:
- **Compilar:** gcc, rustup (Rust ≥ 1.91), `rust-src`, `bindgen-cli`, libclang, pahole (dwarves), libdw-dev y
  clang ≥ 20 para BPF.
- **Pruebas:** qemu-system-x86, busybox-static y squashfs-tools.

Con KVM (`/dev/kvm`) todo va mucho más rápido que en la nube.

```sh
# Kernel de prueba para VM y su prueba de arranque (protecciones, binder en Rust, ranuras, scx)
KERNEL_PROFILE=minimal ./kernel/build-kernel.sh
(cd kernel/ranuras && RUSTFLAGS="-C target-feature=+crt-static" cargo build --release --target x86_64-unknown-linux-gnu)
./kernel/planificador/compilar.sh          # también deja scx_bpfland si se compila: cargo build -p scx_bpfland
RANURAS_BIN=kernel/ranuras/target/x86_64-unknown-linux-gnu/release/tisma-ranuras \
SCX_BIN=build/scx/target/release/scx_lavd ./tests/qemu-boot-test.sh build/linux-7.3.4/arch/x86/boot/bzImage

# Reparto de CPU primer plano / fondo
./tests/planificador-test.sh <bzImage> <.config> build/scx/target/release/scx_bpfland build/scx/target/release/scx_tisma

# VM de análisis (necesita un squashfs con Python, bubblewrap y strace; ver kernel/analisis/README.md)
KERNEL_PROFILE=analisis ./kernel/build-kernel.sh
DISCOS=1 python3 tests/analisis-vm-precalentada.py preparar <bzImage> <rootfs.sqfs> <foto>
DISCOS=1 python3 tests/analisis-vm-precalentada.py analizar <bzImage> <rootfs.sqfs> <foto> 10
python3 tests/analisis-ch-test.py preparar|analizar <cloud-hypervisor> <ch-remote> <bzImage> <rootfs.sqfs> <dir>
```

Cada perfil reutiliza el mismo árbol `build/linux-7.3.4`. Cambiar de perfil recompila, y `make clean` libera
espacio.

---

## 5. Pendiente

1. **Probar en el A275:** `kernel/armar-local.sh todo`, luego `verificar`, y medir Debian frente a TISMA, sin y
   con `scx_tisma`, en reposo, vídeo, un juego, IA local y con una tarea de fondo.
2. **Comprobar `scx_tisma` compilado con clang 21** (trixie-backports): solo se probó con 20.
3. **Probar Cloud Hypervisor con KVM:** `tests/analisis-ch-test.py`.
4. **Compilar el kernel con Clang + ThinLTO + CFI:** más seguridad y algo de rendimiento.
5. **Decidir el ahorro de audio HDA:** 1 s (actual) o 10 s (Debian). Con 1 s algún equipo puede hacer «clics».
6. **Auditoría de apps, pasada a la sesión principal; le toca aplicarla:**
   - Un solo Chromium para todas las apps de TISMA, en lugar de uno por app.
   - El análisis previo de Escudo en `tisma-segundo-plano.slice` con `CPUWeight=idle`.
7. **Futuro:** planificador que tenga en cuenta las parejas de núcleos que comparten FPU en Excavator, y unir a
   `main` lo que se apruebe.

---

## 6. Mensaje para empezar una sesión local

Pégalo como primer mensaje en Claude Code, dentro de una copia de esta rama:

> Continuamos el kernel propio de TISMA OS. Lee `CLAUDE.md` y `kernel/TRASPASO.md`: ahí están las reglas, lo hecho
> y lo pendiente. Trabaja en la rama `kernel-experimentos` (no en `ccr-8ab6bd04-4px8f0`). Este equipo es el
> ThinkPad A275 con KVM. Primero comprueba el estado con `./kernel/armar-local.sh comprobar` y dime qué falta
> para compilar e instalar el kernel; no cambies nada del sistema sin preguntarme. Respóndeme en español, simple
> y corto.
