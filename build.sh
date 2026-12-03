#!/usr/bin/env bash
# Build the custom arch-autoinstall ISO from the archiso "releng" profile plus
# the overlay in profile/. Usage: sudo ./build.sh [--config FILE] [--out DIR] [--check]
set -Eeuo pipefail

REPO=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
RELENG=/usr/share/archiso/configs/releng
CONFIG=$REPO/config.example
OUT=$REPO/out
CHECK=0
KERNEL_EXTRA="console=ttyS0,115200 console=tty0"

die() { printf 'build.sh: ERROR: %s\n' "$*" >&2; exit 1; }
log() { printf 'build.sh: %s\n' "$*"; }

usage() {
    cat <<EOT
Usage: sudo $0 [--config FILE] [--out DIR] [--check]
  --config FILE  config baked into the ISO (default: config.example)
  --out DIR      output directory (default: ./out)
  --check        only validate arguments and the config; no root needed
EOT
}

while [ $# -gt 0 ]; do
    case "$1" in
        --config) CONFIG=${2:?--config needs a file}; shift 2 ;;
        --out)    OUT=${2:?--out needs a directory}; shift 2 ;;
        --check)  CHECK=1; shift ;;
        -h|--help) usage; exit 0 ;;
        *) usage >&2; die "unknown argument: $1" ;;
    esac
done

# Same KEY="value" rules as parse_kv in install.sh, but strict: any other line is an error.
validate_config() {
    local file=$1 line n=0 val
    [ -f "$file" ] && [ -r "$file" ] || die "config not found or unreadable: $file"
    while IFS= read -r line || [ -n "$line" ]; do
        n=$((n + 1))
        line=${line#"${line%%[![:space:]]*}"}
        case "$line" in ''|'#'*) continue ;; esac
        [[ "$line" =~ ^([A-Za-z_][A-Za-z0-9_]*)=(.*)$ ]] \
            || die "$file:$n: not a KEY=\"value\" line: $line"
        val=${BASH_REMATCH[2]}
        if [[ "$val" =~ ^\".*\"[[:space:]]*$ || "$val" =~ ^\'.*\'[[:space:]]*$ ]]; then :
        elif [[ "$val" =~ [\"\'] ]]; then die "$file:$n: unbalanced quotes: $line"
        fi
    done <"$file"
}

validate_config "$CONFIG"
[ -f "$REPO/install.sh" ] || die "install.sh not found next to build.sh"
[ -d "$RELENG" ] || die "releng profile not found ($RELENG); install archiso"
if [ "$CHECK" -eq 1 ]; then
    log "check OK (config: $CONFIG)"
    exit 0
fi
[ "$(id -u)" -eq 0 ] || die "must run as root: sudo $0 $*"
command -v mkarchiso >/dev/null || die "mkarchiso not found; install archiso"

WORK=$(mktemp -d /var/tmp/arch-autoinstall-build.XXXXXX)
# mkarchiso bind-mounts /dev, /proc and /sys inside the work dir; if a build is
# interrupted they may stay mounted. Never recurse into mounts: refuse instead.
cleanup() {
    if findmnt -rn -o TARGET | grep -q "^$WORK/"; then
        printf 'build.sh: WARNING: mounts remain under %s; not deleting it.\n' "$WORK" >&2
        printf 'build.sh: run: sudo umount -R %s/work/x86_64/airootfs; then remove it manually.\n' "$WORK" >&2
        return
    fi
    rm -rf --one-file-system "$WORK"
}
trap cleanup EXIT
PROFILE=$WORK/profile
mkdir -p "$PROFILE" "$OUT"

log "Preparing profile in $PROFILE"
cp -a "$RELENG/." "$PROFILE/"
cp -a "$REPO/profile/airootfs/." "$PROFILE/airootfs/"
cat "$REPO/profile/packages.extra" >>"$PROFILE/packages.x86_64"
cat "$REPO/profile/zlogin.append" >>"$PROFILE/airootfs/root/.zlogin"

# Injected installer and config.
install -Dm755 "$REPO/install.sh" "$PROFILE/airootfs/usr/local/bin/arch-autoinstall"
install -Dm644 "$CONFIG" "$PROFILE/airootfs/etc/arch-autoinstall/config"

# Name and permissions.
sed -i 's/^iso_name=.*/iso_name="arch-autoinstall"/' "$PROFILE/profiledef.sh"
sed -i '/^file_permissions=(/a\
  ["/usr/local/bin/arch-autoinstall"]="0:0:755"\
  ["/usr/local/bin/arch-autoinstall-autostart"]="0:0:755"' "$PROFILE/profiledef.sh"

# Serial + screen console on the kernel command line of the default entries.
for f in "$PROFILE"/efiboot/loader/entries/*archiso*linux*.conf; do
    sed -i "/^options /s/\$/ $KERNEL_EXTRA/" "$f"
done
grep -q "$KERNEL_EXTRA" "$PROFILE"/efiboot/loader/entries/*archiso*linux*.conf || die "failed to patch boot entries"
if [ -f "$PROFILE/grub/grub.cfg" ]; then
    sed -i "/^[[:space:]]*linux .*vmlinuz-linux/s/\$/ $KERNEL_EXTRA/" "$PROFILE/grub/grub.cfg"
fi

log "Running mkarchiso (this downloads packages and takes a while)"
mkarchiso -v -w "$WORK/work" -o "$OUT" "$PROFILE"

iso=$(ls -t "$OUT"/arch-autoinstall-*-x86_64.iso | head -n1)
[ -f "$iso" ] || die "no ISO produced"
( cd "$OUT" && sha256sum "$(basename "$iso")" >"$(basename "$iso").sha256" )
if [ -n "${SUDO_USER:-}" ]; then
    chown "$SUDO_USER:$(id -gn "$SUDO_USER")" "$OUT" "$iso" "$iso.sha256"
fi
log "Built: $iso"
