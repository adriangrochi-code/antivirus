# Construir TISMA OS en tu equipo

Guía para armar la ISO de TISMA OS en tu propia computadora, sin GitHub Actions. Es la misma receta que usa la
compilación automática (`.github/workflows/iso.yml`).

## Qué necesitas

- **Debian 13 (trixie)** o Ubuntu 24.04 o más nuevo, de 64 bits. Puede ser una máquina virtual.
- **Disco libre:** unos **60 GB** (el sistema que se arma ocupa ~25 GB y el kernel otros ~15 GB mientras se compila).
- **Memoria:** 8 GB o más. Con 4 GB funciona, pero el kernel tarda mucho.
- **Internet:** se descargan ~3 GB de paquetes de Debian.
- **Tiempo:** de 1 a 3 horas según el equipo (lo más lento es compilar el kernel).
- Permisos de administrador (`sudo`).

## 1. Obtener el código

Con el archivo `tisma-os.bundle` (todo el repositorio con su historia):

```bash
git clone -b ccr-8ab6bd04-4px8f0 tisma-os.bundle tisma-os
cd tisma-os
```

O directamente desde GitHub:

```bash
git clone -b ccr-8ab6bd04-4px8f0 https://github.com/adriangrochi-code/antivirus.git tisma-os
cd tisma-os
```

## 2. Instalar las herramientas

```bash
sudo apt-get update
sudo apt-get install -y --no-install-recommends build-essential bc flex bison \
  libssl-dev libelf-dev libdw-dev dwarves debhelper debootstrap debian-archive-keyring squashfs-tools \
  xorriso grub-common grub-pc-bin grub-efi-amd64-bin mtools dosfstools sbsigntool librsvg2-bin rsync cpio \
  zstd python3-pip python3-pil python3-pytest git curl qemu-system-x86
```

## 3. Comprobar que todo funciona (opcional, 2 minutos)

```bash
make test
```

## 4. Compilar el kernel TISMA

```bash
make kernel-minimal BUILD_DIR="$PWD/build"
rm -rf build/linux-*/        # libera ~8 GB: solo hacen falta los .deb que quedaron en build/
```

## 5. Armar la ISO

```bash
sudo env BUILD_DIR="$PWD/build" TISMA_BORRAR_CHROOT=1 \
  ISO_NAME="tisma-os-local-amd64.iso" ./iso/build-iso.sh
```

La ISO queda en `build/tisma-os-local-amd64.iso`. Se graba en un USB igual que las de GitHub.

### Opciones útiles

Se agregan delante de `./iso/build-iso.sh`, dentro del `sudo env …`:

| Opción | Qué hace |
|---|---|
| `TISMA_SIN_COMPILAR=1` | Más rápido: no compila hardened_malloc, los planificadores sched_ext ni el motor ML de Escudo. |
| `TISMA_ISO_COMPLETA=1` | Mete todas las apps de todos los usos (ISO de 5–6 GB) para instalar sin internet. |
| `TISMA_BORRAR_CHROOT=0` | Conserva `build/chroot` para revisar el sistema armado (ocupa ~25 GB). |
| `TISMA_SB_KEY=… TISMA_SB_CERT=…` | Firma el kernel TISMA para Secure Boot con tu clave (`iso/crear-clave-secureboot.sh`). La clave privada nunca va al repositorio. |

### La VM de análisis de Escudo (opcional)

En GitHub se arma aparte y la ISO solo guarda su dirección. Para armarla en local:

```bash
make vm-analisis BUILD_DIR="$PWD/build"
```

Sin ella, Escudo analiza lo descargado con su aislamiento normal.

## 6. Probar la ISO sin USB (opcional)

```bash
qemu-system-x86_64 -enable-kvm -m 4096 -smp 2 -cdrom build/tisma-os-local-amd64.iso \
  -bios /usr/share/ovmf/OVMF.fd
```

(Para el firmware UEFI de la máquina virtual: `sudo apt-get install ovmf`.)

## Si algo falla

- **«No space left on device»:** falta disco. Borra `build/chroot` y `build/linux-*` y vuelve a empezar.
- **Se cortó a la mitad:** antes de repetir, comprueba que no quedó nada montado:
  `grep build/chroot /proc/mounts`. Si aparece algo, reinicia el equipo o desmonta con
  `sudo umount -R build/chroot`. **No borres `build/chroot` con cosas montadas.**
- **Detrás de un proxy de empresa:** `TISMA_BUILD_CA=/ruta/ca.pem` (se usa solo para construir, no va en la ISO).
