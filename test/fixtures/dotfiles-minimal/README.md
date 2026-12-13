# dotfiles-minimal

Smallest useful arch-autoinstall dotfiles repo: a manifest, a package list and
one hook per phase. Each hook records the phase and whether passwordless sudo
was available. Used by `test/vm.sh firstlogin`; copy it as a starting point.
