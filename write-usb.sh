#!/usr/bin/env bash
# Write the arch-autoinstall ISO to a USB stick, with safety checks.
# Usage: sudo ./write-usb.sh [--dry-run] ISO DEVICE
set -Eeuo pipefail

die()  { printf 'write-usb.sh: ERROR: %s\n' "$*" >&2; exit 1; }
warn() { printf 'write-usb.sh: WARNING: %s\n' "$*" >&2; }
log()  { printf 'write-usb.sh: %s\n' "$*"; }

usage() {
    cat <<EOT
Usage: sudo $0 [--dry-run] ISO DEVICE
  ISO        ISO image to write (e.g. out/arch-autoinstall-YYYY.MM.DD-x86_64.iso)
  DEVICE     whole USB disk (e.g. /dev/sdb), NOT a partition
  --dry-run  run all checks and show the dd command, write nothing (no root needed)

The device must be removable or on a USB bus, must not hold the running system
and must have no mounted partitions. You must type the device path to confirm.
There is no option to skip that confirmation.
EOT
}

DRY=0
ARGS=()
while [ $# -gt 0 ]; do
    case "$1" in
        --dry-run) DRY=1; shift ;;
        -h|--help) usage; exit 0 ;;
        -*) usage >&2; die "unknown option: $1" ;;
        *)  ARGS+=("$1"); shift ;;
    esac
done
[ "${#ARGS[@]}" -eq 2 ] || { usage >&2; die "expected exactly ISO and DEVICE"; }
ISO=${ARGS[0]}
DEV=${ARGS[1]}

if [ "$DRY" -eq 0 ] && [ "$(id -u)" -ne 0 ]; then
    die "must run as root: sudo $0 $ISO $DEV"
fi

# ------------------------------------------------------------------ ISO ----
[ -f "$ISO" ] && [ -r "$ISO" ] || die "ISO not found or unreadable: $ISO"
NO_SUM=0
if [ -f "$ISO.sha256" ]; then
    log "Verifying checksum from $ISO.sha256"
    ( cd "$(dirname "$ISO")" && sha256sum -c --status "$(basename "$ISO").sha256" ) \
        || die "sha256 mismatch for $ISO; refusing to write it"
    log "Checksum OK."
else
    NO_SUM=1
    warn "no checksum file ($ISO.sha256); cannot verify the ISO"
fi

# --------------------------------------------------------------- device ----
case "$DEV" in /dev/*) ;; *) die "DEVICE must be a /dev path: $DEV" ;; esac
TYPE=$(lsblk -dno TYPE "$DEV" 2>/dev/null | xargs || true)
[ -n "$TYPE" ] || die "$DEV is not a block device"
[ "$TYPE" = disk ] || die "$DEV is a '$TYPE', not a whole disk (give e.g. /dev/sdb, not /dev/sdb1)"

RM=$(lsblk -dno RM "$DEV" | xargs || true)
TRAN=$(lsblk -dno TRAN "$DEV" | xargs || true)
MODEL=$(lsblk -dno MODEL "$DEV" | xargs || true)
SIZE=$(lsblk -dno SIZE "$DEV" | xargs || true)
if [ "$RM" != 1 ] && [ "$TRAN" != usb ]; then
    die "$DEV is neither removable nor on a USB bus (RM=${RM:-?} TRAN=${TRAN:-?}); refusing"
fi

# Disks that back the running system, the ISO file, or the live boot medium.
disks_of() { # print whole-disk paths underneath/under a device or mount source
    lsblk -nrspo NAME,TYPE "$1" 2>/dev/null | awk '$2=="disk" {print $1}'
}
for p in / /boot /home /run/archiso/bootmnt; do
    src=$(findmnt -n -o SOURCE "$p" 2>/dev/null || true)
    [ -n "$src" ] || continue
    if disks_of "$src" | grep -qxF -- "$DEV"; then
        die "$DEV backs $p (the running system); refusing"
    fi
done
isosrc=$(findmnt -n -o SOURCE -T "$ISO" 2>/dev/null || true)
if [ -n "$isosrc" ] && disks_of "$isosrc" | grep -qxF -- "$DEV"; then
    die "the ISO file itself is stored on $DEV; refusing"
fi

# Mounted partitions / swap on the device (including nested ones).
MOUNTS=$(lsblk -nr -o MOUNTPOINTS "$DEV" 2>/dev/null | sed '/^$/d' || true)
if [ -n "$MOUNTS" ]; then
    if grep -qxE '/|/boot|/home|\[SWAP\]' <<<"$MOUNTS"; then
        die "$DEV (or a partition of it) is used by the running system or swap; refusing"
    fi
    printf 'write-usb.sh: ERROR: %s has mounted partitions:\n' "$DEV" >&2
    sed 's/^/    /' <<<"$MOUNTS" >&2
    printf 'Unmount them first, e.g.:\n    sudo umount' >&2
    lsblk -nrpo NAME,MOUNTPOINTS "$DEV" | awk 'NF>1 {printf " %s", $1}' >&2
    printf '\n' >&2
    exit 1
fi

# --------------------------------------------------------------- confirm ----
echo
echo "Target device : $DEV"
echo "Model         : ${MODEL:-unknown}"
echo "Size          : ${SIZE:-?}"
echo "Transport     : ${TRAN:-none} (removable=${RM:-?})"
echo "Current layout:"
lsblk -o NAME,SIZE,FSTYPE,LABEL "$DEV" | sed 's/^/    /'
echo
echo "Image         : $ISO"
echo "ALL DATA ON $DEV WILL BE ERASED."

CMD=(dd "if=$ISO" "of=$DEV" bs=4M conv=fsync oflag=direct status=progress)
if [ "$DRY" -eq 1 ]; then
    log "dry run: all checks passed; would run: ${CMD[*]}"
    exit 0
fi

if [ "$NO_SUM" -eq 1 ]; then
    read -r -p "No checksum available. Type 'no checksum' to write the unverified ISO anyway: " c
    [ "$c" = "no checksum" ] || die "not confirmed; aborting"
fi
read -r -p "Type the device path ($DEV) to confirm: " c
[ "$c" = "$DEV" ] || die "confirmation did not match; aborting"

# ---------------------------------------------------------------- write ----
log "Writing $ISO to $DEV ..."
"${CMD[@]}"
sync
log "Done: $ISO written to $DEV. You can remove the stick."
