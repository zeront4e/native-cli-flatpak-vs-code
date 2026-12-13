#!/usr/bin/env bash
#
# setup.sh — make Flatpak VS Code behave like the host system.
#
# Two parts:
#   1. Native terminal relay (PRIMARY): a small host-side daemon that gives
#      VS Code's integrated terminal a *real host* pty — the user's own
#      login shell with the host's full toolchain and the real /usr.
#   2. Host-shell bundle (FALLBACK): a self-contained zsh+ncurses+terminfo
#      under ~/.local/share/flatpak-host-zsh, used by the "zsh" profile and
#      as $SHELL for other sandboxed processes.
#
# Works on any Linux distro with Flatpak + a systemd user session; the
# bundle is built from source, so nothing depends on distro packages.
#
# Idempotent: safe to re-run at any time (e.g. to track a newer zsh release).
#
#   ./setup.sh                    # build zsh 5.9.2 (the version this was verified with)
#   ZSH_VERSION=5.9.3 ./setup.sh  # track a newer zsh release
#
# Overrides (environment variables — see the Portability table in README.md):
#   RELAY_SHELL        host shell the relay spawns              (default /usr/bin/zsh)
#   ZSH_VERSION        zsh version for the fallback bundle      (default 5.9.2)
#   NCURSES_VERSION    ncurses version for the fallback bundle  (default 6.6)
#   FONT_FAMILY        VS Code terminal font family             (default: auto-detect
#                      a "Nerd Font" family in the sandbox; none → leave alone)
#   STUB_TOOLS         space-separated host-only tools your rc files call (e.g.
#                      "go"); silent stubs are placed in the bundle's bin/
#   HOST_TERMINFO_DIR  host terminfo DB to seed the bundle      (default: auto-detect)
#   APP_ID             Flatpak app id                           (default com.visualstudio.code)
#   RELAY_LOGIN        0 = no -l (default — exactly what a regular VS Code
#                      terminal does: interactive, non-login); 1 = spawn
#                      with -l (TTY-login-like — where most host PATH
#                      setup lives; use when your toolchain paths come
#                      from login-only files)
#   ZSH_SHA256         pin the zsh tarball's sha256 (RECOMMENDED; empty = no check)
#   NCURSES_SHA256     pin the ncurses tarball's sha256 (RECOMMENDED; empty = no check)
#
# Building the bundle needs curl, tar, make and a C compiler:
#   Arch: pacman -S base-devel curl    Debian/Ubuntu: apt install build-essential curl
#   Fedora: dnf groupinstall "Development Tools" curl
#
# See README.md for the full explanation.

set -euo pipefail

ZSH_VERSION="${ZSH_VERSION:-5.9.2}"
NCURSES_VERSION="${NCURSES_VERSION:-6.6}"
# Shell the relay daemon spawns per terminal. NOTE: /etc/passwd may still say
# bash — this is the shell you actually use (override if you switch).
RELAY_SHELL="${RELAY_SHELL:-/usr/bin/zsh}"
APP_ID="${APP_ID:-com.visualstudio.code}"
# VS Code terminal font family. Empty → auto-detect a "Nerd Font" family
# visible inside the sandbox; if none is found the setting is left alone.
FONT_FAMILY="${FONT_FAMILY:-}"
# Host-only tools your shell rc files call (e.g. "go terraform"): silent
# stubs are placed in the bundle's bin/ so the fallback terminal stays quiet.
STUB_TOOLS="${STUB_TOOLS:-}"
# Host terminfo DB to seed the bundle (auto-detected if empty).
HOST_TERMINFO_DIR="${HOST_TERMINFO_DIR:-}"
# 0 = interactive non-login (default; exactly what a regular VS Code
# terminal does); 1 = login shell (-l), TTY-login-like.
RELAY_LOGIN="${RELAY_LOGIN:-0}"
# Integrity pins for the source tarballs (see "Security considerations" in
# README.md): sha256sum of the downloaded archive; empty = download is
# trusted on first sight (HTTPS only).
ZSH_SHA256="${ZSH_SHA256:-}"
NCURSES_SHA256="${NCURSES_SHA256:-}"
BUNDLE="${HOME}/.local/share/flatpak-host-zsh"
RELAY_DIR="${HOME}/.local/share/vscode-relay"
RELAY_UNIT="vscode-native-relay.service"
REPO_DIR="$(cd "$(dirname "$0")" && pwd)"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

# Integrity check for the downloaded source tarballs (see the README,
# "Security considerations"): pass "sha256  file" — a mismatch fails the
# setup, an empty pin skips the check (HTTPS-only trust).
verify_sha() {  # $1 = expected sha256 ("" = skip), $2 = file
  if [ -n "$1" ]; then
    echo "$1  $2" | sha256sum -c - >/dev/null 2>&1 || {
      echo "ERROR: sha256 mismatch for $2 (expected $1)" >&2
      echo "  delete the pin (or fix it) and re-run; do NOT run an" >&2
      echo "  unpinned build of your login shell on an untrusted network" >&2
      exit 1; }
  fi
}

# The bundle and the shell-integration scripts are zsh-specific; skip them
# entirely when the relay shell is not zsh (a fish/bash relay needs neither).
WANT_ZSH_BUNDLE=0
case "$(basename "$RELAY_SHELL")" in zsh*) WANT_ZSH_BUNDLE=1 ;; esac

echo "==> Relay dir     : $RELAY_DIR (native host terminal for VS Code)"
if [ "$WANT_ZSH_BUNDLE" = 1 ]; then
  echo "==> Target bundle : $BUNDLE (fallback shell inside the sandbox)"
  echo "==> zsh           : $ZSH_VERSION (built from source with --prefix=$BUNDLE)"
  echo "==> ncurses       : $NCURSES_VERSION (unversioned, to match the Flatpak runtime ABI)"
else
  echo "==> Relay shell   : $(basename "$RELAY_SHELL") is not zsh — skipping the zsh" \
       "bundle and the shell-integration scripts"
fi

command -v flatpak >/dev/null || { echo "ERROR: flatpak not found" >&2; exit 1; }
flatpak info "$APP_ID" >/dev/null 2>&1 || {
  echo "ERROR: $APP_ID is not installed as a Flatpak" >&2; exit 1; }

# --------------------------------------------------- 1) native terminal relay
# The Flatpak sandbox cannot see the host /usr (the host's toolchain). This
# daemon runs OUTSIDE the sandbox (systemd user service) and hands every
# connection a real host pty; the VS Code terminal profile runs relay/connect.py,
# a tiny bridge between VS Code's pty and the daemon's unix socket.
echo "==> Installing relay scripts to $RELAY_DIR"
[ -f "$REPO_DIR/relay/vscode_native_relay.py" ] && [ -f "$REPO_DIR/relay/connect.py" ] || {
  echo "ERROR: relay/ sources not found next to setup.sh ($REPO_DIR)" >&2; exit 1; }
mkdir -p "$RELAY_DIR"
install -m 0755 "$REPO_DIR/relay/vscode_native_relay.py" "$RELAY_DIR/"
install -m 0755 "$REPO_DIR/relay/connect.py" "$RELAY_DIR/"

# VS Code's zsh shell-integration scripts (prompt markers, command
# decorations, cwd tracking). The daemon reads them per session straight
# from the Flatpak app install (root-owned, NOT mounted into the sandbox —
# see "Security considerations" in README.md); this copy under the relay
# dir is kept as a verification sentinel (and reference). Re-running after
# a VS Code update refreshes it.
# (If the install is not found, the daemon simply skips the integration.)
if [ "$WANT_ZSH_BUNDLE" = 1 ]; then
SI_SRC=""
# layout: app/<app-id>/<arch>/stable/<version|active>/files/... (one
# component before "stable" — the arch; "current" symlinks to it)
for cand in /var/lib/flatpak/app/"$APP_ID"/*/stable/*/files/extra/vscode \
            /var/lib/flatpak/app/"$APP_ID"/*/stable/active/files/extra/vscode; do
  cand="$cand/resources/app/out/vs/workbench/contrib/terminal/common/scripts"
  if [ -f "$cand/shellIntegration-rc.zsh" ]; then SI_SRC="$cand"; break; fi
done
if [ -n "$SI_SRC" ]; then
  echo "==> Installing shell-integration scripts from $SI_SRC"
  mkdir -p "$RELAY_DIR/shell-integration"
  for f in shellIntegration-env.zsh shellIntegration-profile.zsh \
           shellIntegration-rc.zsh shellIntegration-login.zsh; do
    install -m 0644 "$SI_SRC/$f" "$RELAY_DIR/shell-integration/"
  done
else
  echo "WARNING: VS Code shell-integration scripts not found —" \
       "the relayed terminal will lack VS Code shell integration"
fi
fi

echo "==> Installing systemd user unit ~/.config/systemd/user/$RELAY_UNIT"
mkdir -p "${HOME}/.config/systemd/user"
cat > "${HOME}/.config/systemd/user/$RELAY_UNIT" <<EOF
[Unit]
Description=Native terminal relay for Flatpak VS Code (host-side pty daemon)
After=network.target

[Service]
Type=simple
ExecStart=$(command -v python3) $RELAY_DIR/vscode_native_relay.py
Environment=RELAY_SHELL=$RELAY_SHELL
Environment=RELAY_LOGIN=$RELAY_LOGIN
Restart=on-failure
RestartSec=2

[Install]
WantedBy=default.target
EOF
systemctl --user daemon-reload
systemctl --user enable "$RELAY_UNIT"
# restart (not just --now): a script update must actually take effect
systemctl --user restart "$RELAY_UNIT"
systemctl --user is-active "$RELAY_UNIT" >/dev/null || {
  echo "ERROR: relay daemon did not start" >&2; exit 1; }

echo "==> Exposing $RELAY_DIR to the sandbox"
flatpak override --user --filesystem="$RELAY_DIR" "$APP_ID"

if [ "$WANT_ZSH_BUNDLE" = 1 ]; then
for c in curl tar make; do
  command -v "$c" >/dev/null || {
    echo "ERROR: '$c' is required to build the bundle" >&2; exit 1; }
done
command -v cc >/dev/null 2>&1 || command -v gcc >/dev/null 2>&1 || {
  echo "ERROR: a C compiler (cc/gcc) is required to build the bundle." >&2
  echo "  Arch: pacman -S base-devel    Debian/Ubuntu: apt install build-essential"
  echo "  Fedora: dnf groupinstall 'Development Tools'" >&2; exit 1; }

case "$BUNDLE" in
  "$HOME/.local/share/flatpak-host-zsh") : ;;
  *) echo "ERROR: refusing to touch unexpected path: $BUNDLE" >&2; exit 1 ;;
esac
# Wipe FIRST: everything below installs into the bundle (ncurses libs and
# terminfo DB included) — wiping later would orphan the zsh binary from its
# ncurses. (Full rebuild from scratch also clears old version dirs.)
rm -rf "$BUNDLE"

# ncurses is built with --prefix=$BUNDLE on purpose: the terminfo library
# then looks up $TERM in $BUNDLE/share/terminfo (self-contained terminfo DB).
# If the DB were missing, zsh's zle would run without any cursor sequences
# and backspace would "not work" (a single space is emitted instead of
# cursor-left/space/cursor-left).
echo "==> Building ncurses (prefix = bundle, so the terminfo DB path is self-contained)"
curl -fsSL "https://ftp.gnu.org/gnu/ncurses/ncurses-${NCURSES_VERSION}.tar.gz" -o "$WORK/ncurses.tar.gz"
verify_sha "$NCURSES_SHA256" "$WORK/ncurses.tar.gz"
tar -xf "$WORK/ncurses.tar.gz" -C "$WORK"
(
  cd "$WORK/ncurses-${NCURSES_VERSION}"
  ./configure --prefix="$BUNDLE" --with-shared --with-termlib \
      --without-manpages --without-cxx-binding --without-pc --without-ada --without-python \
      > "$WORK/ncurses-configure.log" 2>&1
  make -j"$(nproc)" > "$WORK/ncurses-make.log" 2>&1
  make install > /dev/null
)

# ---------------------------------------------------------------- zsh
# links against the ncurses just installed into $BUNDLE/lib (its headers are
# in $BUNDLE/include; rpath points into $BUNDLE/lib).
echo "==> Building zsh"
# zsh.org serves the flat layout pub/zsh-X.Y.Z.tar.xz (there is no
# pub/<major>/ subdirectory — an older fallback to one 404'd); zsh.org
# also publishes pub/SHA256SUM and .asc signatures if you want to pin
# ZSH_SHA256 from the official sum instead of computing it yourself.
curl -fsSL "https://www.zsh.org/pub/zsh-${ZSH_VERSION}.tar.xz" -o "$WORK/zsh.tar.xz"
verify_sha "$ZSH_SHA256" "$WORK/zsh.tar.xz"
tar -xf "$WORK/zsh.tar.xz" -C "$WORK"
(
  cd "$WORK/zsh-${ZSH_VERSION}"
  # Absolute rpath (not \$ORIGIN): zsh's build runs make, which would eat
  # \$ORIGIN; an absolute path also applies to every module linked with the
  # same LDFLAGS. --disable-new-dtags => classic DT_RPATH, which the dynamic
  # loader inherits when resolving dependencies of dlopen'd modules.
  ./configure --prefix="$BUNDLE" \
      CFLAGS="-I$BUNDLE/include" \
      LDFLAGS="-L$BUNDLE/lib -Wl,--disable-new-dtags -Wl,-rpath,$BUNDLE/lib" \
      > "$WORK/zsh-configure.log" 2>&1
  make -j"$(nproc)" > "$WORK/zsh-make.log" 2>&1
  make install > /dev/null
)

# ------------------------------------------------- bundle: terminfo + stubs
# Seed the bundle's terminfo DB from the host's (zle needs a working terminal
# description or backspace "doesn't work" — see README).
if [ -z "$HOST_TERMINFO_DIR" ]; then
  for d in /usr/share/terminfo /usr/lib/terminfo /lib/terminfo; do
    if [ -d "$d" ] && [ -n "$(ls "$d" 2>/dev/null | head -n1)" ]; then
      HOST_TERMINFO_DIR="$d"
      break
    fi
  done
fi
[ -n "$HOST_TERMINFO_DIR" ] && [ -d "$HOST_TERMINFO_DIR" ] || {
  echo "ERROR: no host terminfo DB found (set HOST_TERMINFO_DIR)" >&2; exit 1; }
echo "==> Installing terminfo database from $HOST_TERMINFO_DIR (required for zle cursor handling)"
rm -rf "$BUNDLE/share/terminfo"
mkdir -p "$BUNDLE/share/terminfo"
# every subdirectory of the host DB — NOT a fixed letter list: alacritty
# lives under a/, gnome-* under g/, konsole under k/, rxvt under r/, ...
# (a missing entry leaves that TERM without a description in the bundle)
for d in "$HOST_TERMINFO_DIR"/*/; do
  cp -a "$d" "$BUNDLE/share/terminfo/"
done
grep -qs xterm-256color <(ls "$BUNDLE/share/terminfo/x/") \
  || { echo "ERROR: xterm-256color terminfo entry missing after copy" >&2; exit 1; }

echo "==> Finalizing bundle (slim lib/, stubs: ${STUB_TOOLS:-none})"
# keep only the shared libs zsh needs
( cd "$BUNDLE/lib" && rm -f libformw* libmenuw* libpanelw* libncurses.so* libtinfo.so* *.a )
# Host-only tools your rc files call are unreachable in the sandbox; a silent
# stub keeps the fallback terminal free of "command not found" chatter.
for tool in $STUB_TOOLS; do
  case "$tool" in */*|"")
    echo "ERROR: bad STUB_TOOLS entry: '$tool' (bare command names only)" >&2
    exit 1 ;;
  esac
  printf '#!/bin/sh\nexit 127\n' > "$BUNDLE/bin/$tool"
  chmod +x "$BUNDLE/bin/$tool"
done

fi   # end WANT_ZSH_BUNDLE: bundle build section

# ------------------------------------------------------------ overrides
if [ "$WANT_ZSH_BUNDLE" = 1 ]; then
  echo "==> Applying flatpak overrides (user level)"
  flatpak override --user --filesystem="$BUNDLE" "$APP_ID"
  flatpak override --user --env="SHELL=$BUNDLE/bin/zsh" "$APP_ID"
  flatpak override --user --env="PATH=$BUNDLE/bin:/app/bin:/usr/bin" "$APP_ID"
else
  echo "==> (relay-only setup: no bundle overrides)"
fi

# ---------------------------------------------------------- VS Code settings
# Flatpak remaps XDG_CONFIG_HOME: VS Code Flatpak reads $VS_SETTINGS below,
# NOT ~/.config/Code/User/settings.json (that one only matters if you ever
# run a non-Flatpak VS Code — we keep it in sync too, as a mirror).
VS_SETTINGS="${HOME}/.var/app/${APP_ID}/config/Code/User/settings.json"
NATIVE_SETTINGS="${HOME}/.config/Code/User/settings.json"

# Auto-detect a "Nerd Font" family visible INSIDE the sandbox (user fonts
# are shared there at /run/host/user-fonts). Only the primary family of each
# font file counts; the first match in sorted order wins. If nothing is
# found the fontFamily setting is left alone.
if [ -z "$FONT_FAMILY" ]; then
  FONT_FAMILY="$(flatpak run --command=fc-list "$APP_ID" : family 2>/dev/null \
      | awk -F, '{print $1}' | sort -u | grep -i 'nerd font' | head -n1 || true)"
  [ -n "$FONT_FAMILY" ] || FONT_FAMILY="$(fc-list : family 2>/dev/null \
      | awk -F, '{print $1}' | sort -u | grep -i 'nerd font' | head -n1 || true)"
  if [ -n "$FONT_FAMILY" ]; then
    echo "==> Terminal font : $FONT_FAMILY (detected; set FONT_FAMILY to override)"
  else
    echo "==> Terminal font : no Nerd Font family found — leaving the setting alone"
  fi
fi

merge_settings() {  # $1 = settings.json path
  # on failure (e.g. JSONC comments — VS Code settings are NOT plain JSON)
  # the file is left untouched, the .bak is still there, and python prints
  # what to do; set -e then aborts the setup.
  python3 - "$1" "$BUNDLE" "$FONT_FAMILY" "$RELAY_DIR" "$WANT_ZSH_BUNDLE" <<'EOF'
import json, sys, collections, os
p, bundle, font, relay, want_zsh = sys.argv[1:6]
try:
    with open(os.path.expanduser(p)) as f:
        d = json.load(f, object_pairs_hook=collections.OrderedDict)
except json.JSONDecodeError as e:
    sys.stderr.write(
        "ERROR: %s is not parseable as JSON (%s).\n"
        "  VS Code settings are JSONC: comments and trailing commas are\n"
        "  legal there but not in plain JSON, so this script cannot merge\n"
        "  such a file automatically. Strip the comments/trailing commas\n"
        "  (a .bak of the original was kept next to the file) and re-run\n"
        "  ./setup.sh.\n" % (p, e))
    sys.exit(1)
new = collections.OrderedDict()
for k, v in d.items():
    new[k] = v
if font:
    new["terminal.integrated.fontFamily"] = font
profs = new.setdefault("terminal.integrated.profiles.linux", collections.OrderedDict())
# primary: real host terminal via the relay daemon
profs["Host (native terminal)"] = {"path": relay + "/connect.py"}
# fallback: self-contained bundle zsh inside the sandbox
if want_zsh == "1":
    zsh_p = profs.get("zsh")
    if isinstance(zsh_p, dict):
        zsh_p["path"] = bundle + "/bin/zsh"
    else:
        profs["zsh"] = {"path": bundle + "/bin/zsh"}
new["terminal.integrated.defaultProfile.linux"] = "Host (native terminal)"
new["terminal.external.linuxExec"] = relay + "/connect.py"
with open(os.path.expanduser(p), "w") as f:
    json.dump(new, f, indent=4, ensure_ascii=False)
    f.write("\n")
EOF
}

if [ -f "$VS_SETTINGS" ] && command -v python3 >/dev/null; then
  [ -f "${VS_SETTINGS}.bak" ] || cp -a "$VS_SETTINGS" "${VS_SETTINGS}.bak"
  echo "==> Merging settings into $VS_SETTINGS (backup: .bak)"
  merge_settings "$VS_SETTINGS"
elif [ ! -f "$VS_SETTINGS" ]; then
  echo "==> Creating $VS_SETTINGS"
  mkdir -p "$(dirname "$VS_SETTINGS")"
  font_line=""
  if [ -n "$FONT_FAMILY" ]; then
    font_line="    \"terminal.integrated.fontFamily\": \"$FONT_FAMILY\","
  fi
  zsh_line=""
  if [ "$WANT_ZSH_BUNDLE" = 1 ]; then
    zsh_line=",
        \"zsh\": {
            \"path\": \"$BUNDLE/bin/zsh\"
        }"
  fi
  cat > "$VS_SETTINGS" <<EOF
{
$font_line
    "terminal.integrated.profiles.linux": {
        "Host (native terminal)": {
            "path": "$RELAY_DIR/connect.py"
        }$zsh_line
    },
    "terminal.integrated.defaultProfile.linux": "Host (native terminal)",
    "terminal.external.linuxExec": "$RELAY_DIR/connect.py"
}
EOF
else
  echo "WARNING: $VS_SETTINGS exists but python3 is unavailable — merge manually:"
  if [ -n "$FONT_FAMILY" ]; then
    echo "    \"terminal.integrated.fontFamily\": \"$FONT_FAMILY\""
  fi
  echo "    \"terminal.integrated.profiles.linux\": add"
  echo "        \"Host (native terminal)\": { \"path\": \"$RELAY_DIR/connect.py\" }"
  if [ "$WANT_ZSH_BUNDLE" = 1 ]; then
    echo "        \"zsh\": { \"path\": \"$BUNDLE/bin/zsh\" }"
  fi
  echo "    \"terminal.integrated.defaultProfile.linux\": \"Host (native terminal)\""
fi

# mirror for a (hypothetical) non-Flatpak VS Code; only if it exists, so we
# never create settings for an app that isn't installed
if [ -f "$NATIVE_SETTINGS" ] && command -v python3 >/dev/null; then
  [ -f "${NATIVE_SETTINGS}.bak" ] || cp -a "$NATIVE_SETTINGS" "${NATIVE_SETTINGS}.bak"
  echo "==> Merging settings into $NATIVE_SETTINGS (mirror, backup: .bak)"
  merge_settings "$NATIVE_SETTINGS"
fi

# ------------------------------------------------------------- verify
echo "==> Verifying the relay daemon"
systemctl --user is-active "$RELAY_UNIT" >/dev/null || {
  echo "ERROR: relay daemon not running" >&2; exit 1; }
[ -S "$RELAY_DIR/relay.sock" ] || { echo "ERROR: relay socket missing" >&2; exit 1; }
if command -v python3 >/dev/null; then
  python3 - "$RELAY_DIR" <<'EOF' || { echo "ERROR: relay handshake failed" >&2; exit 1; }
import os, re, socket, struct, sys, time
s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
s.connect(sys.argv[1] + "/relay.sock")
s.sendall(b"\x00V1" + struct.pack(">HH", 30, 100) + struct.pack(">I", 2) + b"{}")
s.settimeout(15)
data = b""
s.sendall(b"echo RELAYOK_PROBE\n")
deadline = time.time() + 15
while time.time() < deadline:
    try:
        chunk = s.recv(1 << 20)
    except socket.timeout:
        break
    if not chunk:
        break
    data += chunk
    # distinguish real command output from the ECHO of the typed line:
    # the echo always carries the word "echo " directly before the probe,
    # the output never does (it follows a newline or a shell-integration
    # sequence such as p10k's OSC 133 "command start", so it is NOT at a
    # line start — no line anchor). (The old probe relied on $UID
    # expansion, which fish et al. do not provide — the setup would then
    # fail for any non-POSIX shell.)
    if re.search(rb"(?<!echo )RELAYOK_PROBE", data):
        break
s.close()
sys.exit(0 if re.search(rb"(?<!echo )RELAYOK_PROBE", data) else 1)
EOF
  echo "relay check: OK (real host shell answers over the socket)"
fi

# Connector raw-pty check: VS Code spawns the profile on a pty in the kernel's
# default COOKED mode. If the connector left it that way, the local line
# discipline becomes a second, invisible terminal emulator: it re-echoes keys
# (arrows appear as literal "^[[C"), line-buffers input, and ICRNL/ONLCR
# double-translate \r and \n — desyncing the remote zle's cursor tracking.
# The connector must put the pty into raw mode (byte-transparent pipe).
if command -v python3 >/dev/null; then
  python3 - "$RELAY_DIR" "$RELAY_SHELL" <<'EOF' || { echo "ERROR: connector raw-pty check failed" >&2; exit 1; }
import atexit, fcntl, os, pty, select, shutil, signal, struct, sys, termios, time
RELAY_DIR = sys.argv[1]
SHELL = sys.argv[2]
conn = os.path.join(RELAY_DIR, "connect.py")
# A stand-in for the VS Code workspace folder: the connector is spawned
# with this cwd (like the pty host does) and must propagate it to the
# host shell. (Unique per run: parallel setup.sh runs must not collide.)
testdir = "/tmp/vscode-relay-cwd-check-%d" % os.getpid()
os.makedirs(testdir, exist_ok=True)
atexit.register(shutil.rmtree, testdir, True)
pid, fd = pty.fork()
if pid == 0:
    # emulate VS Code's fresh pty: full cooked mode, then hand it to the
    # connector and let it fix the mode itself
    try:
        a = termios.tcgetattr(0)
        a[0] |= termios.ICRNL | termios.IXON
        a[1] |= termios.OPOST | termios.ONLCR
        a[3] |= termios.ECHO | termios.ECHOE | termios.ICANON | termios.ISIG | termios.IEXTEN
        termios.tcsetattr(0, termios.TCSAFLUSH, a)
    except termios.error:
        pass
    os.chdir(testdir)  # VS Code's "open folder"
    env = dict(os.environ); env["TERM"] = "xterm-256color"; env.pop("PS1", None)
    os.execvpe(sys.executable, [sys.executable, conn], env)
fcntl.ioctl(fd, termios.TIOCSWINSZ, struct.pack("HHHH", 30, 100, 0, 0))

def read(t):
    b = b""; e = time.time() + t
    while time.time() < e:
        r, _, _ = select.select([fd], [], [], 0.2)
        if r:
            try: c = os.read(fd, 65536)
            except OSError: break
            if not c: break
            b += c
    return b

# 1) the remote prompt must appear (session is alive)
data = b""; t0 = time.time()
while time.time() - t0 < 30:
    data += read(1.0)
    if len(data) > 200:
        break
if len(data) < 200:
    print("no prompt from the relayed shell: %r" % data[:200])
    os.kill(pid, 9)
    try: os.waitpid(pid, 0)
    except ChildProcessError: pass
    sys.exit(1)

# 2) the pty must now be a transparent pipe.
#    NOTE: CPython tcgetattr returns (iflag, oflag, CFLAG, LFLAG, ...) —
#    cflag is a[2], lflag is a[3]. Reading lflag as a[2] is the exact
#    indexing mistake that once made this check (and the fix) lie.
a = termios.tcgetattr(fd)
ifl, ofl, lfl = a[0], a[1], a[3]
if ifl & (termios.ICRNL | termios.IXON | termios.ICANON) or \
   ofl & termios.OPOST or lfl & (termios.ECHO | termios.ICANON | termios.ISIG):
    print("pty left cooked by the connector: iflag=%#o oflag=%#o lflag=%#o"
          % (ifl, ofl, lfl))
    os.kill(pid, 9)
    try: os.waitpid(pid, 0)
    except ChildProcessError: pass
    sys.exit(1)

# 3) behavioral arrow test: type 'abc', LEFT arrow, type 'X', Enter.
#    The executed command must be 'abXc' — impossible unless the pty passed
#    the ESC sequence through unmodified AND the driver didn't line-buffer
#    or re-echo it (a cooked pty runs 'abc^[DX' or echoes caret text).
os.write(fd, b"abc"); time.sleep(0.5); read(1.0)
os.write(fd, b"\x1b[D"); time.sleep(0.5); read(1.0)
os.write(fd, b"X");   time.sleep(0.5); read(1.0)
os.write(fd, b"\r"); out = read(3.0)
# The executed-command assertion must match the relay SHELL's error wording
# (zsh: "command not found: abXc"; bash: "abXc: command not found";
# fish: "Unknown command: abXc"). Unknown shells: any post-Enter mention of
# abXc (the typed echo was already consumed in the reads above).
shell = os.path.basename(SHELL)
needles = {
    "zsh":  [b"command not found: abXc"],
    "bash": [b"abXc: command not found"],
    "fish": [b"Unknown command: abXc"],
}.get(shell, [b"abXc"])
if not any(x in out for x in needles):
    print("arrow-key test failed (cooked pty?): shell=%s tail %r" % (shell, out[-300:]))
    os.kill(pid, 9)
    try: os.waitpid(pid, 0)
    except ChildProcessError: pass
    sys.exit(1)

# 3b) coalesced typing + resize frame: ONE pty write carrying typing and a
#     resize frame back-to-back. The socket does not preserve message
#     boundaries, so the daemon's single recv() sees both; the typing must
#     be delivered (in order) and only then the resize applied — dropping
#     it silently ate keystrokes typed just before a resize. The frame
#     carries the current size, so it is a no-op resize and the remaining
#     checks are undisturbed.
os.write(fd, b"echo COAL_OK" + b"\x00RZ" + struct.pack(">HH", 30, 100))
time.sleep(0.5); read(1.0)
os.write(fd, b"\r"); coal = read(3.0)
if b"COAL_OK" not in coal:
    print("coalesced-frame test failed (keystrokes dropped?): %r" % coal[-300:])
    os.kill(pid, 9)
    try: os.waitpid(pid, 0)
    except ChildProcessError: pass
    sys.exit(1)

# 4) no line-discipline echo litter anywhere in the session
if b"^[[" in data + out or b"^M" in data + out:
    print("line-discipline echo litter found in the stream")
    os.kill(pid, 9)
    try: os.waitpid(pid, 0)
    except ChildProcessError: pass
    sys.exit(1)

# 4b) cwd propagation: the host shell must start in the spawned cwd
#     (VS Code's open folder; splits inherit it the same way)
os.write(fd, b"echo $PWD\n"); time.sleep(0.5)
cwdout = read(2.5)
if testdir.encode() not in cwdout:
    print("cwd was not propagated to the host shell; %s not in %r"
          % (testdir, cwdout[-200:]))
    os.kill(pid, 9)
    try: os.waitpid(pid, 0)
    except ChildProcessError: pass
    sys.exit(1)

# 4c) shell integration: when the daemon has VS Code's scripts installed,
#     the relayed zsh must emit shell-integration sequences. VS Code's
#     script speaks OSC 633; with p10k in the picture p10k takes over and
#     speaks the legacy OSC 133 (FinalTerm) protocol instead — the renderer
#     parses both (same as in a normal VS Code terminal with p10k).
si_rc = os.path.join(RELAY_DIR, "shell-integration", "shellIntegration-rc.zsh")
si_stream = data + out + cwdout
if os.path.isfile(si_rc) \
        and b"\x1b]633;" not in si_stream and b"\x1b]133;" not in si_stream:
    print("no shell-integration sequences (OSC 633/133) in the stream")
    os.kill(pid, 9)
    try: os.waitpid(pid, 0)
    except ChildProcessError: pass
    sys.exit(1)

# 5) clean teardown
os.write(fd, b"exit\n"); t1 = time.time()
while time.time() - t1 < 15:
    try:
        p, _ = os.waitpid(pid, os.WNOHANG)
        if p: break
    except ChildProcessError: break
    time.sleep(0.2)
else:
    os.kill(pid, 9)
    try: os.waitpid(pid, 0)
    except ChildProcessError: pass
sys.exit(0)
EOF
  echo "connector check: OK (pty raw; arrows/backspace; cwd propagated; shell integration active)"
fi

if [ "$WANT_ZSH_BUNDLE" = 1 ]; then
echo "==> Verifying inside the sandbox"
out="$(flatpak run --command="$BUNDLE/bin/zsh" "$APP_ID" -l -i -c 'echo OK_$ZSH_VERSION' 2>&1)"
echo "$out" | head -5
grep -q "OK_$ZSH_VERSION" <<<"$out" || { echo "ERROR: zsh failed to start" >&2; exit 1; }
# Note: without a TTY, p10k's instant prompt (when XDG_CACHE_HOME holds its
# file) prints "gitstatus failed to initialize" — expected noise in this
# non-interactive context, harmless in real terminals (which have a TTY).

# terminfo regression checks: without a reachable terminfo DB, zle runs with
# no cursor sequences and backspace emits a lone space (appears broken).
# (No `strings | grep -q` pipeline: under pipefail, grep -q exiting early
# SIGPIPEs strings and the pipeline "fails" intermittently.)
tinfo_dump="$(strings "$BUNDLE/lib/libtinfow.so.$NCURSES_VERSION" 2>/dev/null || true)"
[[ "$tinfo_dump" == *"$BUNDLE/share/terminfo"* ]] \
  || { echo "ERROR: terminfo lib does not point into the bundle" >&2; exit 1; }
[ -f "$BUNDLE/share/terminfo/x/xterm-256color" ] \
  || { echo "ERROR: xterm-256color terminfo entry missing" >&2; exit 1; }

# live pty backspace check (needs python3 on the host).
# Behavioral assertion: type "ab", press backspace, press Enter. The line
# must then execute as "a" (exactly one char deleted, buffer not wiped).
# zsh 5.9.2 erases via a full-line redraw (cursor-left x2, "a ", cursor-left)
# — same bytes the host's own zsh emits — so we assert on the result, not on
# a specific escape sequence. (A missing terminfo DB is what the original bug
# looked like: the buffer was wiped and Enter executed an *empty* line.)
if command -v python3 >/dev/null; then
  python3 - "$BUNDLE" <<'EOF' || { echo "ERROR: backspace regression check failed" >&2; exit 1; }
import fcntl, os, pty, struct, termios, time, select, signal, sys
B = sys.argv[1]
env = dict(os.environ); env["TERM"] = "xterm-256color"; env.pop("PS1", None)
pid, fd = pty.fork()
if pid == 0:
    os.execvpe(B + "/bin/zsh", ["zsh", "-f", "-i"], env)
fcntl.ioctl(fd, termios.TIOCSWINSZ, struct.pack("HHHH", 30, 100, 0, 0))
def drain(t=1.0):
    b = b""; e = time.time() + t
    while time.time() < e:
        r, _, _ = select.select([fd], [], [], 0.2)
        if r:
            try: c = os.read(fd, 65536)
            except OSError: break
            if not c: break
            b += c
        elif b: break
    return b
time.sleep(3); drain(0.8)
os.write(fd, b"ab"); time.sleep(0.5); drain(1.0)
os.write(fd, b"\x7f"); time.sleep(0.5); drain(1.0)
os.write(fd, b"\r"); out = drain(2.0)
os.kill(pid, signal.SIGKILL)
try: os.waitpid(pid, 0)
except ChildProcessError: pass
sys.exit(0 if b"command not found: a" in out else 1)
EOF
  echo "backspace check: OK"
else
  echo "note: python3 not found — skipped the live backspace check"
fi
fi   # end WANT_ZSH_BUNDLE: verification section

echo
echo "Done. Open a NEW integrated terminal in VS Code:"
echo "  * default profile 'Host (native terminal)' -> your real host shell" \
      "($RELAY_SHELL with the host's full toolchain and /usr)"
if [ "$WANT_ZSH_BUNDLE" = 1 ]; then
  echo "  * profile 'zsh' -> self-contained bundle zsh (fallback, no daemon needed)"
fi
echo "If VS Code is already open: Ctrl+Shift+P -> 'Developer: Reload Window'."
echo "Re-run this script any time to rebuild (e.g. ZSH_VERSION=x.y.z ./setup.sh)."
