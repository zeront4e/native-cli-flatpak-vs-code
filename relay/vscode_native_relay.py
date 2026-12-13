#!/usr/bin/env python3
"""vscode-native-relay — host-side pty daemon for Flatpak VS Code.

Gives VS Code (which runs in a Flatpak sandbox that cannot see the host's
/usr or its toolchain) a *real* host terminal:

  * every connection to the unix socket spawns the user's own shell on a
    dedicated kernel pty — interactive, NON-login by default, exactly what
    a regular VS Code terminal does (RELAY_LOGIN=1 switches to login/
    TTY-like). Since it runs on the host, git, your package manager,
    docker, ... all behave exactly as on the host
  * the VS Code terminal profile runs connect.py (sandbox side), which
    bridges VS Code's own pty to this socket over the loopback

No root required: this runs as a systemd *user* service:
    systemctl --user enable --now vscode-native-relay

Protocol (client -> server, then raw bytes):
    handshake: b"\x00V1" (3) + rows(>H) + cols(>H) + envjsonlen(>I) + envjson
               (the env blob is FILTERED: only the keys in FORWARD_ENV are
                exported into the host shell, CWD becomes its start dir;
                a non-object blob — or non-string values — is discarded and
                the session starts with no extra env)
    resize:    b"\x00RZ" (3) + rows(>H) + cols(>H)
               (a frame is consumed only when all 7 bytes are present; a
                partial frame at a chunk boundary is buffered until the next
                read; a lone 0x00 — Ctrl-@ — is plain input)
    otherwise: raw terminal input -> pty, pty output -> client (raw)

Security model (see README.md, "Security considerations"):
  * the socket is created with umask 0077 BEFORE bind() and chmod'ed to
    0600 — no window where another local user can reach it; there is no
    authentication beyond that (same-user only)
  * the client's env blob is NOT trusted: only FORWARD_ENV keys are
    exported into the host shell. An unfiltered blob would let a malicious
    process inside the VS Code sandbox (extensions, LSPs, ...) inject
    LD_PRELOAD / BASH_ENV / PATH and get host-side code execution
  * the VS Code shell-integration scripts are read per session from the
    Flatpak app install (root-owned, NOT mounted into the sandbox), never
    from the sandbox-writable relay dir — otherwise a one-time tamper with
    shellIntegration-*.zsh would persist as host-side code execution
  * the per-session wrapper ZDOTDIR lives under /run/user/<uid> (mode 0700,
    NOT mounted into the sandbox), so a sandbox process cannot rewrite the
    dotfiles the host shell is about to source
"""

import fcntl
import json
import os
import pty
import select
import shutil
import signal
import socket
import struct
import tempfile
import termios
import threading
import time

RELAY_DIR = os.path.expanduser("~/.local/share/vscode-relay")
SOCK_PATH = os.environ.get("RELAY_SOCK") or os.path.join(RELAY_DIR, "relay.sock")
SHELL = os.environ.get("RELAY_SHELL") or "/usr/bin/zsh"
# Default: EXACTLY what a regular VS Code terminal does — the shell is
# interactive but NON-login (VS Code never passes -l). "1": spawn with -l
# (login shell, like a TTY login — where most host PATH/toolchain setup
# lives; use this if your toolchain paths come from login-only files like
# .zprofile and you prefer a TTY over parity with VS Code).
LOGIN = os.environ.get("RELAY_LOGIN") == "1"
APP_ID = os.environ.get("RELAY_APP_ID") or "com.visualstudio.code"

# The only client-supplied environment variables that are exported into the
# host shell. The socket is reachable from any process of this user —
# including everything inside the VS Code sandbox — so the env blob is
# filtered; see the module docstring. CWD is handled separately (chdir,
# which fails safe).
FORWARD_ENV = frozenset((
    "TERM", "TERM_PROGRAM", "TERM_PROGRAM_VERSION",
    "LANG", "LC_ALL", "LC_CTYPE", "LC_MESSAGES", "LC_COLLATE",
    "LC_NUMERIC", "LC_TIME",
))

STATEDIR = None  # set in main(): scratch dir, invisible to the sandbox


def log(*args):
    print("vscode-native-relay:", *args, flush=True)


def winsize(fd, rows, cols):
    fcntl.ioctl(fd, termios.TIOCSWINSZ, struct.pack("HHHH", rows, cols, 0, 0))


def write_all(fd, data):
    """os.write may write only a PART of a chunk when the pty buffer is
    full (backpressure); a one-shot write would silently drop the tail —
    lost keystrokes on the input side, corrupted screen on the output."""
    while data:
        written = os.write(fd, data)
        data = data[written:]


def read_exact(sock, n):
    buf = b""
    while len(buf) < n:
        chunk = sock.recv(n - len(buf))
        if not chunk:
            raise OSError("connection closed during handshake")
        buf += chunk
    return buf


def state_dir():
    """Scratch space for the per-session wrapper ZDOTDIRs.

    It must NOT be visible to the sandbox: the relay dir
    (~/.local/share/...) is shared with the VS Code app read-write, and a
    malicious in-sandbox process could otherwise rewrite the dotfiles the
    host shell is about to source. /run/user/<uid> is not mounted into the
    sandbox; without it (e.g. linger-only sessions) we fall back to a
    hidden dir in $HOME, which the sandbox CAN still reach via
    /run/host/home — a warning is logged in that case."""
    runtime = os.path.join("/run/user", str(os.getuid()))
    if os.path.isdir(runtime):
        d = os.path.join(runtime, "vscode-relay")
    else:
        d = os.path.join(os.path.expanduser("~"), ".vscode-relay")
        log("WARNING: /run/user/%d unavailable — wrapper ZDOTDIRs go to %s,"
            " which IS visible to the sandbox" % (os.getuid(), d))
    os.makedirs(d, exist_ok=True)
    os.chmod(d, 0o700)
    return d


_SI_SCRIPTS = {
    ".zshenv": "shellIntegration-env.zsh",
    ".zprofile": "shellIntegration-profile.zsh",
    ".zshrc": "shellIntegration-rc.zsh",
    ".zlogin": "shellIntegration-login.zsh",
}


def find_integration_scripts():
    """Locate VS Code's zsh shell-integration scripts in the Flatpak app
    install (arch-agnostic).

    The app install is root-owned and NOT mounted into the sandbox, so a
    malicious in-sandbox process cannot swap the scripts for its own code.
    The sandbox-writable relay dir is deliberately NOT used as a source.
    Returns (scripts_dir, warning) or (None, None)."""
    roots = ["/var/lib/flatpak/app"]
    user_root = os.path.expanduser("~/.local/share/flatpak/app")
    if os.path.isdir(user_root):
        roots.append(user_root)
    for root in roots:
        app_dir = os.path.join(root, APP_ID)
        try:
            archs = os.listdir(app_dir)
        except OSError:
            continue
        for arch in archs:
            stable = os.path.join(app_dir, arch, "stable")
            if not os.path.isdir(stable):
                continue
            try:
                versions = ("active", *sorted(os.listdir(stable)))
            except OSError:
                continue
            for ver in versions:
                cand = os.path.join(
                    stable, ver, "files/extra/vscode/resources/app/out/"
                    "vs/workbench/contrib/terminal/common/scripts")
                if all(os.path.isfile(os.path.join(cand, s))
                       for s in _SI_SCRIPTS.values()):
                    warn = None
                    if root != "/var/lib/flatpak/app":
                        warn = ("shell-integration scripts come from the"
                                " user Flatpak install (visible to the"
                                " sandbox); a system install of %s is safer"
                                % APP_ID)
                    return cand, warn
    return None, None


def shell_integration_env():
    """Recreate VS Code's own zsh-injection for the relayed shell.

    VS Code normally gives zsh a temporary ZDOTDIR whose dotfiles are its
    shell-integration scripts (they source the user's REAL dotfiles via
    $USER_ZDOTDIR, then register the OSC-633 hooks that power VS Code's
    prompt markers, command decorations, and cwd tracking). It cannot do
    that for the `connect.py` profile (custom shell → "unsupportedShell"),
    so we do it here. The renderer parses OSC 633 from every terminal's
    stream, so the integration activates across the relay.

    Returns (env, workdir); ({}, None) when not applicable (not zsh,
    scripts not installed, or RELAY_SHELL_INTEGRATION=0)."""
    if not os.path.basename(SHELL).startswith("zsh") \
            or os.environ.get("RELAY_SHELL_INTEGRATION") == "0":
        return {}, None
    if STATEDIR is None:
        return {}, None
    scripts_dir, warn = find_integration_scripts()
    if scripts_dir is None:
        return {}, None
    if warn:
        log("WARNING:", warn)
    workdir = tempfile.mkdtemp(prefix="zdotdir-", dir=STATEDIR)
    for dotfile, src in _SI_SCRIPTS.items():
        shutil.copy2(os.path.join(scripts_dir, src),
                     os.path.join(workdir, dotfile))
    # Mirror VS Code's envMixin: VSCODE_INJECTION=1, ZDOTDIR=wrapper,
    # USER_ZDOTDIR=the user's real dot dir (~, or an outer ZDOTDIR if set).
    env = {
        "ZDOTDIR": workdir,
        "USER_ZDOTDIR": os.environ.get("ZDOTDIR") or os.path.expanduser("~"),
        "VSCODE_INJECTION": "1",
    }
    return env, workdir


def write_input(fd, pending, data):
    """Forward terminal input to the pty, honouring \\x00RZ resize frames.

    A frame is consumed only when all 7 bytes are present; a partial frame
    at the end of a chunk is returned to be merged with the next read
    (otherwise its bytes would leak into the shell as typed input — a
    frame split across two recv()s used to type garbage). A 0x00 that is
    not a frame prefix (e.g. Ctrl-@ followed by anything other than "RZ")
    is plain input and is forwarded as such. Typing that coalesced into
    the same chunk BEFORE a complete frame is delivered first, in order,
    and only then is the resize applied (dropping it used to silently eat
    keystrokes typed just before a resize). Trade-off: a 0x00 at the very
    end of a chunk is a valid frame prefix, so it is buffered until the
    next read (a lone Ctrl-@ typed alone is delivered with the next
    keystroke — the only way to keep split frames from leaking).
    Raises OSError when the pty is gone."""
    buf = pending + data
    out = bytearray()
    i = 0
    n = len(buf)
    while i < n:
        j = buf.find(b"\x00", i)
        if j < 0:
            out += buf[i:]
            i = n
            continue
        rest = buf[j:]
        # starts a resize frame iff it is a (possibly partial) prefix of
        # b"\x00RZ" + 4 size bytes: <=3 bytes must match the magic byte-for-
        # byte, >=3 bytes must carry the full magic
        if rest[:3] == b"\x00RZ" or (len(rest) < 3 and b"\x00RZ"[:len(rest)] == rest):
            if len(rest) < 7:
                # incomplete frame at the tail: hold it for the next chunk
                out += buf[i:j]
                if out:
                    write_all(fd, bytes(out))
                return buf[j:]
            # typing earlier in this SAME chunk (it coalesced with the
            # frame on the socket) must reach the shell first, in order —
            # a resize arriving in the same read used to silently eat the
            # keystrokes typed just before it
            out += buf[i:j]
            if out:
                write_all(fd, bytes(out))
                out = bytearray()
            rows, cols = struct.unpack(">HH", rest[3:7])
            if rows and cols:
                winsize(fd, rows, cols)
            i = j + 7
            continue
        # a lone 0x00 (Ctrl-@) or an unknown \x00 sequence: plain input
        out += buf[i:j + 1]
        i = j + 1
    if out:
        write_all(fd, bytes(out))
    return b""


def handle(sock):
    pid = None
    fd = None
    si_dir = None
    try:
        # ---------------- handshake ----------------
        try:
            if read_exact(sock, 3) != b"\x00V1":
                return
            rows, cols = struct.unpack(">HH", read_exact(sock, 4))
            jlen = struct.unpack(">I", read_exact(sock, 4))[0]
            extra = json.loads(read_exact(sock, min(jlen, 4096)) or b"{}")
        except Exception:
            # The handshake is entirely client-controlled, and the only
            # valid answer to ANY parse failure is dropping the connection.
            # Catch wide, not just (OSError, ValueError): on older CPython
            # a deeply nested blob (e.g. 4 KiB of '[') raises RecursionError
            # (a RuntimeError, NOT a ValueError) from json.loads, which
            # would otherwise escape into the worker thread.
            return  # (socket closed in finally)
        if not isinstance(extra, dict):
            extra = {}
        # CWD first: used only for chdir below (fails safe), never env.
        cwd = extra.pop("CWD", None)
        if not isinstance(cwd, str):
            cwd = None
        # Everything else: only the allowlisted keys, string values.
        # Anything a client sends that is not in FORWARD_ENV (LD_PRELOAD,
        # PATH, BASH_ENV, ZDOTDIR, ...) is dropped — see module docstring.
        extra = {k: v for k, v in extra.items()
                 if k in FORWARD_ENV and isinstance(v, str)}

        # ---------------- spawn the real host shell on a pty ----------------
        # CWD comes from the connector: VS Code spawned it in the workspace
        # folder (or the parent terminal's cwd for splits) — start the host
        # shell there so the terminal is context-aware. Fall back to $HOME.
        si_env, si_dir = shell_integration_env()
        env = dict(os.environ)
        env.update(extra)
        env.update(si_env)
        args = [os.path.basename(SHELL)]
        if LOGIN:
            args.append("-l")
        pid, fd = pty.fork()
        if pid == 0:
            # the daemon runs with umask 0077 (socket/state hygiene) and
            # would otherwise leak it into the shell: files created before
            # the rc files reset umask would come out 0600/0700 instead of
            # the 0644/0755 a regular VS Code terminal (session umask
            # 0022) would give.
            os.umask(0o022)
            if cwd:
                try:
                    os.chdir(cwd)
                except OSError:
                    pass  # path not visible on the host — keep $HOME
            try:
                os.execvpe(SHELL, args, env)
            finally:
                os._exit(127)

        if not (os.path.isfile(SHELL) and os.access(SHELL, os.X_OK)):
            # visible error instead of a silently dead terminal. Written to
            # the SOCKET (not the pty): the child already exited 127, and a
            # pty master write can race the slave closing — the client
            # prints whatever it receives, like the daemon-down hint.
            try:
                sock.sendall(("vscode-native-relay: %s not found or not"
                              " executable — fix RELAY_SHELL (or start the"
                              " shell)\n" % SHELL).encode())
            except OSError:
                pass
            try:
                os.close(fd)  # pty master is a plain int fd — close it
            except OSError:
                pass
            fd = None
            try:
                os.kill(pid, signal.SIGKILL)
                os.waitpid(pid, 0)
            except OSError:
                pass
            pid = None
            return

        log("session %d: %s%s %dx%d cwd=%s%s" % (
            pid, SHELL, " -l" if LOGIN else "", rows, cols,
            cwd or "$HOME", " (shell-integration)" if si_dir else ""))
        if rows and cols:
            winsize(fd, rows, cols)

        # ---------------- pump ----------------
        pending = b""
        while True:
            ready, _, _ = select.select([fd, sock], [], [])
            if fd in ready:
                try:
                    data = os.read(fd, 1 << 16)
                except OSError:
                    break
                if not data:
                    break
                sock.sendall(data)
            if sock in ready:
                try:
                    data = sock.recv(1 << 16)
                except OSError:
                    break
                if not data:
                    break
                pending = write_input(fd, pending, data)
    except OSError:
        pass
    finally:
        try:
            sock.close()
        except OSError:
            pass
        if fd is not None:
            try:
                os.close(fd)  # pty master is a plain int fd from pty.fork()
            except OSError:
                pass
        if pid is not None:
            # ask the remote shell to exit, give it 2 s, then force it
            # (closing the master above already HUPs the pty's foreground
            # process group)
            try:
                os.kill(pid, signal.SIGHUP)
            except OSError:
                pass
            # os.waitpid(WNOHANG) returns (0, 0) when there is nothing to
            # reap — only the real status of a REAPED child may fill
            # `status`, otherwise the escalation below is dead code and a
            # shell that survives SIGHUP leaks forever (verified: the (0, 0)
            # no-reap return used to set status=0 and skip the SIGKILL).
            status = None
            deadline = time.time() + 2
            while time.time() < deadline:
                try:
                    p, st = os.waitpid(pid, os.WNOHANG)
                    if p == pid:
                        status = st
                        break
                except ChildProcessError:
                    break
                time.sleep(0.01)
            if status is None:
                # A shell that ignores HUP (a trap in its rc files) must
                # not be left running, attached to a dead pty.
                try:
                    os.kill(pid, signal.SIGKILL)
                    os.waitpid(pid, 0)
                except OSError:
                    pass
        if si_dir:
            shutil.rmtree(si_dir, ignore_errors=True)
        if pid is not None:
            log("session %d ended" % pid)


def main():
    global STATEDIR
    # Anything we create (socket, state dir) must never be world-accessible,
    # even for the microseconds between bind() and chmod(): the default
    # umask would leave the socket 0755 and let another local user grab a
    # pty as us.
    os.umask(0o077)
    STATEDIR = state_dir()
    # A hard stop (systemctl stop, crash, reboot, kill) never runs the
    # per-session cleanup, and the wrapper ZDOTDIRs are throwaway by
    # definition — whatever zdotdir-* survives from a previous daemon
    # instance belongs to it and goes.
    for name in os.listdir(STATEDIR):
        if name.startswith("zdotdir-"):
            shutil.rmtree(os.path.join(STATEDIR, name), ignore_errors=True)
    os.makedirs(os.path.dirname(SOCK_PATH), exist_ok=True)
    if os.path.exists(SOCK_PATH):
        os.unlink(SOCK_PATH)  # stale socket from a previous run
    srv = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    srv.bind(SOCK_PATH)
    os.chmod(SOCK_PATH, 0o600)
    if not (os.path.isfile(SHELL) and os.access(SHELL, os.X_OK)):
        log("WARNING: RELAY_SHELL %s not found — terminals will not start"
            % SHELL)
    srv.listen(16)
    log("listening on %s (shell: %s%s)" % (SOCK_PATH, SHELL,
                                           " -l" if LOGIN else ""))
    while True:
        sock, _ = srv.accept()
        threading.Thread(target=handle, args=(sock,), daemon=True).start()


if __name__ == "__main__":
    main()
