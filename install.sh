#!/usr/bin/env bash
# arch-autoinstall: generic Arch Linux installer (UEFI, x86_64, whole-disk wipe).
# Run from the official Arch ISO as root:  ./install.sh [--config FILE] [--answers FILE]
set -Eeuo pipefail

LOG=/var/log/arch-autoinstall.log
CONFIG_FILE=/etc/arch-autoinstall/config
ANSWERS_FILE=""
MNT=/mnt
CURRENT_STEP="startup"
SUDOERS_TEMP="$MNT/etc/sudoers.d/99-arch-autoinstall-temp"

# ---------------------------------------------------------------- logging ----
mkdir -p "$(dirname "$LOG")"
: >"$LOG"
chmod 600 "$LOG"
exec > >(tee -a "$LOG") 2>&1

log()  { printf '[%s] %s\n' "$(date +%H:%M:%S)" "$*"; }
warn() { printf '[%s] WARNING: %s\n' "$(date +%H:%M:%S)" "$*"; }
die()  { printf '[%s] ERROR: %s\n' "$(date +%H:%M:%S)" "$*" >&2; exit 1; }
step() { CURRENT_STEP="$*"; log "==> $*"; }

on_error() {
    local rc=$? line=$1
    printf '\nINSTALL FAILED during step "%s" (line %s, exit code %s).\nLog: %s\n' \
        "$CURRENT_STEP" "$line" "$rc" "$LOG" >&2
}
cleanup() {
    rm -f "$SUDOERS_TEMP" 2>/dev/null || true
}
trap 'on_error $LINENO' ERR
trap cleanup EXIT

# ------------------------------------------------------- argument parsing ----
usage() {
    cat <<EOF
Usage: $0 [--config FILE] [--answers FILE]
  --config FILE   config file (default: $CONFIG_FILE)
  --answers FILE  unattended answers (HOSTNAME USERNAME PASSWORD DISK, optional
                  SERIAL_CONSOLE=1 POWEROFF=1); intended for VM testing
EOF
}
while [ $# -gt 0 ]; do
    case "$1" in
        --config)  CONFIG_FILE=${2:?--config needs a file}; shift 2 ;;
        --answers) ANSWERS_FILE=${2:?--answers needs a file}; shift 2 ;;
        -h|--help) usage; exit 0 ;;
        *) usage >&2; die "unknown argument: $1" ;;
    esac
done

# Parse KEY="value" files without sourcing. Sets globals prefixed by $2.
# Only lines matching KEY="value", KEY='value' or KEY=value are accepted.
parse_kv() {
    local file=$1 prefix=$2 line key val
    while IFS= read -r line || [ -n "$line" ]; do
        line=${line#"${line%%[![:space:]]*}"}
        case "$line" in ''|'#'*) continue ;; esac
        [[ "$line" =~ ^([A-Za-z_][A-Za-z0-9_]*)=(.*)$ ]] || continue
        key=${BASH_REMATCH[1]}
        val=${BASH_REMATCH[2]}
        if [[ "$val" =~ ^\"(.*)\"[[:space:]]*$ ]]; then val=${BASH_REMATCH[1]}
        elif [[ "$val" =~ ^\'(.*)\'[[:space:]]*$ ]]; then val=${BASH_REMATCH[1]}
        fi
        printf -v "${prefix}${key}" '%s' "$val"
    done <"$file"
}

# ------------------------------------------------------------- preflight ----
step "Preflight checks"
[ "$(id -u)" -eq 0 ] || die "must run as root"
[ "$(uname -m)" = x86_64 ] || die "x86_64 only"
[ -d /sys/firmware/efi/efivars ] || die "not booted in UEFI mode (/sys/firmware/efi/efivars missing)"
for c in lsblk sfdisk mkfs.fat mkfs.ext4 mkswap pacstrap genfstab arch-chroot findmnt visudo; do
    command -v "$c" >/dev/null || die "required command missing: $c"
done

# Defaults, then config overrides.
CFG_DOTFILES_URL=""
CFG_DOTFILES_REF="main"
CFG_DOTFILES_PATH=".dotfiles"
CFG_TIMEZONE="UTC"
CFG_LOCALES="en_US.UTF-8"
CFG_KEYMAP="us"
CFG_DEFAULT_HOSTNAME="archlinux"
CFG_DEFAULT_USER="user"
CFG_SERIAL_CONSOLE=""   # 1 = add console=ttyS0 to the installed GRUB cmdline (VM/headless testing)
if [ -f "$CONFIG_FILE" ]; then
    log "Reading config: $CONFIG_FILE"
    parse_kv "$CONFIG_FILE" CFG_
else
    warn "config file not found ($CONFIG_FILE); using built-in defaults"
fi
[ -n "$CFG_DOTFILES_REF" ] || CFG_DOTFILES_REF=main
[ -n "$CFG_DOTFILES_PATH" ] || CFG_DOTFILES_PATH=.dotfiles
case "$CFG_DOTFILES_PATH" in /*|*..*) die "DOTFILES_PATH must be relative to the home dir without '..'" ;; esac

ANS_HOSTNAME="" ANS_USERNAME="" ANS_PASSWORD="" ANS_DISK="" ANS_SERIAL_CONSOLE="" ANS_POWEROFF=""
UNATTENDED=0
if [ -n "$ANSWERS_FILE" ]; then
    [ -f "$ANSWERS_FILE" ] || die "answers file not found: $ANSWERS_FILE"
    parse_kv "$ANSWERS_FILE" ANS_
    UNATTENDED=1
    log "Unattended answers loaded from $ANSWERS_FILE"
fi

IS_VM=0
if systemd-detect-virt --vm -q 2>/dev/null; then IS_VM=1; fi

# ------------------------------------------------------------- network ----
is_online() { ping -c1 -W3 archlinux.org >/dev/null 2>&1 || curl -fsS -m 8 -o /dev/null https://archlinux.org 2>/dev/null; }

WIFI_SSID="" WIFI_PASS=""
setup_network() {
    step "Network"
    if is_online; then log "Already online."; return; fi
    # The installer can autostart before DHCP in the live env has finished.
    log "Waiting for network..."
    local w
    for w in $(seq 1 10); do
        sleep 3
        is_online && { log "Online."; return; }
    done
    [ "$UNATTENDED" -eq 0 ] || die "offline; unattended mode cannot configure Wi-Fi"
    command -v iwctl >/dev/null || die "offline and iwctl is not available"
    local dev
    dev=$(timeout 15 iwctl station list 2>/dev/null | sed 's/\x1b\[[0-9;]*m//g' | awk '$2 ~ /^(connected|disconnected|connecting|disconnecting|roaming)$/ {print $1; exit}' || true)
    [ -n "$dev" ] || die "offline and no Wi-Fi station found"
    log "Wi-Fi station: $dev"
    timeout 15 iwctl station "$dev" scan || true
    sleep 4
    local -a ssids=()
    mapfile -t ssids < <(timeout 15 iwctl station "$dev" get-networks 2>/dev/null | sed 's/\x1b\[[0-9;]*m//g' \
        | awk 'NR>4 && NF {sub(/^[ >]+/,""); sub(/[ ]+(psk|open|8021x)[ ]+.*$/,""); sub(/[ ]+(psk|open|8021x)$/,""); print}' | awk '!seen[$0]++')
    [ "${#ssids[@]}" -gt 0 ] || die "no Wi-Fi networks found"
    local i
    echo "Available networks:"
    for i in "${!ssids[@]}"; do printf '  %2d) %s\n' "$((i + 1))" "${ssids[$i]}"; done
    local choice
    while :; do
        read -r -p "Choose network number: " choice
        [[ "$choice" =~ ^[0-9]+$ ]] && [ "$choice" -ge 1 ] && [ "$choice" -le "${#ssids[@]}" ] && break
        echo "Invalid choice."
    done
    WIFI_SSID=${ssids[$((choice - 1))]}
    read -r -s -p "Passphrase for '$WIFI_SSID' (empty for open network): " WIFI_PASS; echo
    if [ -n "$WIFI_PASS" ]; then
        timeout 30 iwctl --passphrase "$WIFI_PASS" station "$dev" connect "$WIFI_SSID" >/dev/null \
            || die "Wi-Fi connect to '$WIFI_SSID' failed or timed out"
    else
        timeout 30 iwctl station "$dev" connect "$WIFI_SSID" \
            || die "Wi-Fi connect to '$WIFI_SSID' failed or timed out"
    fi
    local n
    for n in $(seq 1 20); do is_online && break; sleep 2; done
    is_online || die "connected to Wi-Fi but no internet access"
    log "Online via Wi-Fi '$WIFI_SSID'."
}

# --------------------------------------------------- disk candidate pick ----
live_backing_disk() {
    local src dev
    for p in /run/archiso/bootmnt /run/archiso/airootfs /; do
        src=$(findmnt -n -o SOURCE "$p" 2>/dev/null || true)
        [ -b "$src" ] || continue
        dev=$(lsblk -no PKNAME "$src" 2>/dev/null | head -n1 || true)
        [ -n "$dev" ] && { echo "/dev/$dev"; return; }
    done
}

DISK_CANDIDATES=()
find_disks() {
    local live name type rm
    live=$(live_backing_disk || true)
    while read -r name type rm; do
        [ "$type" = disk ] || continue
        [ "$rm" = 0 ] || continue
        case "$name" in loop*|sr*|zram*|ram*) continue ;; esac
        [ "/dev/$name" != "$live" ] || continue
        DISK_CANDIDATES+=("/dev/$name")
    done < <(lsblk -dn -b -o NAME,TYPE,RM)
    [ "${#DISK_CANDIDATES[@]}" -gt 0 ] || die "no suitable installation disk found"
}
disk_desc() {
    local size model
    size=$(lsblk -dn -o SIZE "$1" | xargs)
    model=$(lsblk -dn -o MODEL "$1" | xargs)
    printf '%s  %s  %s' "$1" "${size:-?}" "${model:-unknown model}"
}
pick_largest() {
    local best="" bsize=-1 d s
    for d in "${DISK_CANDIDATES[@]}"; do
        s=$(lsblk -dn -b -o SIZE "$d")
        if [ "$s" -gt "$bsize" ]; then bsize=$s; best=$d; fi
    done
    echo "$best"
}

# ---------------------------------------------------------- interaction ----
ask() { # ask VAR "prompt" default
    local __var=$1 __prompt=$2 __def=${3:-} __ans
    read -r -p "$__prompt${__def:+ [$__def]}: " __ans
    printf -v "$__var" '%s' "${__ans:-$__def}"
}

HOSTNAME_T="" USER_T="" PASS_T="" DISK=""
valid_name() { [[ "$1" =~ ^[a-z_][a-z0-9_-]{0,31}$ ]]; }
valid_host() { [[ "$1" =~ ^[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?$ ]]; }

gather_answers() {
    setup_network
    step "Questions"
    find_disks
    DISK=$(pick_largest)

    if [ "$UNATTENDED" -eq 1 ]; then
        HOSTNAME_T=${ANS_HOSTNAME:-$CFG_DEFAULT_HOSTNAME}
        USER_T=${ANS_USERNAME:-$CFG_DEFAULT_USER}
        PASS_T=${ANS_PASSWORD:-}
        [ -n "$ANS_DISK" ] && DISK=$ANS_DISK
        [ -n "$PASS_T" ] || die "answers file: PASSWORD is required"
        [ -b "$DISK" ] || die "answers file: DISK $DISK is not a block device"
    else
        while :; do
            ask HOSTNAME_T "Hostname" "$CFG_DEFAULT_HOSTNAME"
            valid_host "$HOSTNAME_T" && break; echo "Invalid hostname."
        done
        while :; do
            ask USER_T "Username" "$CFG_DEFAULT_USER"
            valid_name "$USER_T" && break; echo "Invalid username (lowercase letters, digits, _ and -)."
        done
        local p1 p2
        while :; do
            read -r -s -p "Password for $USER_T: " p1; echo
            read -r -s -p "Repeat password: " p2; echo
            [ -n "$p1" ] && [ "$p1" = "$p2" ] && break
            echo "Passwords are empty or do not match."
        done
        PASS_T=$p1
    fi
    valid_host "$HOSTNAME_T" || die "invalid hostname: $HOSTNAME_T"
    valid_name "$USER_T" || die "invalid username: $USER_T"
    case "$PASS_T" in *$'\n'*) die "password must not contain newlines" ;; esac

    echo
    echo "Candidate disks:"
    local d
    for d in "${DISK_CANDIDATES[@]}"; do echo "  $(disk_desc "$d")"; done
    echo "Selected disk: $(disk_desc "$DISK")"
    echo "ALL DATA ON $DISK WILL BE ERASED."

    if [ "$UNATTENDED" -eq 1 ] && [ "$IS_VM" -eq 1 ]; then
        log "Unattended run inside a VM: skipping disk confirmation."
    else
        local conf
        read -r -p "Type 'yes, wipe $DISK' to continue: " conf
        [ "$conf" = "yes, wipe $DISK" ] || die "disk not confirmed; aborting"
    fi
}

# ------------------------------------------------------------ dotfiles ----
DOT_DIR="" PKG_LIST=() CHROOT_HOOK="" FIRST_LOGIN_HOOK=""
fetch_dotfiles() {
    [ -n "$CFG_DOTFILES_URL" ] || { log "No DOTFILES_URL: plain base install."; return; }
    step "Cloning dotfiles"
    DOT_DIR=$(mktemp -d /tmp/dotfiles.XXXXXX)
    git clone --quiet "$CFG_DOTFILES_URL" "$DOT_DIR"
    git -C "$DOT_DIR" checkout --quiet "$CFG_DOTFILES_REF" \
        || die "cannot check out $CFG_DOTFILES_REF in $CFG_DOTFILES_URL"
    local m="$DOT_DIR/autoinstall.conf"
    if [ ! -f "$m" ]; then
        warn "no autoinstall.conf in dotfiles repo; plain base install (repo still copied)"
        return
    fi
    local AUTOINSTALL_PACKAGES="" AUTOINSTALL_CHROOT_HOOK="" AUTOINSTALL_FIRST_LOGIN_HOOK=""
    parse_kv "$m" ""
    CHROOT_HOOK=$AUTOINSTALL_CHROOT_HOOK
    FIRST_LOGIN_HOOK=$AUTOINSTALL_FIRST_LOGIN_HOOK
    if [ -n "$AUTOINSTALL_PACKAGES" ]; then
        local pl="$DOT_DIR/$AUTOINSTALL_PACKAGES" line
        case "$AUTOINSTALL_PACKAGES" in /*|*..*) die "unsafe AUTOINSTALL_PACKAGES path" ;; esac
        [ -f "$pl" ] || die "package list not found: $AUTOINSTALL_PACKAGES"
        while IFS= read -r line || [ -n "$line" ]; do
            line=${line%%#*}
            line=$(echo "$line" | xargs)
            [ -n "$line" ] && PKG_LIST+=("$line")
        done <"$pl"
        log "Dotfiles package list: ${#PKG_LIST[@]} entries"
    fi
}

# Keep only entries that exist in the official repos (packages or groups).
filter_official() {
    local p
    for p in "$@"; do
        if pacman -Si -- "$p" >/dev/null 2>&1 || pacman -Sg -- "$p" 2>/dev/null | grep -q .; then
            echo "$p"
        else
            echo "SKIP:$p"
        fi
    done
}

# ------------------------------------------------------------- install ----
BOOT_PART="" SWAP_PART="" ROOT_PART=""
partition_disk() {
    step "Partitioning $DISK"
    local ram_kib ram_gib swap_gib
    ram_kib=$(awk '/^MemTotal:/ {print $2}' /proc/meminfo)
    ram_gib=$(( (ram_kib + 1048575) / 1048576 ))
    swap_gib=$ram_gib
    [ "$swap_gib" -ge 2 ] || swap_gib=2
    [ "$swap_gib" -le 16 ] || swap_gib=16
    log "Swap size: ${swap_gib} GiB"

    swapoff -a 2>/dev/null || true
    umount -R "$MNT" 2>/dev/null || true
    wipefs -af "$DISK" >/dev/null
    sfdisk --quiet "$DISK" <<EOF
label: gpt
size=1GiB, type=U, name="EFI"
size=${swap_gib}GiB, type=S, name="swap"
type=L, name="root"
EOF
    udevadm settle
    local sep=""
    case "$DISK" in *[0-9]) sep=p ;; esac
    BOOT_PART=${DISK}${sep}1
    SWAP_PART=${DISK}${sep}2
    ROOT_PART=${DISK}${sep}3
    local i
    for i in $(seq 1 10); do [ -b "$ROOT_PART" ] && break; sleep 1; done
    [ -b "$ROOT_PART" ] || die "partitions did not appear"

    step "Formatting"
    mkfs.fat -F32 -n EFI "$BOOT_PART" >/dev/null
    mkswap -q -L swap "$SWAP_PART"
    mkfs.ext4 -q -F -L root "$ROOT_PART"

    step "Mounting"
    mount "$ROOT_PART" "$MNT"
    mkdir -p "$MNT/boot"
    mount "$BOOT_PART" "$MNT/boot"
    swapon "$SWAP_PART"
}

prepare_live_pacman() {
    step "Preparing live system for pacstrap"
    timedatectl set-ntp true || warn "could not enable NTP"
    # archiso initialises the pacman keyring in a service; wait for it.
    local i st=""
    for i in $(seq 1 180); do
        st=$(systemctl is-active pacman-init.service 2>/dev/null || true)
        case "$st" in active|failed|"") break ;; esac
        sleep 1
    done
    [ "$st" != failed ] || warn "pacman-init.service failed"
    pacman -Sy --noconfirm archlinux-keyring
    # The live ISO does not ship git, which is needed to clone the dotfiles.
    command -v git >/dev/null || pacman -S --noconfirm git
}

microcode_pkg() {
    if grep -qm1 'GenuineIntel' /proc/cpuinfo; then echo intel-ucode
    elif grep -qm1 'AuthenticAMD' /proc/cpuinfo; then echo amd-ucode
    fi
}

install_base() {
    step "Selecting packages"
    local -a pkgs=(base linux linux-firmware networkmanager sudo git base-devel grub efibootmgr)
    local uc; uc=$(microcode_pkg || true)
    [ -n "$uc" ] && pkgs+=("$uc")
    local e skipped=()
    if [ "${#PKG_LIST[@]}" -gt 0 ]; then
        while IFS= read -r e; do
            case "$e" in
                SKIP:*) skipped+=("${e#SKIP:}") ;;
                *) pkgs+=("$e") ;;
            esac
        done < <(filter_official "${PKG_LIST[@]}")
        [ "${#skipped[@]}" -eq 0 ] || log "Not in official repos (left to the chroot hook): ${skipped[*]}"
    fi
    # De-duplicate preserving order.
    mapfile -t pkgs < <(printf '%s\n' "${pkgs[@]}" | awk '!s[$0]++')
    log "pacstrap: ${#pkgs[@]} packages"
    step "pacstrap"
    pacstrap -K "$MNT" "${pkgs[@]}"
    genfstab -U "$MNT" >"$MNT/etc/fstab"
}

configure_system() {
    step "Configuring system"
    local first_locale=${CFG_LOCALES%% *}
    local tmp="$MNT/root/arch-autoinstall-chroot.sh"
    cat >"$tmp" <<'CHROOT'
#!/usr/bin/env bash
set -Eeuo pipefail
ln -sf "/usr/share/zoneinfo/$TIMEZONE" /etc/localtime
hwclock --systohc
for l in $LOCALES; do
    sed -i "s/^#\s*\(${l//./\\.} .*\)$/\1/" /etc/locale.gen
done
locale-gen
echo "LANG=$FIRST_LOCALE" >/etc/locale.conf
echo "KEYMAP=$KEYMAP" >/etc/vconsole.conf
echo "$TARGET_HOST" >/etc/hostname
cat >/etc/hosts <<EOF
127.0.0.1 localhost
::1 localhost
127.0.1.1 $TARGET_HOST
EOF
useradd -m -G wheel -s /bin/bash "$TARGET_USER"
chpasswd <<<"$TARGET_USER:$(cat /root/.arch-autoinstall-pw)"
echo '%wheel ALL=(ALL:ALL) ALL' >/etc/sudoers.d/10-wheel
chmod 440 /etc/sudoers.d/10-wheel
visudo -cf /etc/sudoers.d/10-wheel
systemctl enable NetworkManager

grub-install --target=x86_64-efi --efi-directory=/boot --bootloader-id=GRUB
grub-install --target=x86_64-efi --efi-directory=/boot --bootloader-id=GRUB --removable
if [ "$SERIAL_CONSOLE" = 1 ]; then
    sed -i 's/^\(GRUB_CMDLINE_LINUX_DEFAULT="[^"]*\)"/\1 console=ttyS0,115200"/' /etc/default/grub
fi
grub-mkconfig -o /boot/grub/grub.cfg
CHROOT
    chmod 700 "$tmp"
    # Password handed over through a root-only file, never on a command line.
    ( umask 077; printf '%s' "$PASS_T" >"$MNT/root/.arch-autoinstall-pw" )
    TIMEZONE=$CFG_TIMEZONE LOCALES=$CFG_LOCALES FIRST_LOCALE=$first_locale KEYMAP=$CFG_KEYMAP \
        TARGET_HOST=$HOSTNAME_T TARGET_USER=$USER_T SERIAL_CONSOLE=${ANS_SERIAL_CONSOLE:-${CFG_SERIAL_CONSOLE:-0}} \
        arch-chroot "$MNT" /bin/bash -c '/root/arch-autoinstall-chroot.sh' \
        || { rm -f "$MNT/root/.arch-autoinstall-pw" "$tmp"; die "base configuration failed"; }
    rm -f "$MNT/root/.arch-autoinstall-pw" "$tmp"
}

write_wifi_profile() {
    [ -n "$WIFI_SSID" ] || return 0
    step "Saving Wi-Fi profile for the installed system"
    local d="$MNT/etc/NetworkManager/system-connections"
    local f="$d/${WIFI_SSID//\//_}.nmconnection"
    mkdir -p "$d"
    ( umask 077
      {
        echo "[connection]"
        echo "id=$WIFI_SSID"
        echo "uuid=$(cat /proc/sys/kernel/random/uuid)"
        echo "type=wifi"
        echo "autoconnect=true"
        echo
        echo "[wifi]"
        echo "mode=infrastructure"
        echo "ssid=$WIFI_SSID"
        echo
        if [ -n "$WIFI_PASS" ]; then
            echo "[wifi-security]"
            echo "key-mgmt=wpa-psk"
            echo "psk=$WIFI_PASS"
            echo
        fi
        echo "[ipv4]"
        echo "method=auto"
        echo
        echo "[ipv6]"
        echo "method=auto"
      } >"$f" )
    chmod 600 "$f"
}

HOOK_FAILED=0
install_dotfiles() {
    [ -n "$DOT_DIR" ] || return 0
    step "Installing dotfiles to /home/$USER_T/$CFG_DOTFILES_PATH"
    local home="$MNT/home/$USER_T" dest="$MNT/home/$USER_T/$CFG_DOTFILES_PATH"
    mkdir -p "$(dirname "$dest")"
    cp -a "$DOT_DIR" "$dest"
    # Point origin at the real URL (the clone was local-path independent already).
    git -C "$dest" remote set-url origin "$CFG_DOTFILES_URL" 2>/dev/null || true
    arch-chroot "$MNT" chown -R "$USER_T:$USER_T" "/home/$USER_T"
    : "$home"

    if [ -n "$CHROOT_HOOK" ]; then
        step "Running dotfiles chroot hook: $CHROOT_HOOK"
        echo "$USER_T ALL=(ALL) NOPASSWD: ALL" >"$SUDOERS_TEMP"
        chmod 440 "$SUDOERS_TEMP"
        visudo -cf "$SUDOERS_TEMP" >/dev/null || { rm -f "$SUDOERS_TEMP"; die "invalid temporary sudoers file"; }
        local rc=0
        arch-chroot "$MNT" /usr/bin/runuser -u "$USER_T" -- \
            env HOME="/home/$USER_T" USER="$USER_T" LOGNAME="$USER_T" \
                PATH=/usr/local/sbin:/usr/local/bin:/usr/bin \
                AUTOINSTALL=1 AUTOINSTALL_PHASE=chroot \
                AUTOINSTALL_USER="$USER_T" AUTOINSTALL_HOSTNAME="$HOSTNAME_T" \
            bash -c 'cd "$1" && shift && exec bash -c "$1"' _ "/home/$USER_T/$CFG_DOTFILES_PATH" "$CHROOT_HOOK" \
            || rc=$?
        rm -f "$SUDOERS_TEMP"
        if [ "$rc" -ne 0 ]; then
            HOOK_FAILED=1
            warn "dotfiles chroot hook FAILED (exit $rc). The system will still be installed; re-run it after boot."
        else
            log "Chroot hook finished successfully."
        fi
    fi

    if [ -n "$FIRST_LOGIN_HOOK" ]; then
        step "Installing first-login hook"
        local marker="/home/$USER_T/.arch-autoinstall-first-login-pending"
        local qdir qhook
        qdir=$(printf '%q' "/home/$USER_T/$CFG_DOTFILES_PATH")
        qhook=$(printf '%q' "$FIRST_LOGIN_HOOK")
        : >"$MNT$marker"
        arch-chroot "$MNT" chown "$USER_T:$USER_T" "$marker"
        cat >"$MNT/etc/profile.d/arch-autoinstall-first-login.sh" <<EOF
# One-shot first-login hook installed by arch-autoinstall.
if [ "\$(id -un)" = "$USER_T" ] && [ -f "$marker" ] && [ -z "\${AUTOINSTALL_RUNNING:-}" ]; then
    rm -f "$marker"
    ( cd $qdir && AUTOINSTALL_RUNNING=1 AUTOINSTALL=1 AUTOINSTALL_PHASE=first-login \\
      AUTOINSTALL_USER="$USER_T" AUTOINSTALL_HOSTNAME="$HOSTNAME_T" \\
      bash -c $qhook ) || echo "arch-autoinstall: first-login hook failed" >&2
fi
EOF
        chmod 644 "$MNT/etc/profile.d/arch-autoinstall-first-login.sh"
    fi
}

finish() {
    step "Finishing"
    rm -f "$SUDOERS_TEMP"
    sync
    log "Install complete."
    [ "$HOOK_FAILED" -eq 0 ] || warn "NOTE: the dotfiles chroot hook failed; see the log."
    mkdir -p "$MNT/var/log"
    cp "$LOG" "$MNT/var/log/arch-autoinstall.log"
    chmod 600 "$MNT/var/log/arch-autoinstall.log"
    swapoff -a 2>/dev/null || true
    umount -R "$MNT"
    if [ "${ANS_POWEROFF:-0}" = 1 ]; then
        log "Powering off."
        systemctl poweroff
    else
        local a
        read -r -p "Reboot now? [Y/n] " a
        case "$a" in n|N) log "Not rebooting." ;; *) systemctl reboot ;; esac
    fi
}

# ----------------------------------------------------------------- main ----
gather_answers
prepare_live_pacman
fetch_dotfiles
partition_disk
install_base
configure_system
write_wifi_profile
install_dotfiles
finish
