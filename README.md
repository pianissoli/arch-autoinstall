# arch-autoinstall

A generic Arch Linux installer script (`install.sh`) for UEFI x86_64 machines,
plus a headless QEMU/KVM harness that tests it against the official Arch ISO.

Status: phase 2a (installer + VM test). The full README comes later.

The installer wipes a whole disk: GPT with 1 GiB EFI (/boot), swap (RAM, 2-16 GiB)
and ext4 root; GRUB; NetworkManager. It can optionally apply a dotfiles repo
described by an `autoinstall.conf` manifest. See `config.example`.

## Run the VM test

Requires qemu, edk2-ovmf, bsdtar, python3 and KVM. No root needed.

    test/vm.sh minimal   # base install, no dotfiles (fast)
    test/vm.sh full      # base install + the dotfiles from config.example
    test/vm.sh fetch     # only download and verify the ISO
    test/vm.sh verify    # re-boot the last installed VM disk and re-run the checks

Data lives in `~/.cache/arch-autoinstall/` (ISO, VM disk, logs).
