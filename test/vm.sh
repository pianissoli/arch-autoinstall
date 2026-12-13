#!/usr/bin/env bash
# Headless QEMU/KVM test harness for install.sh using the official Arch ISO.
# Usage: test/vm.sh {fetch|minimal|full|wifi|interactive|firstlogin|verify|iso [ISO]}
set -Eeuo pipefail

REPO=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
CACHE=${ARCH_AUTOINSTALL_CACHE:-$HOME/.cache/arch-autoinstall}
ISO_DIR=$CACHE/iso
VM_DIR=$CACHE/vm
RUN_DIR=$CACHE/run
MIRROR=https://geo.mirror.pkgbuild.com/iso/latest
ISO=$ISO_DIR/archlinux-x86_64.iso
OVMF_CODE=/usr/share/edk2/x64/OVMF_CODE.4m.fd
OVMF_VARS_SRC=/usr/share/edk2/x64/OVMF_VARS.4m.fd
DISK=$VM_DIR/disk.qcow2
VARS=$VM_DIR/OVMF_VARS.4m.fd
SOCK=$RUN_DIR/serial.sock
HTTP_PORT=${HTTP_PORT:-8765}

log() { printf '[vm.sh %s] %s\n' "$(date +%H:%M:%S)" "$*"; }
die() { printf '[vm.sh] ERROR: %s\n' "$*" >&2; exit 1; }

QEMU_PID="" HTTP_PID=""
cleanup() {
    [ -z "$QEMU_PID" ] || kill "$QEMU_PID" 2>/dev/null || true
    [ -z "$HTTP_PID" ] || kill "$HTTP_PID" 2>/dev/null || true
}
trap cleanup EXIT

fetch_iso() {
    mkdir -p "$ISO_DIR"
    cd "$ISO_DIR"
    # Re-download only the small files; reuse the ISO if its checksum still matches.
    curl -fsSL -o sha256sums.txt "$MIRROR/sha256sums.txt"
    curl -fsSL -o archlinux-x86_64.iso.sig "$MIRROR/archlinux-x86_64.iso.sig"
    local want
    want=$(awk '$2=="archlinux-x86_64.iso" {print $1}' sha256sums.txt)
    [ -n "$want" ] || die "no checksum for archlinux-x86_64.iso in sha256sums.txt"
    if [ ! -f "$ISO" ] || [ "$(sha256sum "$ISO" | cut -d' ' -f1)" != "$want" ]; then
        log "Downloading ISO (~1.3 GB)"
        curl -fL --progress-bar -o "$ISO" "$MIRROR/archlinux-x86_64.iso"
    fi
    [ "$(sha256sum "$ISO" | cut -d' ' -f1)" = "$want" ] || die "sha256 mismatch; refusing to use ISO"
    pacman-key -v "$ISO.sig" >/dev/null 2>&1 || die "PGP signature verification failed; refusing to use ISO"
    log "ISO verified (sha256 + PGP)."
}

extract_boot() {
    local d=$RUN_DIR/boot
    rm -rf "$d"; mkdir -p "$d"
    bsdtar -xf "$ISO" -C "$d" arch/boot/x86_64/vmlinuz-linux arch/boot/x86_64/initramfs-linux.img \
        loader/entries/01-archiso-linux.conf
    KERNEL=$d/arch/boot/x86_64/vmlinuz-linux
    INITRD=$d/arch/boot/x86_64/initramfs-linux.img
    local opts
    opts=$(sed -n 's/^options[[:space:]]*//p' "$d/loader/entries/01-archiso-linux.conf")
    [ -n "$opts" ] || die "cannot read archiso options from the ISO"
    APPEND="$opts console=ttyS0,115200"
}

qemu_common() {
    QEMU_ARGS=(-enable-kvm -cpu host -m 4096 -smp 4 -machine q35
        -drive if=pflash,format=raw,readonly=on,file="$OVMF_CODE"
        -drive if=pflash,format=raw,file="$VARS"
        -drive file="$DISK",if=virtio,format=qcow2
        -nic user,model=virtio-net-pci
        -display none -monitor none
        -serial "unix:$SOCK,server=on,wait=off")
}

start_qemu() { # start_qemu [extra args...]
    rm -f "$SOCK"
    qemu-system-x86_64 "${QEMU_ARGS[@]}" "$@" &
    QEMU_PID=$!
}

run_case() {
    local name=$1 cfg=$2
    local t0=$SECONDS
    mkdir -p "$RUN_DIR" "$VM_DIR" "$CACHE/logs"
    fetch_iso
    extract_boot
    [ -r "$OVMF_CODE" ] || die "OVMF not found (install edk2-ovmf)"

    # Fresh VM disk and firmware variables for every run.
    rm -f "$DISK"
    qemu-img create -q -f qcow2 "$DISK" 40G
    cp "$OVMF_VARS_SRC" "$VARS"

    # Stage the files served to the guest (never the whole repo or the home dir).
    local serve=$RUN_DIR/serve
    rm -rf "$serve"; mkdir -p "$serve"
    cp "$REPO/install.sh" "$serve/install.sh"
    cp "$cfg" "$serve/config"
    VM_PASSWORD="pw$(head -c8 /dev/urandom | od -An -tx1 | tr -d ' \n')"
    export VM_PASSWORD
    sed "s/^PASSWORD=.*/PASSWORD=\"$VM_PASSWORD\"/" "$REPO/test/answers.example" >"$serve/answers"
    grep -q '^PASSWORD="pw' "$serve/answers" || die "failed to stage answers"
    [ -z "${PRE_SERVE:-}" ] || "$PRE_SERVE" "$serve"
    ( cd "$serve" && exec python3 -I -m http.server "$HTTP_PORT" --bind 127.0.0.1 >"$CACHE/logs/http.log" 2>&1 ) &
    HTTP_PID=$!

    local logbase=$CACHE/logs/$name-$(date +%Y%m%d-%H%M%S)
    export VM_USER VM_HOST
    VM_USER=$(sed -n 's/^USERNAME="\(.*\)"/\1/p' "$serve/answers")
    VM_HOST=$(sed -n 's/^HOSTNAME="\(.*\)"/\1/p' "$serve/answers")
    export VM_FULL=0
    [ "$name" = full ] && VM_FULL=1
    export VM_EXTRA=${VM_EXTRA:-}

    qemu_common
    log "Phase 1: installing from the ISO ($name)"
    start_qemu -cdrom "$ISO" -kernel "$KERNEL" -initrd "$INITRD" -append "$APPEND"
    python3 -I "$REPO/test/run-install.py" "${SCENARIO:-install}" "$SOCK" "$logbase-install.log" "http://10.0.2.2:$HTTP_PORT"
    wait "$QEMU_PID" 2>/dev/null || true
    QEMU_PID=""
    log "Install phase finished after $((SECONDS - t0))s"

    verify_disk "$logbase-verify.log"
    local rc=$?
    log "Total time for '$name': $((SECONDS - t0))s (logs: $logbase-*.log)"
    return "$rc"
}

# Boot the existing installed disk (no ISO) and run the checks over serial.
verify_disk() {
    local logfile=$1 rc=0
    mkdir -p "$RUN_DIR" "$CACHE/logs"
    local ans=$RUN_DIR/serve/answers
    [ -f "$ans" ] && [ -f "$DISK" ] || die "no installed VM disk / answers found; run minimal or full first"
    export VM_PASSWORD VM_USER VM_HOST VM_FULL VM_EXTRA
    VM_EXTRA=${VM_EXTRA:-}
    VM_PASSWORD=$(sed -n 's/^PASSWORD="\(.*\)"/\1/p' "$ans")
    VM_USER=$(sed -n 's/^USERNAME="\(.*\)"/\1/p' "$ans")
    VM_HOST=$(sed -n 's/^HOSTNAME="\(.*\)"/\1/p' "$ans")
    VM_FULL=${VM_FULL:-0}
    qemu_common
    log "Booting the installed disk"
    start_qemu
    python3 -I "$REPO/test/run-install.py" verify "$SOCK" "$logfile" || rc=$?
    kill "$QEMU_PID" 2>/dev/null || true
    wait "$QEMU_PID" 2>/dev/null || true
    QEMU_PID=""
    return "$rc"
}

# Boot the custom ISO (built by build.sh) through its own bootloader; the
# installer autostarts and gets unattended answers via QEMU fw_cfg.
run_iso() {
    local iso=${1:-}
    if [ -z "$iso" ]; then
        iso=$(ls -t "$REPO"/out/*.iso 2>/dev/null | head -n1 || true)
    fi
    [ -f "$iso" ] || die "no custom ISO found (run: sudo ./build.sh); usage: $0 iso [ISO]"
    [ -r "$OVMF_CODE" ] || die "OVMF not found (install edk2-ovmf)"
    local t0=$SECONDS
    mkdir -p "$RUN_DIR" "$VM_DIR" "$CACHE/logs"
    rm -f "$DISK"
    qemu-img create -q -f qcow2 "$DISK" 40G
    cp "$OVMF_VARS_SRC" "$VARS"

    local serve=$RUN_DIR/serve
    rm -rf "$serve"; mkdir -p "$serve"
    VM_PASSWORD="pw$(head -c8 /dev/urandom | od -An -tx1 | tr -d ' \n')"
    export VM_PASSWORD
    sed "s/^PASSWORD=.*/PASSWORD=\"$VM_PASSWORD\"/" "$REPO/test/answers.example" >"$serve/answers"
    grep -q '^PASSWORD="pw' "$serve/answers" || die "failed to stage answers"
    export VM_USER VM_HOST VM_FULL=1
    VM_USER=$(sed -n 's/^USERNAME="\(.*\)"/\1/p' "$serve/answers")
    VM_HOST=$(sed -n 's/^HOSTNAME="\(.*\)"/\1/p' "$serve/answers")

    local logbase=$CACHE/logs/iso-$(date +%Y%m%d-%H%M%S)
    qemu_common
    log "Phase 1: booting $iso (autostart installer)"
    start_qemu -cdrom "$iso" -fw_cfg "name=opt/arch-autoinstall/answers,file=$serve/answers"
    python3 -I "$REPO/test/run-install.py" isoinstall "$SOCK" "$logbase-install.log"
    wait "$QEMU_PID" 2>/dev/null || true
    QEMU_PID=""
    log "Install phase finished after $((SECONDS - t0))s"
    local rc=0
    verify_disk "$logbase-verify.log" || rc=$?
    log "Total time for 'iso': $((SECONDS - t0))s (logs: $logbase-*.log)"
    return "$rc"
}

# Config shared by the extra scenarios: like `minimal`, plus the serial console
# on the installed system (needed because these runs may not use --answers).
scenario_config() { # scenario_config FILE [extra KEY="value" lines...]
    local f=$1; shift
    mkdir -p "$RUN_DIR"
    printf 'TIMEZONE="America/Sao_Paulo"\nLOCALES="en_US.UTF-8 pt_BR.UTF-8"\nKEYMAP="br-abnt2"\nDEFAULT_HOSTNAME="archtest"\nDEFAULT_USER="tester"\nSERIAL_CONSOLE="1"\n' >"$f"
    [ $# -eq 0 ] || printf '%s\n' "$@" >>"$f"
}

serve_wifi() { cp "$REPO/test/guest/wifi-setup.sh" "$1/wifi-setup.sh"; }

# Serve the fixture dotfiles repo as a bare repo over dumb HTTP.
serve_dotfiles() {
    local serve=$1 w=$RUN_DIR/dotfiles-work
    rm -rf "$w"; mkdir -p "$w"
    cp -a "$REPO/test/fixtures/dotfiles-minimal/." "$w/"
    git -C "$w" init -q -b main
    git -C "$w" add -A
    git -C "$w" -c user.name=test -c user.email=test@example.invalid commit -q -m fixture
    git clone -q --bare "$w" "$serve/dotfiles.git"
    git -C "$serve/dotfiles.git" update-server-info
}

case "${1:-}" in
    iso)     run_iso "${2:-}" ;;
    fetch)   fetch_iso ;;
    minimal) cfg=$RUN_DIR/minimal.config
             mkdir -p "$RUN_DIR"
             printf 'TIMEZONE="America/Sao_Paulo"\nLOCALES="en_US.UTF-8 pt_BR.UTF-8"\nKEYMAP="br-abnt2"\nDEFAULT_HOSTNAME="archie"\nDEFAULT_USER="pianissoli"\n' >"$cfg"
             run_case minimal "$cfg" ;;
    verify)  verify_disk "$CACHE/logs/verify-$(date +%Y%m%d-%H%M%S).log" ;;
    full)    run_case full "$REPO/config.example" ;;
    wifi)    cfg=$RUN_DIR/wifi.config; scenario_config "$cfg"
             SCENARIO=wifi PRE_SERVE=serve_wifi VM_EXTRA=wifi run_case wifi "$cfg" ;;
    interactive)
             cfg=$RUN_DIR/interactive.config; scenario_config "$cfg"
             SCENARIO=interactive run_case interactive "$cfg" ;;
    firstlogin)
             cfg=$RUN_DIR/firstlogin.config
             scenario_config "$cfg" 'DOTFILES_URL="http://10.0.2.2:'"$HTTP_PORT"'/dotfiles.git"' 'DOTFILES_REF="main"'
             PRE_SERVE=serve_dotfiles VM_EXTRA=firstlogin run_case firstlogin "$cfg" ;;
    *) echo "usage: $0 {fetch|minimal|full|wifi|interactive|firstlogin|verify|iso [ISO]}" >&2; exit 2 ;;
esac
