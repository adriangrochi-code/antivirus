#!/usr/bin/env bash
# =====================================================================================================
# armar-local.sh — build and install the experimental TISMA kernel on the user's own machine
# -----------------------------------------------------------------------------------------------------
# Purpose:  everything needed to try the TISMA kernel on real hardware (tested target: ThinkPad A275,
#           Debian trixie): build dependencies, Rust toolchain, the kernel itself (profile "generic":
#           Debian's configuration + TISMA fragments, every driver kept as a module), the scx_tisma
#           scheduler, the tisma-ranuras tool, Secure Boot signing with the user's own MOK key, and
#           installation next to the Debian kernel (which stays as a fallback in the GRUB menu).
# Fits in:  wraps kernel/build-kernel.sh, kernel/planificador/compilar.sh, kernel/ranuras and
#           iso/crear-clave-secureboot.sh. Nothing here is used by the ISO build.
# Units:    sizes in GiB, times in hours.
# Example:  ./kernel/armar-local.sh todo          # every step, asking before each system change
#           ./kernel/armar-local.sh kernel        # only (re)build the kernel packages
#
# Runs as a normal user; the steps that change the system call sudo and say so first.
# Security rules kept: CPU mitigations, lockdown and mandatory module signatures stay on; the Secure Boot
# private key is created on this machine, stored root-only, and never leaves it.
# =====================================================================================================
set -euo pipefail

# =====================================================================================================
# Configuration
# =====================================================================================================

# --- Repository paths ---
# Location of this checkout; every other path is derived from it.
REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

# --- Build directory ---
# Where sources are downloaded and compiled. Needs ~35 GiB free for the "generic" profile (all of Debian's
# drivers plus the debug information that BTF needs). Default: <repo>/build (ignored by git).
# Too small: the build stops half way with "No space left on device".
BUILD_DIR="${BUILD_DIR:-$REPO_DIR/build}"

# --- Kernel version ---
# Linux stable release to build. Default: the one pinned in config.mk (KERNEL_VERSION ?= …), which is the
# version the TISMA fragments were tested with. A newer patch of the same branch is fine; another branch may
# rename options (build-kernel.sh lists every option that did not apply).
KERNEL_VERSION="${KERNEL_VERSION:-$(sed -n 's/^KERNEL_VERSION[[:space:]]*?=[[:space:]]*//p' "$REPO_DIR/config.mk")}"

# --- Base configuration ---
# Debian kernel configuration the "generic" profile starts from. Default: the running kernel's config when it
# is a Debian kernel, otherwise the newest Debian one in /boot. Using the machine's own Debian config keeps
# 100 % of the drivers this machine already works with.
BASE_CONFIG="${BASE_CONFIG:-}"

# --- Parallel jobs ---
# Compiler processes at once. Default: number of CPUs. More than the CPU count gains nothing and needs more
# RAM (~1 GiB per job at the worst points). On the A275 (4 CPUs) the full build takes about 6–10 hours.
JOBS="${JOBS:-$(nproc)}"

# --- BPF compiler ---
# Clang used to compile the scheduler's BPF code. Must be version 20 or newer: with clang 18 and 19 the
# kernel's BPF verifier rejects scx_lavd/scx_tisma (tested). Debian trixie ships clang 21 in trixie-backports.
BPF_CLANG="${BPF_CLANG:-clang-21}"

# --- Secure Boot key directory ---
# Where the MOK key pair is created. Root-only (0700). The private key (tisma-mok.key) must never be copied to
# a repository, a chat or another machine; keep an offline backup, because losing it means re-enrolling a new
# key before kernels signed with it can boot.
MOK_DIR="${MOK_DIR:-/root/tisma-mok}"

# --- Install prefix for the scheduler tools ---
# scx_tisma and tisma-ranuras are installed here. Root-owned and outside the paths managed by dpkg;
# tisma-ranuras only accepts schedulers from /usr/bin, /usr/sbin and this directory.
INSTALL_DIR="/usr/local/sbin"

# =====================================================================================================
# Helpers
# =====================================================================================================

# --- Output ---
# Messages are for the user, so they are in Spanish.
info()  { printf '\033[1;36m[tisma]\033[0m %s\n' "$*"; }
warn()  { printf '\033[1;33m[tisma] AVISO:\033[0m %s\n' "$*" >&2; }
die()   { printf '\033[1;31m[tisma] ERROR:\033[0m %s\n' "$*" >&2; exit 1; }

# --- confirm "question" ---
# Asks before any change to the system. Returns 0 on yes. With TISMA_SI=1 (unattended runs) it answers yes.
confirm() {
    [[ "${TISMA_SI:-0}" == 1 ]] && return 0
    local answer
    read -r -p "$1 [s/N] " answer
    [[ "$answer" =~ ^[sSyY]$ ]]
}

# --- secure_boot_enabled ---
# True when the firmware booted with Secure Boot on (then the new kernel must be signed or it will not boot).
secure_boot_enabled() {
    command -v mokutil >/dev/null && mokutil --sb-state 2>/dev/null | grep -qi "SecureBoot enabled"
}

# --- kernel_release ---
# Release string of the packages build-kernel.sh produces (its LOCALVERSION for the generic profile).
kernel_release() { echo "${KERNEL_VERSION}-centinela-generic"; }

# =====================================================================================================
# Steps
# =====================================================================================================

# --- check: machine, system and free space ---
step_check() {
    [[ "$(uname -m)" == x86_64 ]] || die "Solo para equipos x86_64 (este es $(uname -m))."
    grep -q 'VERSION_CODENAME=trixie' /etc/os-release || warn "Probado en Debian trixie; este sistema es otro."
    [[ -n "$KERNEL_VERSION" ]] || die "No se pudo leer KERNEL_VERSION de config.mk."
    mkdir -p "$BUILD_DIR"
    # df -Pk: POSIX output in KiB; column 4 = available space
    local free_gib=$(( $(df -Pk "$BUILD_DIR" | awk 'NR==2 {print $4}') / 1024 / 1024 ))
    (( free_gib >= 40 )) || warn "Hay ${free_gib} GiB libres en $BUILD_DIR; hacen falta ~40 GiB."
    info "Equipo: $(cat /sys/devices/virtual/dmi/id/product_version 2>/dev/null || echo desconocido)," \
         "$(nproc) CPU, $(( $(awk '/MemTotal/ {print $2}' /proc/meminfo) / 1024 / 1024 )) GiB de RAM," \
         "kernel actual $(uname -r)."
    if secure_boot_enabled; then
        info "Arranque seguro ACTIVADO: el kernel nuevo se firmará con tu clave MOK."
    else
        info "Arranque seguro desactivado: no hace falta firmar (igual se puede)."
    fi
}

# --- dependencies: build tools from Debian (and clang 21 from trixie-backports) ---
step_dependencies() {
    local packages=(build-essential bc flex bison libssl-dev libelf-dev libdw-dev dwarves cpio zstd rsync
                    kmod debhelper gpgv curl git python3 pkg-config zlib1g-dev libzstd-dev libclang-dev
                    sbsigntool mokutil openssl rustup)
    # clang-21 only exists in trixie-backports (official Debian repository for newer versions)
    if ! apt-cache policy "$BPF_CLANG" 2>/dev/null | grep -q 'Candidate: [0-9]'; then
        if confirm "Falta $BPF_CLANG. ¿Activar el repositorio oficial trixie-backports para instalarlo?"; then
            sudo tee /etc/apt/sources.list.d/trixie-backports.sources >/dev/null <<'SOURCES'
Types: deb
URIs: http://deb.debian.org/debian
Suites: trixie-backports
Components: main
Signed-By: /usr/share/keyrings/debian-archive-keyring.gpg
SOURCES
            sudo apt-get update
        else
            die "Sin clang ≥ 20 no se puede compilar el planificador."
        fi
    fi
    info "Paquetes a instalar: ${packages[*]} $BPF_CLANG"
    confirm "¿Instalar estos paquetes con apt?" || die "Cancelado."
    sudo apt-get install -y "${packages[@]}"
    sudo apt-get install -y -t trixie-backports "$BPF_CLANG" 2>/dev/null || sudo apt-get install -y "$BPF_CLANG"
}

# --- rust: toolchain for the kernel's Rust code and for the scheduler (both need a recent rustc) ---
step_rust() {
    command -v rustup >/dev/null || die "Falta rustup (paso «dependencias»)."
    # Debian's own rustc is too old for scx (needs ≥ 1.91); rustup installs the current stable for this user
    rustup toolchain list | grep -q stable || rustup default stable
    rustup component add rust-src
    export PATH="$HOME/.cargo/bin:$PATH"
    # bindgen generates the Rust bindings for kernel C headers; --locked = exactly its published dependencies
    command -v bindgen >/dev/null || cargo install --locked bindgen-cli
    info "Rust: $(rustc --version), $(bindgen --version)"
}

# --- kernel: build the "generic" profile into Debian packages ---
step_kernel() {
    export PATH="$HOME/.cargo/bin:$PATH"
    if [[ -z "$BASE_CONFIG" ]]; then
        if [[ -f "/boot/config-$(uname -r)" && "$(uname -r)" == *deb* ]]; then
            BASE_CONFIG="/boot/config-$(uname -r)"
        else
            # newest Debian config present (sort -V orders version strings numerically)
            BASE_CONFIG="$(ls /boot/config-*deb* 2>/dev/null | sort -V | tail -n1)"
        fi
    fi
    [[ -f "$BASE_CONFIG" ]] || die "No encontré la configuración de un kernel de Debian en /boot."
    info "Compilando Linux $KERNEL_VERSION (perfil generic) sobre $BASE_CONFIG con $JOBS procesos."
    info "En el A275 tarda unas 6–10 horas: mejor conectado a la corriente y de noche."
    KERNEL_VERSION="$KERNEL_VERSION" KERNEL_PROFILE=generic BASE_CONFIG="$BASE_CONFIG" BUILD_DIR="$BUILD_DIR" \
        JOBS="$JOBS" "$REPO_DIR/kernel/build-kernel.sh"
}

# --- scheduler: scx_tisma (inside the pinned sched-ext/scx tree) ---
step_scheduler() {
    BUILD_DIR="$BUILD_DIR" BPF_CLANG="$BPF_CLANG" "$REPO_DIR/kernel/planificador/compilar.sh"
}

# --- ranuras: tisma-ranuras (Rust, no external dependencies) ---
step_ranuras() {
    export PATH="$HOME/.cargo/bin:$PATH"
    (cd "$REPO_DIR/kernel/ranuras" && cargo build --release --locked)
}

# --- secure boot key: create the MOK pair (once) and queue it for enrollment ---
step_key() {
    if sudo test -f "$MOK_DIR/tisma-mok.key"; then
        info "Ya existe una clave MOK en $MOK_DIR."
    else
        confirm "¿Crear tu clave de arranque seguro en $MOK_DIR (solo root puede leerla)?" || return 0
        sudo "$REPO_DIR/iso/crear-clave-secureboot.sh" "$MOK_DIR"
    fi
    # mokutil --test-key: is this certificate already enrolled in the firmware's MOK list?
    if sudo mokutil --test-key "$MOK_DIR/tisma-mok.der" 2>/dev/null | grep -qi "already enrolled"; then
        info "La clave ya está registrada en el firmware."
        return 0
    fi
    info "Ahora mokutil pide una contraseña de un solo uso. Al reiniciar aparece una pantalla azul (MokManager):"
    info "  «Enroll MOK» → «Continue» → «Yes» → esa contraseña → «Reboot»."
    sudo mokutil --import "$MOK_DIR/tisma-mok.der"
}

# --- install: kernel package (+ signature), scheduler and tisma-ranuras ---
step_install() {
    local release image
    release="$(kernel_release)"
    image="$(ls "$BUILD_DIR"/kernel-debs/linux-image-"$release"_*_amd64.deb 2>/dev/null | head -n1)"
    [[ -f "$image" ]] || die "No está el paquete del kernel (paso «kernel»)."
    confirm "¿Instalar el kernel $release? (el de Debian queda en el menú de arranque como respaldo)" ||
        die "Cancelado."
    sudo apt-get install -y "$image"
    if secure_boot_enabled || sudo test -f "$MOK_DIR/tisma-mok.key"; then
        sudo test -f "$MOK_DIR/tisma-mok.key" ||
            die "Arranque seguro activo y sin clave MOK: ejecuta primero «$0 clave»."
        # The kernel image is signed in place; its modules are already signed at build time with the build's
        # own key (embedded in the kernel), which lockdown and MODULE_SIG_FORCE require.
        sudo sbsign --key "$MOK_DIR/tisma-mok.key" --cert "$MOK_DIR/tisma-mok.crt" \
            --output "/boot/vmlinuz-$release" "/boot/vmlinuz-$release"
        info "Kernel firmado con tu clave MOK."
    fi
    local scx="$BUILD_DIR/scx/target/release/scx_tisma"
    local ranuras="$REPO_DIR/kernel/ranuras/target/release/tisma-ranuras"
    [[ -x "$scx" ]] && sudo install -m 0755 -o root -g root "$scx" "$INSTALL_DIR/scx_tisma"
    [[ -x "$ranuras" ]] && sudo install -m 0755 -o root -g root "$ranuras" "$INSTALL_DIR/tisma-ranuras"
    info "Listo. Reinicia; en GRUB, «Opciones avanzadas» permite elegir el kernel de Debian si hiciera falta."
}

# --- verify: what to look at after rebooting into the new kernel ---
step_verify() {
    info "Kernel: $(uname -r)"
    info "Lockdown: $(cat /sys/kernel/security/lockdown 2>/dev/null)"
    info "Firmas de módulos obligatorias: $(cat /sys/module/module/parameters/sig_enforce 2>/dev/null)"
    info "CPU sin mitigar: $(grep -l Vulnerable /sys/devices/system/cpu/vulnerabilities/* 2>/dev/null |
        xargs -rn1 basename | tr '\n' ' ')(vacío = todo mitigado)"
    command -v tisma-ranuras >/dev/null && sudo tisma-ranuras listar | cut -f1-3
    info "Para probar el planificador: sudo tisma-ranuras cambiar planificador scx_tisma"
    info "Para volver al de Linux:     sudo tisma-ranuras revertir"
}

# =====================================================================================================
# Main
# =====================================================================================================

usage() {
    cat <<'USO'
Uso: kernel/armar-local.sh <paso>
  comprobar     revisa el equipo, el espacio libre y el arranque seguro
  dependencias  instala lo necesario para compilar (pide confirmación)
  rust          prepara Rust y bindgen para tu usuario
  kernel        compila el kernel (6–10 h en el A275)
  planificador  compila scx_tisma
  ranuras       compila tisma-ranuras
  clave         crea tu clave de arranque seguro y la registra (una sola vez)
  instalar      instala y firma el kernel, el planificador y tisma-ranuras
  verificar     tras reiniciar con el kernel nuevo: comprueba que todo está activo
  todo          todos los pasos en orden (menos «verificar»)
USO
}

case "${1:-}" in
    comprobar)    step_check ;;
    dependencias) step_dependencies ;;
    rust)         step_rust ;;
    kernel)       step_check; step_kernel ;;
    planificador) step_scheduler ;;
    ranuras)      step_ranuras ;;
    clave)        step_key ;;
    instalar)     step_install ;;
    verificar)    step_verify ;;
    todo)
        step_check; step_dependencies; step_rust; step_kernel; step_scheduler; step_ranuras
        secure_boot_enabled && step_key
        step_install
        ;;
    *) usage; exit 1 ;;
esac
