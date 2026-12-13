#!/usr/bin/env bash
# Runs once, as the user, at the first login on the installed system.
# One line is appended per run, so a second run would be visible.
set -Eeuo pipefail
if sudo -n true 2>/dev/null; then sudo_state=available; else sudo_state=unavailable; fi
printf 'phase=%s user=%s sudo_nopasswd=%s\n' "${AUTOINSTALL_PHASE:-}" "${AUTOINSTALL_USER:-}" "$sudo_state" \
    >>"$HOME/.first-login-hook-marker"
