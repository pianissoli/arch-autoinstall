#!/usr/bin/env python3
"""Drive the QEMU serial console (unix socket) for arch-autoinstall tests.

Usage: run-install.py install SOCK LOG BASE_URL | isoinstall SOCK LOG | verify SOCK LOG
Environment: VM_USER VM_HOST VM_PASSWORD VM_FULL
"""
import os
import re
import socket
import sys
import time

ANSI = re.compile(rb"\x1bP[^\x1b]*\x1b\\|\x1b\\|\x1b\[[0-9;?]*[!-/]*[A-Za-z]|\x1b\][^\x07\x1b]*(?:\x07|\x1b\\)|\x1b\[[0-9;?]*[A-Za-z]|\x1b[=>]|\x1b\(B|\r")


class Console:
    def __init__(self, path, logpath, show=None):
        self.log = open(logpath, "wb")
        self.buf = b""
        self.raw = b""
        self.show = show
        self.s = socket.socket(socket.AF_UNIX)
        for _ in range(100):
            try:
                self.s.connect(path)
                break
            except OSError:
                time.sleep(0.2)
        else:
            raise SystemExit("cannot connect to serial socket")
        self.s.settimeout(1.0)
        self.eof = False
        self.pending = b""

    def _pump(self):
        try:
            d = self.s.recv(65536)
        except socket.timeout:
            return
        if not d:
            self.eof = True
            return
        self.log.write(d)
        self.log.flush()
        # Strip escapes on the accumulated stream; hold back a possibly incomplete tail.
        self.raw += d
        clean = ANSI.sub(b"", self.raw)
        ks = [x for x in (clean.rfind(b"\x1b"), clean.rfind(b"\x1b]"), clean.rfind(b"\x1bP")) if x != -1]
        k = min(ks) if ks else -1
        if k != -1 and len(clean) - k < 600:
            self.raw, clean = clean[k:], clean[:k]
        else:
            self.raw = b""
        self.buf += clean
        if self.show:
            self.pending += clean
            *lines, self.pending = self.pending.split(b"\n")
            for ln in lines:
                t = ln.decode("utf-8", "replace")
                if self.show.search(t):
                    print("  | " + t.strip(), flush=True)

    def send(self, text):
        self.s.sendall(text.encode())

    def expect(self, pattern, timeout, flags=0):
        rx = re.compile(pattern if isinstance(pattern, bytes) else pattern.encode(), flags)
        end = time.time() + timeout
        while time.time() < end:
            m = rx.search(self.buf)
            if m:
                out = self.buf[: m.end()]
                self.buf = self.buf[m.end():]
                return m, out
            if self.eof:
                return None, self.buf
            self._pump()
        raise TimeoutError("timeout waiting for %r; tail: %r" % (pattern, self.buf[-300:]))

    def run(self, cmd, timeout=60):
        """Run a shell command, return (exit status, output)."""
        self.buf = b""
        self.send('echo @@BEG@@; %s; echo "@@END@@$?"\n' % cmd)
        m, _ = self.expect(rb"@@BEG@@\n(.*?)@@END@@(\d+)", timeout, re.S)
        if m is None:
            raise RuntimeError("console closed while running: " + cmd)
        return int(m.group(2)), m.group(1).decode("utf-8", "replace").strip()


def login(c, user, password, timeout):
    c.send("\n")
    deadline = time.time() + timeout
    while time.time() < deadline:
        try:
            m, _ = c.expect(rb"(login: ?$|login: |Password: |[#$] $)", 20)
        except TimeoutError:
            c.send("\n")
            continue
        if m is None:
            raise RuntimeError("console closed during login")
        g = m.group(1)
        if g.startswith(b"login"):
            c.send(user + "\n")
        elif g.startswith(b"Password"):
            c.send(password + "\n")
        else:
            return
    raise TimeoutError("login timed out")


def do_install(sock, logpath, base):
    c = Console(sock, logpath, show=re.compile(r"==>|ERROR|WARNING|FAILED|Install complete|Not in official"))
    print("Waiting for the live system shell...", flush=True)
    # Probe with a sentinel
    # until the shell answers, then switch to a plain bash for predictable output.
    # No autologin on ttyS0: log in as root (empty password on the ISO).
    m, _ = c.expect(rb"archiso login: ", 300)
    if m is None:
        raise SystemExit("console closed before login prompt")
    c.send("root\n")
    time.sleep(3)
    deadline = time.time() + 120
    up = False
    while time.time() < deadline and not up:
        c.send("\n")
        c.send("echo @@UP@@$((1+1))\n")
        try:
            m, _ = c.expect(rb"@@UP@@2", 5)
        except TimeoutError:
            continue
        if m is None:
            raise SystemExit("console closed before shell")
        up = True
    if not up:
        raise SystemExit("live shell never appeared")
    c.send("exec env PS1='# ' TERM=dumb bash --norc --noprofile\n")
    time.sleep(2)
    c.run("stty cols 200", 20)
    for name in ("install.sh", "config", "answers"):
        rc, out = c.run("curl -fsS %s/%s -o /root/%s" % (base, name, name), 120)
        if rc:
            raise SystemExit("download of %s failed: %s" % (name, out))
    c.run("chmod +x /root/install.sh", 10)
    print("Running install.sh", flush=True)
    t0 = time.time()
    c.buf = b""
    c.send("/root/install.sh --config /root/config --answers /root/answers\n")
    m, out = c.expect(rb"(INSTALL FAILED|Powering off\.)", 7200)
    if m is None or m.group(1) == b"INSTALL FAILED":
        raise SystemExit("INSTALL FAILED (see %s)" % logpath)
    # wait for qemu to power off
    try:
        c.expect(rb"@@NEVER@@", 120)
    except TimeoutError:
        raise SystemExit("VM did not power off")
    print("Install finished in %ds" % (time.time() - t0), flush=True)


def do_isoinstall(sock, logpath):
    """Custom ISO: the installer autostarts on the autologin serial console."""
    c = Console(sock, logpath, show=re.compile(r"==>|ERROR|WARNING|FAILED|Install complete|Starting arch-autoinstall|Not in official"))
    print("Waiting for the autostarted installer on the serial console...", flush=True)
    t0 = time.time()
    m, _ = c.expect(rb"(INSTALL FAILED|Powering off\.)", 7200)
    if m is None or m.group(1) == b"INSTALL FAILED":
        raise SystemExit("INSTALL FAILED (see %s)" % logpath)
    try:
        c.expect(rb"@@NEVER@@", 120)
    except TimeoutError:
        raise SystemExit("VM did not power off")
    print("Install finished in %ds" % (time.time() - t0), flush=True)


CHECKS = [
    ("/boot mounted", "findmnt -n /boot", r"/boot\s+/dev/vda1\s+vfat"),
    ("swap active", "swapon --show=NAME,SIZE --noheadings", r"/dev/vda2"),
    ("NetworkManager enabled", "systemctl is-enabled NetworkManager", r"^enabled$"),
    ("hostname", "cat /etc/hostname", None),
    ("LANG", "cat /etc/locale.conf", r"LANG=en_US\.UTF-8"),
    ("locale.gen has pt_BR", "grep -c '^pt_BR.UTF-8' /etc/locale.gen", r"^[1-9]"),
    ("vconsole", "cat /etc/vconsole.conf", r"KEYMAP=br-abnt2"),
    ("id has wheel", "id", r"\bwheel\b"),
    ("temp sudoers absent", "sudo -n test ! -e /etc/sudoers.d/99-arch-autoinstall-temp && echo absent", r"absent"),
    ("wheel sudoers", "sudo -n cat /etc/sudoers.d/10-wheel", r"%wheel ALL=\(ALL:ALL\) ALL"),
    ("install log exists", "sudo -n ls -l /var/log/arch-autoinstall.log", r"arch-autoinstall\.log"),
    ("log has no password", "sudo -n grep -cF -- \"$VM_PASSWORD\" /var/log/arch-autoinstall.log; true", r"^0$"),
    ("ESP fallback loader", "ls /boot/EFI/BOOT/BOOTX64.EFI /boot/EFI/GRUB/grubx64.efi", r"BOOTX64.EFI"),
]
FULL_CHECKS = [
    ("dotfiles dir", "ls -d ~/.dotfiles/.git", r"\.dotfiles/\.git"),
    ("dotfiles owner", "stat -c %U ~/.dotfiles", None),
    ("xidlehook, yay-bin", "pacman -Q xidlehook yay-bin", r"xidlehook .*\n.*yay-bin "),
    ("i3 config link", "ls -l ~/.config/i3", r"i3"),
    ("bluetooth+docker enabled", "systemctl is-enabled bluetooth docker", r"^enabled\nenabled$"),
    ("id has docker", "id", r"\bdocker\b"),
    ("pam_gnome_keyring x2", "grep -c pam_gnome_keyring /etc/pam.d/login", r"^2$"),
    ("gnome-keyring socket global enable", "test -L /etc/systemd/user/sockets.target.wants/gnome-keyring-daemon.socket && echo link-ok; find /etc/systemd/user -name 'gnome-keyring-daemon.socket' 2>/dev/null", r"link-ok"),
    ("flathub system remote", "flatpak remotes --system", r"flathub"),
    ("~/.bashrc into dotfiles", "readlink -f ~/.bashrc", r"/home/\w+/\.dotfiles/"),
    ("xorg keyboard conf", "cat /etc/X11/xorg.conf.d/00-keyboard.conf", r"."),
]


def do_verify(sock, logpath):
    user = os.environ["VM_USER"]
    pw = os.environ["VM_PASSWORD"]
    host = os.environ["VM_HOST"]
    c = Console(sock, logpath)
    print("Waiting for the installed system login...", flush=True)
    login(c, user, pw, 400)
    time.sleep(1)
    c.run("stty cols 200", 10)
    c.run("unalias -a; export VM_PASSWORD=%s" % pw, 10)
    # Prime sudo (first-use lecture, timestamp) so the checks produce clean output.
    c.run("echo $VM_PASSWORD | sudo -S -p '' true", 30)
    c.buf = b""
    failed = 0
    checks = list(CHECKS) + (FULL_CHECKS if os.environ.get("VM_FULL") == "1" else [])
    for name, cmd, rx in checks:
        rc, out = c.run(cmd, 60)
        if name == "hostname":
            ok = out.strip() == host
        elif name == "dotfiles owner":
            ok = out.strip() == user
        else:
            ok = rc == 0 and (rx is None or re.search(rx, out, re.M) is not None)
        print("%s %s: %s" % ("PASS" if ok else "FAIL", name, out.replace("\n", " | ")[:150]), flush=True)
        failed += 0 if ok else 1
    if failed:
        raise SystemExit("%d check(s) failed" % failed)
    print("All checks passed.")


def main():
    mode, sock, logpath = sys.argv[1:4]
    if mode == "install":
        do_install(sock, logpath, sys.argv[4])
    elif mode == "isoinstall":
        do_isoinstall(sock, logpath)
    else:
        do_verify(sock, logpath)


if __name__ == "__main__":
    main()
