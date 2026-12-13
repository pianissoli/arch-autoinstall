#!/usr/bin/env bash
# Runs once inside the new system's chroot, as the target user.
set -Eeuo pipefail
if sudo -n true 2>/dev/null; then sudo_state=available; else sudo_state=unavailable; fi
printf 'phase=%s user=%s sudo_nopasswd=%s\n' "${AUTOINSTALL_PHASE:-}" "${AUTOINSTALL_USER:-}" "$sudo_state" \
    >"$HOME/.chroot-hook-marker"
