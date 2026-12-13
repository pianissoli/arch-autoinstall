# arch-autoinstall

A custom Arch Linux installer ISO for UEFI x86_64 machines. You build it locally
from the official `releng` archiso profile; it boots, asks a handful of questions,
wipes one disk, installs Arch (GRUB, NetworkManager) and can then apply **your
dotfiles repo** through a small manifest file (`autoinstall.conf`).

How it differs from the official ISO: the official ISO drops you at a root shell
and leaves partitioning, pacstrap and configuration to you. This one starts the
installer automatically on boot (on whichever console logs in first), bakes in
your settings (timezone, locales, keymap, dotfiles URL), and finishes with a
system that already has your packages and configuration. It is not a general
purpose installer: it makes fixed choices (see "Status / limitations").

## Quick start

    git clone https://github.com/pianissoli/arch-autoinstall.git
    cd arch-autoinstall
    cp config.example my.conf          # edit it: timezone, locales, keymap, dotfiles...
    sudo ./build.sh --config my.conf   # needs archiso; downloads packages
    (cd out && sha256sum -c *.sha256)  # the .sha256 holds a bare file name, so check from inside out/
    sudo ./write-usb.sh out/arch-autoinstall-YYYY.MM.DD-x86_64.iso /dev/sdX

Then boot the stick in **UEFI mode with Secure Boot off**. Use `lsblk` to find
the right `/dev/sdX`; `write-usb.sh` refuses anything that is not a removable or
USB whole disk and asks you to type the device path before writing.

`./build.sh --check --config my.conf` validates the config without root.
`./write-usb.sh --dry-run ISO DEVICE` runs every check without writing and
without root. `build.sh` options: `--config FILE` (default `config.example`),
`--out DIR` (default `./out`), `--check`.

## What happens when you boot it

1. The ISO boots with the console on both the screen and serial (`ttyS0`); root
   logs in automatically and the installer starts once per boot.
2. Preflight: root, x86_64, UEFI mode, required tools.
3. Network: if already online nothing happens; if offline, you pick a Wi-Fi
   network from a list and type its passphrase (via `iwctl`).
4. Questions: hostname, username, password (typed twice), then the target disk
   (the largest non-removable disk, excluding the one the live system runs from)
   and a typed confirmation `yes, wipe /dev/XXX`.
5. The live pacman keyring is refreshed and `git` is installed if missing.
6. If `DOTFILES_URL` is set: the repo is cloned, `DOTFILES_REF` checked out and
   its `autoinstall.conf` read.
7. The disk is wiped and partitioned, formatted and mounted.
8. `pacstrap` installs `base linux linux-firmware networkmanager sudo git
   base-devel grub efibootmgr`, the CPU microcode, and the official-repo
   packages from your dotfiles package list.
9. System configuration in a chroot: timezone, locales, keymap, hostname, user
   (in `wheel`, sudo with password), NetworkManager enabled, GRUB installed
   (both a normal NVRAM entry and the removable fallback path).
10. If you connected via Wi-Fi, the profile is saved for the installed system.
11. The dotfiles repo is copied to `~/<DOTFILES_PATH>`, the chroot hook runs, and
    the first-login hook is registered (if the manifest defines them).
12. The log is copied to `/var/log/arch-autoinstall.log` on the new system, disks
    are unmounted, and you are asked whether to reboot. Remove the stick.

On failure you get a shell and the log path (`/var/log/arch-autoinstall.log`
on the live system). A failing chroot hook does not abort the install; it is
reported and the system is still finished.

## Configuration

Config files are `KEY="value"` lines, **parsed, never sourced** (no shell
expansion). Lines starting with `#` are comments. `build.sh` bakes the file into
the ISO at `/etc/arch-autoinstall/config` and rejects malformed lines.

| Key | Meaning | Default (built in) |
|---|---|---|
| `DOTFILES_URL` | Git URL of your dotfiles repo. Empty means a plain base install. | empty |
| `DOTFILES_REF` | Branch, tag or commit to check out. | `main` |
| `DOTFILES_PATH` | Where the repo is placed, relative to the user's home (no leading `/`, no `..`). | `.dotfiles` |
| `TIMEZONE` | Name from `/usr/share/zoneinfo`. | `UTC` |
| `LOCALES` | Space-separated locales to enable; the first becomes `LANG`. | `en_US.UTF-8` |
| `KEYMAP` | Console keymap (`/etc/vconsole.conf`). | `us` |
| `DEFAULT_HOSTNAME` | Pre-filled answer for the hostname question. | `archlinux` |
| `DEFAULT_USER` | Pre-filled answer for the username question. | `user` |
| `SERIAL_CONSOLE` | `1` adds `console=ttyS0,115200` to the installed system's kernel command line (headless/VM testing; also settable as an unattended answer). | empty |

`config.example` is the author's own configuration (Brazil, pt_BR, br-abnt2,
his dotfiles); copy it and change it. The unattended answers file (see Testing)
additionally accepts `HOSTNAME`, `USERNAME`, `PASSWORD`, `DISK`,
`SERIAL_CONSOLE=1`, `POWEROFF=1`.

## Making your dotfiles compatible (template)

The installer needs nothing from your repo except an optional manifest named
`autoinstall.conf` at the **repo root**. Without it you get a plain base install
(the repo is still copied to your home).

### The manifest

Same rules as the config: `KEY="value"` lines, parsed not sourced, no expansion.

    # autoinstall.conf
    AUTOINSTALL_PACKAGES="install.txt"
    AUTOINSTALL_CHROOT_HOOK="./setup.sh"
    AUTOINSTALL_FIRST_LOGIN_HOOK=""

- `AUTOINSTALL_PACKAGES`: path (relative to the repo root, no leading `/`, no
  `..`) of a text file with one package or group per line; `#` comments allowed.
  Entries found in the official repos are installed with `pacstrap`; everything
  else (AUR, typos) is skipped and logged, **left to your chroot hook**.
- `AUTOINSTALL_CHROOT_HOOK`: command run once, from the repo root, inside the
  new system's chroot, as the target user (not root).
- `AUTOINSTALL_FIRST_LOGIN_HOOK`: command run once, as the user, at the first
  login on the installed system, for anything that needs a real session.
  Empty means none.

Both hooks are executed as `bash -c "<value>"` from the repo root.

### Environment passed to hooks

| Variable | Value |
|---|---|
| `AUTOINSTALL` | `1` |
| `AUTOINSTALL_PHASE` | `chroot` or `first-login` |
| `AUTOINSTALL_USER` | target user name |
| `AUTOINSTALL_HOSTNAME` | target hostname |

What is true in each phase:

| | chroot hook | first-login hook |
|---|---|---|
| Runs as | the target user, from the repo root | the target user, from the repo root |
| sudo | temporary `NOPASSWD: ALL`, removed right after the hook (always) | normal sudo, asks for the password |
| Network | yes | yes (NetworkManager) |
| Services / systemd running | no (it is a chroot) | yes |
| User session (D-Bus, display) | no | yes, it runs from the login shell (`/etc/profile.d`), so a graphical session may not exist yet |
| Anyone watching | no, no terminal to answer prompts | maybe; still keep it non-interactive |

### Rules for hooks

- Non-interactive: no prompts, no `read`. Pass `--noconfirm` to `pacman`, `yay`,
  `paru` and `makepkg`.
- Idempotent: safe to run twice (a failed hook can be re-run after boot).
- In the chroot never use `systemctl --now`, `systemctl --user` or `gsettings`
  (nothing is running). Use `systemctl enable` and `systemctl --global enable`;
  do session-dependent settings in the first-login hook.
- Build AUR packages as the user (`makepkg` refuses root); `sudo` is available.
- A non-zero exit is reported as a warning; the install still completes.

### Minimal layout

A tiny, tested example lives in this repo: `test/fixtures/dotfiles-minimal/`
(manifest, one-package list, a chroot hook and a first-login hook that record
which phase ran and whether passwordless sudo was available). `test/vm.sh
firstlogin` installs from it. Copy it as a starting point.

    my-dotfiles/
    ├── autoinstall.conf
    ├── install.txt          # package list
    ├── setup.sh             # chroot hook
    └── ...                  # your actual dotfiles

`install.txt`:

    # official repos are pacstrapped, the rest is left to setup.sh
    git
    neovim
    zsh

Minimal chroot-aware hook (`setup.sh`):

    #!/usr/bin/env bash
    set -Eeuo pipefail
    cd "$(dirname "$(readlink -f "$0")")"

    CHROOT=0
    if [[ ${AUTOINSTALL_PHASE:-} == chroot ]] || systemd-detect-virt --chroot >/dev/null 2>&1; then
        CHROOT=1
    fi

    # Packages (idempotent; --needed skips what is installed)
    sudo pacman -S --needed --noconfirm zsh neovim

    # AUR example: build as the user, never as root
    # git clone https://aur.archlinux.org/yay-bin.git /tmp/yay-bin
    # (cd /tmp/yay-bin && makepkg -si --noconfirm)

    # Link your dotfiles here (ln -sfn ...)

    if (( CHROOT )); then
        sudo systemctl enable bluetooth.service      # no --now
        sudo systemctl --global enable my-user.service
        # skip: gsettings, systemctl --user, anything needing a running session
    else
        sudo systemctl enable --now bluetooth.service
        systemctl --user enable --now my-user.service
    fi

### Checklist before building

- `autoinstall.conf` is at the repo root and every line is `KEY="value"`.
- The package list and hook paths exist and are relative.
- The hook runs from a clean checkout without prompts (`--noconfirm`,
  `--needed`) and twice in a row without errors.
- No `--now`, `--user` or gsettings calls on the chroot path.
- AUR packages are built as the user, with their dependencies listed or built.
- Your repo is reachable from the live ISO at install time (public URL, or you
  accept it fails offline) and `DOTFILES_REF` points at what you tested.
- Test it: `test/vm.sh full` (see Testing) before writing a stick.

A complete real-world example: <https://github.com/pianissoli/.dotfiles>
(`autoinstall.conf`, `install.txt`, `setup.sh`).

## Testing

`test/vm.sh` is a headless QEMU/KVM harness; no root needed. Requirements:
`qemu-desktop`, `edk2-ovmf`, `libarchive` (bsdtar), `python`, and KVM access.
Data lives in `~/.cache/arch-autoinstall/` (ISO, VM disk, logs).

| Command | What it does |
|---|---|
| `test/vm.sh fetch` | Downloads the official Arch ISO and verifies sha256 and PGP signature. |
| `test/vm.sh minimal` | Installs the official ISO's kernel plus `install.sh` with no dotfiles, then boots the result and runs post-boot checks. About 6 minutes. |
| `test/vm.sh full` | Same, using `config.example`, so the dotfiles and their hooks are applied and checked. About 12 minutes. |
| `test/vm.sh verify` | Re-boots the last installed VM disk and re-runs the checks. |
| `test/vm.sh iso [ISO]` | Boots your custom ISO (default: newest `out/*.iso`) through its own bootloader, lets the autostart run the installer, waits for power-off, then boots the installed disk and checks it. |

| `test/vm.sh wifi` | Simulates a real Wi-Fi network inside the live VM (`mac80211_hwsim`, a network namespace holding the wired NIC plus `hostapd`, `dnsmasq` and NAT), so the installer is offline until it joins the SSID through `iwctl`. Types the answers over serial (no `--answers`), reboots into the install and checks the NetworkManager profile (mode 600, SSID, WPA-PSK, passphrase not in the log). |
| `test/vm.sh interactive` | Runs `install.sh` without `--answers` and types every answer over serial: first invalid hostname/username, mismatched passwords and a wrong disk confirmation (must abort with the disk untouched), then the real install with defaults accepted, then the usual post-boot checks. |
| `test/vm.sh firstlogin` | Serves `test/fixtures/dotfiles-minimal` as a git repo over HTTP, installs with it, then logs in twice over serial: checks the chroot hook (passwordless sudo available), the first-login hook (phase `first-login`, passwordless sudo NOT available), the package from the list, and that the hook does not run again at the second login. |

Answers reach the VM through QEMU `fw_cfg` (`opt/arch-autoinstall/answers`);
the autostart script reads them and passes `--answers` to the installer, only
on the serial console. The password is generated randomly per run. The same
`--answers FILE` option exists on `install.sh` (format: `test/answers.example`).

## Safety notes

- Disk detection: only `lsblk` TYPE `disk`, non-removable, not `loop`/`sr`/`zram`/
  `ram`, and never the disk the live system boots from. The largest remaining
  disk is pre-selected.
- The installer shows the disk and requires typing `yes, wipe /dev/XXX`.
- That confirmation is skipped only when answers are supplied **and** a VM is
  detected; on real hardware it is always asked. Unattended mode cannot do Wi-Fi.
- The password is passed to the chroot through a root-only temporary file (never
  on a command line) and removed afterwards; it is not written to the log.
  The Wi-Fi passphrase is stored only in the installed system's NetworkManager
  profile (mode 600).
- Temporary passwordless sudo exists only while the chroot hook runs, is
  validated with `visudo`, and is removed on success, failure and exit.
- Config and manifest files are parsed, never executed; path keys reject
  absolute paths and `..`.
- `build.sh` builds in a temporary directory and, if mounts remain under it after
  an interrupted build, refuses to delete it and prints the umount command.
- `write-usb.sh`: needs root (except `--dry-run`); verifies `<iso>.sha256`
  (aborts on mismatch; if missing, warns and requires a second typed
  confirmation); only accepts a whole disk that is removable or on USB; refuses
  a device holding `/`, `/boot`, `/home`, swap, the ISO file or the live boot
  medium; refuses if any partition is mounted (it prints the `umount` command,
  it never unmounts); shows model, size, transport and layout; and requires
  typing the exact device path. There is deliberately no flag to skip that.

## Status / limitations / roadmap

Tested in a VM (UEFI/OVMF) with `test/vm.sh`: the base install, the dotfiles
chroot hook, the built ISO's autostart path (`test/vm.sh iso`), the Wi-Fi
selection path against a simulated access point (`wifi`), the interactive
prompts typed over serial including the abort on a wrong disk confirmation
(`interactive`) and the first-login hook (`firstlogin`).

Limitations (by design for now):
- UEFI only, x86_64 only, no BIOS/CSM, no Secure Boot.
- Integrated graphics assumed; no NVIDIA handling.
- No LUKS/encryption. Whole-disk install only: no dual boot, no custom layout.
- Fixed layout: GPT, 1 GiB ESP mounted at `/boot`, swap = RAM (min 2, max
  16 GiB), ext4 root on the rest. GRUB is the only bootloader.

Not yet tested:
- Anything on real hardware (real Wi-Fi chipsets, real disks, NVMe naming, a
  physical USB boot). The Wi-Fi test uses `mac80211_hwsim`, not a real radio.
- Wi-Fi networks that need more than a WPA2 passphrase (802.1X, hidden SSIDs).

Roadmap: GitHub Actions builds and Releases are planned but not done; for now
every build is local (`sudo ./build.sh`).

## CI builds and releases

`.github/workflows/build-iso.yml` builds the ISO in GitHub Actions
(Arch Linux container, `./build.sh --config config.example`), then boots it in
QEMU/KVM and runs `test/vm.sh iso` as an unattended install test. The ISO and
its `.sha256` are kept as a workflow artifact for 7 days.

It runs on manual dispatch (Actions tab, "Build ISO", "Run workflow") and
whenever a tag starting with `v` is pushed. Pushing a tag also publishes a
GitHub Release with the ISO and checksum attached:

    git tag v2026.12.13 && git push origin v2026.12.13

Verify a downloaded ISO with `sha256sum -c arch-autoinstall-*.iso.sha256`.

## License

MIT. See [LICENSE](LICENSE).
