#!/usr/bin/env python3
"""Drive the QEMU serial console (unix socket) for arch-autoinstall tests.

Usage: run-install.py install|interactive|wifi SOCK LOG BASE_URL | isoinstall SOCK LOG | verify SOCK LOG
Environment: VM_USER VM_HOST VM_PASSWORD VM_FULL
"""
import os
import re
import socket
import sys
import time

ANSI = re.compile(rb"\x1bP[^\x1b]*\x1b\\|\x1b\\|\x1b\[[0-9;?]*[!-/]*[A-Za-z]|\x1b\][^\x07\x1b]*(?:\x07|\x1b\\)|\x1b\[[0-9;?]*[A-Za-z]|\x1b[=>]|\x1b\(B|\r")


SHOW = re.compile(r"==>|ERROR|WARNING|FAILED|Install complete|Not in official")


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


def live_shell(c):
    """Log in as root on the live ISO serial console and switch to a plain bash."""
    print("Waiting for the live system shell...", flush=True)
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


def fetch(c, base, names):
    for name in names:
        rc, out = c.run("curl -fsS %s/%s -o /root/%s" % (base, name, name), 120)
        if rc:
            raise SystemExit("download of %s failed: %s" % (name, out))
    c.run("chmod +x /root/install.sh", 10)


def do_install(sock, logpath, base):
    c = Console(sock, logpath, show=SHOW)
    live_shell(c)
    fetch(c, base, ("install.sh", "config", "answers"))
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


def power_off_and_wait(c):
    c.send("poweroff\n")
    try:
        c.expect(rb"@@NEVER@@", 120)
    except TimeoutError:
        raise SystemExit("VM did not power off")


def typed_answers(c, pw, user, host, confirm, ssid_pick=None):
    """Answer the interactive prompts. ssid_pick=(ssid, passphrase) for the Wi-Fi flow."""
    if ssid_pick:
        ssid, passphrase = ssid_pick
        _, out = c.expect(rb"Choose network number: ", 120)
        mm = re.search(rb"^\s*(\d+)\) " + re.escape(ssid.encode()) + rb"\s*$", out, re.M)
        if not mm:
            raise SystemExit("SSID %r not in the network list: %r" % (ssid, out[-400:]))
        print("Wi-Fi list shows %s as number %s" % (ssid, mm.group(1).decode()), flush=True)
        c.send(mm.group(1).decode() + "\n")
        c.expect(rb"Passphrase for '" + re.escape(ssid.encode()) + rb"'[^:]*: ", 60)
        c.send(passphrase + "\n")
        c.expect(rb"Online via Wi-Fi", 180)
    c.expect(rb"Hostname \[[^\]]*\]: ", 600)
    c.send(host + "\n")
    c.expect(rb"Username \[[^\]]*\]: ", 30)
    c.send(user + "\n")
    c.expect(rb"Password for \w+: ", 30)
    c.send(pw + "\n")
    c.expect(rb"Repeat password: ", 30)
    c.send(pw + "\n")
    c.expect(rb"Type 'yes, wipe /dev/vda' to continue: ", 30)
    c.send(confirm + "\n")


def interactive_install_to_poweroff(c, pw, user, host, ssid_pick=None):
    c.buf = b""
    t0 = time.time()
    c.send("/root/install.sh --config /root/config\n")
    typed_answers(c, pw, user, host, "yes, wipe /dev/vda", ssid_pick)
    m, _ = c.expect(rb"(INSTALL FAILED|Reboot now\? \[Y/n\] )", 7200)
    if m is None or m.group(1) == b"INSTALL FAILED":
        raise SystemExit("INSTALL FAILED (see log)")
    c.send("n\n")
    c.expect(rb"Not rebooting\.", 30)
    power_off_and_wait(c)
    print("Install finished in %ds" % (time.time() - t0), flush=True)


def wait_online(c):
    """The live system may still be bringing the wired link up; do not let install.sh see a half-up network."""
    rc, out = c.run("w() { local i; for i in $(seq 1 60); do curl -fsS -m 5 -o /dev/null https://archlinux.org && return 0; sleep 3; done; return 1; }; w", 400)
    if rc:
        raise SystemExit("live system never came online: " + out)


def do_interactive(sock, logpath, base):
    """No --answers: type every answer; first exercise validation and the aborting path."""
    user, host, pw = os.environ["VM_USER"], os.environ["VM_HOST"], os.environ["VM_PASSWORD"]
    c = Console(sock, logpath, show=SHOW)
    live_shell(c)
    fetch(c, base, ("install.sh", "config"))
    wait_online(c)

    print("Negative path: invalid input, mismatched passwords, wrong confirmation", flush=True)
    c.buf = b""
    c.send("/root/install.sh --config /root/config\n")
    c.expect(rb"Hostname \[archtest\]: ", 300)
    c.send("-bad_host\n")
    c.expect(rb"Invalid hostname\.", 10)
    c.expect(rb"Hostname \[archtest\]: ", 10)
    c.send("\n")                      # empty answer takes the default
    c.expect(rb"Username \[tester\]: ", 10)
    c.send("Bad User\n")
    c.expect(rb"Invalid username", 10)
    c.expect(rb"Username \[tester\]: ", 10)
    c.send("\n")
    c.expect(rb"Password for tester: ", 10)
    c.send(pw + "\n")
    c.expect(rb"Repeat password: ", 10)
    c.send(pw + "x\n")
    c.expect(rb"Passwords are empty or do not match\.", 10)
    c.expect(rb"Password for tester: ", 10)
    c.send(pw + "\n")
    c.expect(rb"Repeat password: ", 10)
    c.send(pw + "\n")
    c.expect(rb"Type 'yes, wipe /dev/vda' to continue: ", 30)
    c.send("yes, wipe /dev/vdb\n")
    c.expect(rb"disk not confirmed; aborting", 30)
    c.expect(rb"# $", 30)
    rc, out = c.run("wipefs /dev/vda; echo wipefs-done", 30)
    ok1 = out == "wipefs-done"
    rc, out = c.run("lsblk -n -o NAME,TYPE /dev/vda | wc -l; findmnt -n /mnt; echo mnt=$?", 30)
    ok2 = out.split("\n")[0].strip() == "1" and out.endswith("mnt=1")
    print("%s abort left no signatures/partitions on /dev/vda (wipefs empty, lsblk 1 line, /mnt not mounted)"
          % ("PASS" if ok1 and ok2 else "FAIL"), flush=True)
    if not (ok1 and ok2):
        raise SystemExit("disk was touched by the aborted install")

    print("Positive path: defaults accepted, correct confirmation", flush=True)
    interactive_install_to_poweroff(c, pw, "", "")


def do_wifi(sock, logpath, base):
    user, host, pw = os.environ["VM_USER"], os.environ["VM_HOST"], os.environ["VM_PASSWORD"]
    ssid, passphrase = "autoinstall-test", "testpass123"
    c = Console(sock, logpath, show=SHOW)
    live_shell(c)
    fetch(c, base, ("install.sh", "config", "wifi-setup.sh"))
    print("Setting up the simulated access point (hwsim + netns)...", flush=True)
    rc, out = c.run("bash /root/wifi-setup.sh 2>&1 | tail -n 15", 600)
    print("  | " + out.replace("\n", "\n  | "), flush=True)
    if "wifi-setup: AP" not in out:
        raise SystemExit("wifi-setup failed")
    rc, out = c.run("ping -c1 -W3 10.0.2.2 >/dev/null 2>&1 || curl -fsS -m 5 -o /dev/null https://archlinux.org >/dev/null 2>&1; echo $?; "
                    "ip -br link | grep -c '^wlan'", 60)
    print("Offline check (first line must be nonzero): %s" % out.replace("\n", " | "), flush=True)
    if out.split("\n")[0] == "0":
        raise SystemExit("root namespace is still online; Wi-Fi path would not be exercised")
    rc, out = c.run("iwctl device list 2>&1 | sed 's/\\x1b\\[[0-9;]*m//g'; iwctl station list 2>&1 | sed 's/\\x1b\\[[0-9;]*m//g'; "
                    "systemctl is-active iwd; ip -br link", 30)
    print("  | " + out.replace("\n", "\n  | "), flush=True)
    interactive_install_to_poweroff(c, pw, user, host, (ssid, passphrase))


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


WIFI_NM = "/etc/NetworkManager/system-connections/autoinstall-test.nmconnection"
WIFI_CHECKS = [
    ("wifi profile mode/owner", "sudo -n stat -c '%a %U' " + WIFI_NM, r"^600 root$"),
    ("wifi profile fields", "sudo -n grep -E '^(type|ssid|key-mgmt|autoconnect)=' " + WIFI_NM,
     r"type=wifi\nautoconnect=true\nssid=autoinstall-test\nkey-mgmt=wpa-psk"),
    ("wifi psk present (value not shown)", "sudo -n grep -c '^psk=.\\+' " + WIFI_NM, r"^1$"),
    ("psk not in install log", "sudo -n grep -cF -- testpass123 /var/log/arch-autoinstall.log; true", r"^0$"),
]
FIRSTLOGIN_CHECKS = [
    ("tree installed (dotfiles package list)", "pacman -Q tree", r"^tree "),
    ("chroot hook marker", "cat ~/.chroot-hook-marker", r"^phase=chroot user=\w+ sudo_nopasswd=available$"),
    ("temp sudoers removed after hook", "sudo -n test ! -e /etc/sudoers.d/99-arch-autoinstall-temp && echo absent", r"absent"),
]
# Run right after the very first login, before sudo is primed with the password.
FIRST_LOGIN_MARKER = ("first-login marker", "cat ~/.first-login-hook-marker",
                      r"^phase=first-login user=\w+ sudo_nopasswd=unavailable$")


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
    extra = os.environ.get("VM_EXTRA", "")
    failed = 0

    def check(name, cmd, rx):
        nonlocal failed
        rc, out = c.run(cmd, 60)
        if name == "hostname":
            ok = out.strip() == host
        elif name == "dotfiles owner":
            ok = out.strip() == user
        else:
            ok = rc == 0 and (rx is None or re.search(rx, out, re.M) is not None)
        print("%s %s: %s" % ("PASS" if ok else "FAIL", name, out.replace("\n", " | ")[:150]), flush=True)
        failed += 0 if ok else 1

    if extra == "firstlogin":
        # This login is the first one: the profile.d hook has just run.
        check(*FIRST_LOGIN_MARKER)
        check("pending flag consumed", "ls ~/.arch-autoinstall-first-login-pending 2>&1; true", r"No such file")
    # Prime sudo (first-use lecture, timestamp) so the checks produce clean output.
    c.run("echo $VM_PASSWORD | sudo -S -p '' true", 30)
    c.buf = b""
    checks = list(CHECKS) + (FULL_CHECKS if os.environ.get("VM_FULL") == "1" else [])
    checks += {"wifi": WIFI_CHECKS, "firstlogin": FIRSTLOGIN_CHECKS}.get(extra, [])
    for name, cmd, rx in checks:
        check(name, cmd, rx)
    if extra == "firstlogin":
        print("Logging out and in again: the hook must not run twice", flush=True)
        c.buf = b""
        c.send("exit\n")
        c.expect(rb"login: $", 60)
        c.buf = b""
        login(c, user, pw, 120)
        time.sleep(1)
        c.run("stty cols 200", 10)
        check("hook did not run again", "wc -l < ~/.first-login-hook-marker", r"^1$")
    if failed:
        raise SystemExit("%d check(s) failed" % failed)
    print("All checks passed.")


def main():
    mode, sock, logpath = sys.argv[1:4]
    if mode == "install":
        do_install(sock, logpath, sys.argv[4])
    elif mode == "interactive":
        do_interactive(sock, logpath, sys.argv[4])
    elif mode == "wifi":
        do_wifi(sock, logpath, sys.argv[4])
    elif mode == "isoinstall":
        do_isoinstall(sock, logpath)
    else:
        do_verify(sock, logpath)


if __name__ == "__main__":
    main()
