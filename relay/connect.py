#!/usr/bin/env python3
"""vscode-native-relay client (sandbox side).

Run as the VS Code terminal profile.  Bridges VS Code's pty (stdin/stdout)
to the host-side relay daemon over a unix socket, so the other end of this
terminal is a *real host* terminal: the user's own login shell with the
host's full toolchain and filesystem access.

    VS Code pty  <->  this script  <->  unix socket  <->  relay daemon  <->  host pty (zsh)

If the relay daemon is not running, prints a hint and exits.
"""

import json
import os
import select
import signal
import socket
import struct
import sys
import termios

SOCK_PATH = os.environ.get("RELAY_SOCK") or os.path.expanduser(
    "~/.local/share/vscode-relay/relay.sock")


def make_raw(fd=0):
    """VS Code hands the bridge a real pty. The bridge is NOT a terminal
    program, so it must not leave that pty in its default mode: a fresh
    Linux pty still has output-side cooking (OPOST/ONLCR) and ICRNL, which
    would translate every newline the remote shell prints into \r\n (and
    every carriage return into \n) — desyncing the remote zle's cursor
    tracking. Symptoms: cursor jumping multiple steps on arrow keys, garbled
    redraws with literal escape text (e.g. "d^[[C"), broken backspace.

    In raw mode the pty is a byte-transparent pipe in both directions and
    the remote shell owns the terminal, exactly as with a real terminal.
    (Flag surgery rather than tty.cfmakeraw: explicit, and identical on
    every Python 3.)  Returns False when fd 0 is not a tty."""
    try:
        mode = termios.tcgetattr(fd)
    except termios.error:
        return False
    # CPython returns (iflag, oflag, CFLAG, LFLAG, ispeed, ospeed, cc) —
    # note: cflag comes BEFORE lflag.  Unpacking them swapped would silently
    # leave ICANON/ECHO set and the pty would stay cooked.
    iflag, oflag, cflag, lflag, ispeed, ospeed, cc = mode
    # input: pass every byte through unmodified
    iflag &= ~(termios.IGNBRK | termios.BRKINT | termios.PARMRK | termios.ISTRIP
               | termios.INLCR | termios.IGNCR | termios.ICRNL
               | termios.IXON | termios.IXOFF)
    # output: no translation (\n stays \n — this is the one that matters)
    oflag &= ~(termios.OPOST | termios.ONLCR | termios.OCRNL)
    # local: no echo, no line buffering, no signal generation by the driver
    lflag &= ~(termios.ECHO | termios.ECHONL | termios.ICANON | termios.ISIG
               | termios.IEXTEN)
    # control: 8-bit pass-through
    cflag &= ~(termios.CSIZE | termios.PARENB)
    cflag |= termios.CS8
    cc[termios.VMIN] = 1    # read() returns on the first byte
    cc[termios.VTIME] = 0
    try:
        termios.tcsetattr(fd, termios.TCSAFLUSH,
                          [iflag, oflag, cflag, lflag, ispeed, ospeed, cc])
    except termios.error as exc:
        # leaving the pty cooked breaks the terminal (see docstring) —
        # say so instead of failing silently
        sys.stderr.write(
            "vscode-native-relay: WARNING: could not set the pty to raw"
            " mode (%s) — the terminal will misbehave\n" % exc)
    return True


def write_all(fd, data):
    """os.write may write only a PART of a chunk when the pty buffer is
    full (VS Code not reading fast enough); a one-shot write would drop
    the tail and corrupt the screen."""
    while data:
        written = os.write(fd, data)
        data = data[written:]


def main():
    make_raw(0)
    # os.terminal_size is (columns, lines) — mind the order!
    try:
        cols, rows = os.get_terminal_size(0)
    except OSError:
        rows = cols = 0
    if not rows or not cols:
        rows, cols = 24, 80

    try:
        sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        sock.connect(SOCK_PATH)
    except OSError as exc:
        sys.stderr.write(
            "vscode-native-relay: cannot reach the host relay (%s)\n"
            "  start it with:  systemctl --user start vscode-native-relay\n"
            "  (the 'zsh' bundle profile works without the daemon, if built)\n"
            % exc
        )
        return 1

    # Context VS Code owns for its terminals — mirror it so the host shell
    # starts exactly where VS Code thinks the user is:
    #   CWD: the pty host spawned us in the workspace folder (or the
    #        parent terminal's cwd for splits) — the daemon chdirs to it.
    #   TERM_PROGRAM*: VS Code sets these for every integrated terminal.
    #   LANG/LC_*: the locale VS Code's terminals get (the daemon's systemd
    #              service env may differ from VS Code's process env).
    # The daemon forwards only these keys (a fixed allowlist) and drops the
    # rest of the blob.
    env_extra = {
        "TERM": os.environ.get("TERM", "xterm-256color"),
    }
    try:
        env_extra["CWD"] = os.getcwd()
    except OSError:
        pass  # cwd vanished behind us — the daemon falls back to $HOME
    for var in ("TERM_PROGRAM", "TERM_PROGRAM_VERSION", "LANG", "LC_ALL",
                "LC_CTYPE", "LC_MESSAGES", "LC_COLLATE", "LC_NUMERIC",
                "LC_TIME"):
        if os.environ.get(var):
            env_extra[var] = os.environ[var]
    payload = json.dumps(env_extra).encode()
    sock.sendall(b"\x00V1" + struct.pack(">HH", rows, cols)
                 + struct.pack(">I", len(payload)) + payload)  # magic is 3 bytes

    winch = []
    signal.signal(signal.SIGWINCH, lambda s, f: winch.append(1))

    try:
        while True:
            ready, _, _ = select.select([0, sock], [], [])
            if winch:
                winch.clear()
                try:
                    cols, rows = os.get_terminal_size(0)
                except OSError:
                    pass
                if rows and cols:
                    sock.sendall(b"\x00RZ" + struct.pack(">HH", rows, cols))  # 3-byte magic
            if 0 in ready:
                try:
                    data = os.read(0, 1 << 16)
                except OSError:
                    break
                if not data:
                    break
                sock.sendall(data)
            if sock in ready:
                data = sock.recv(1 << 16)
                if not data:
                    break
                write_all(1, data)
    except (OSError, KeyboardInterrupt):
        pass
    finally:
        try:
            sock.close()
        except OSError:
            pass
    return 0


if __name__ == "__main__":
    sys.exit(main())
