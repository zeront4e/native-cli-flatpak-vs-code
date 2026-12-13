# Flatpak VS Code: a terminal that behaves like the host system

**Problem:** VS Code is installed via Flatpak. Its integrated terminal runs
inside a sandbox that cannot see the host `/usr` — so there is no host
`zsh`, no `docker`, no package manager, no host dev tools, and any shell you
force in there is missing the host's full toolchain:

```
❯ docker compose up
docker: command not found         # but the daemon is right there on the host!
```

**The solution, in two layers:**

1. **Native terminal relay (primary, default profile).** A tiny daemon that
   runs *outside* the sandbox (a systemd user service) hands every connection
   a **real host pty** — your own shell (interactive, non-login by default —
   the same shell mode a regular VS Code terminal uses) with your rc files,
   your host toolchain, the real `/usr`, everything. The VS Code terminal profile is a
   small Python bridge that pipes VS Code's pty to the daemon over a unix
   socket on the loopback. The terminal you type in is a literal native
   terminal; only VS Code itself stays confined.
2. **Host-shell bundle (fallback profile).** A self-contained `zsh` +
   `ncurses` + `terminfo` built from source into
   `~/.local/share/flatpak-host-zsh/`, exposed to the sandbox via user-level
   `flatpak override`. No daemon needed; slightly less native (sandbox's
   `/usr`, host `$HOME`).

`./setup.sh` builds/installs both idempotently. No root required anywhere.

**Provided as-is, with no warranty of any kind** — including the deliberate
sandbox break described below. Read [Security considerations](#security-considerations)
and [No warranty](#no-warranty) before you run this on a machine you care
about.

---

## Portability: what's portable, what you adapt

Everything here works on **any Linux distribution** that has Flatpak and a
systemd user session (Arch, Debian, Fedora, …). Nothing depends on distro
packages: the relay is pure Python 3 stdlib, the bundle is built from source
(`zsh.org`, `ftp.gnu.org`), and the shell-integration scripts come from your
own VS Code install. The only inputs that touch *your* host are:

| Override (env var to `setup.sh`) | Default | What it is |
|---|---|---|
| `RELAY_SHELL` | `/usr/bin/zsh` | The host shell the relay spawns. Any interactive shell works; the zsh-specific extras (shell integration, the fallback bundle) only activate when it is `zsh`. |
| `ZSH_VERSION` | `5.9.2` | Version of zsh to build for the fallback bundle (pick what you run on the host). |
| `NCURSES_VERSION` | `6.6` | Version of ncurses to build into the bundle. |
| `FONT_FAMILY` | auto-detected | The terminal font family. Matters only if your prompt uses Nerd Font / powerline glyphs — e.g. `FONT_FAMILY="JetBrainsMono Nerd Font"`. Empty → detected from the sandbox's font list; if nothing is found the font setting is left alone. |
| `STUB_TOOLS` | empty | Space-separated host-only tools your shell rc files call, e.g. `STUB_TOOLS="go"`. A silent stub is placed in the bundle's `bin/` so the prompt doesn't shout "command not found" in the fallback terminal. |
| `HOST_TERMINFO_DIR` | auto-detected | Where the host keeps its terminfo DB (`/usr/share/terminfo`, `/usr/lib/terminfo`, …). Only used to seed the fallback bundle. |
| `APP_ID` | `com.visualstudio.code` | The Flatpak app ID (use this for forks). |
| `RELAY_LOGIN` | `0` | `0` = no `-l` (default) — exactly what a *regular* VS Code terminal does: interactive but non-login. `1` = spawn with `-l` (login shell, like a TTY login — where most host PATH/toolchain setup lives; opt in if your toolchain paths come from login-only files such as `.zprofile`). |
| `ZSH_SHA256` | empty | sha256 pin for the zsh tarball downloaded for the bundle build (what `sha256sum` prints). Empty = no verification (HTTPS trust only). **Recommended: pin.** |
| `NCURSES_SHA256` | empty | sha256 pin for the ncurses tarball. Empty = no verification. **Recommended: pin.** |

Example for a machine whose login shell is `fish` and whose rc calls
host-only tools:

```bash
RELAY_SHELL=/usr/bin/fish STUB_TOOLS="go terraform" ./setup.sh
```

The relay layer (the one you actually live in) needs none of these adapted —
`RELAY_SHELL` is the only thing that ever realistically differs from default.

---

## The sandbox wall (why this is not a one-liner)

The usual advice for "Flatpak app can't find my host shell" is:

```bash
flatpak override --user --filesystem=host com.visualstudio.code
```

**That does not work for this app, for three verified reasons:**

1. The VS Code runtime (`org.freedesktop.Sdk`) mounts its own `/usr`, which
   **shadows** the host `/usr` completely. Even with `--filesystem=host` the
   sandbox still sees only the runtime's `/usr/bin` — the host's binaries
   (your shell, your toolchain) stay invisible.
2. Flatpak **refuses** to bind-mount anything under the reserved path `/usr`
   (`Not sharing "/usr/bin/zsh" with sandbox: Path "/usr" is reserved by
   Flatpak`), so you can't single-mount the host binary either.
3. Even if a binary were visible, it needs its libraries/modules under
   reserved `/usr` paths (shell modules, terminfo, …).

The wall is the sandbox's whole reason for existing — no process *inside* it
can read the host `/usr`. The only ways around it: (a) ship your own copies
of the tools into a shared `$HOME` path (the bundle, layer 2), or (b) run the
workload outside the sandbox and relay it in (the relay, layer 1).

(An obvious (b) is `ssh localhost` as the terminal profile. On managed
hosts — customized sshd/PAM configurations, custom
`AuthorizedKeysCommand` setups — local publickey auth often fails silently.
The hand-rolled pty relay below avoids sshd/PAM entirely, so it works either
way.)

---

## Layer 1: the native terminal relay

```
┌──────────────────────────── Flatpak sandbox ────────────────────────────┐
│  VS Code pty host  <──>  connect.py (terminal profile)                  │
└──────────────────────────────────────┬──────────────────────────────────┘
                                unix socket (loopback)
                        ~/.local/share/vscode-relay/relay.sock
┌──────────────────────────────────────┴──────────────────────────────────┐
│  host (no sandbox)                                                      │
│  vscode_native_relay.py (systemd user service)                          │
│  └── per connection: pty.fork() → your shell, interactive, real host pty │
└─────────────────────────────────────────────────────────────────────────┘
```

**Components** (all under `~/.local/share/vscode-relay/`, sources in `relay/`):

| File | Role |
|---|---|
| `vscode_native_relay.py` | Host daemon: accepts unix-socket connections, spawns your shell (`RELAY_SHELL`, default `/usr/bin/zsh`) on a fresh kernel pty per terminal — interactive and **non-login by default** (exactly a regular VS Code terminal; `RELAY_LOGIN=1` switches to a login shell) — pumps bytes both ways, forwards resizes, filters the handshake env to a fixed allowlist (see Security considerations), reaps the shell when the terminal closes (SIGHUP → 2 s → SIGKILL). |
| `connect.py` | Sandbox-side client, **the terminal profile**. VS Code spawns it with a pty; it puts that pty in raw mode, forwards stdin↔socket, relays `SIGWINCH` as a resize frame, exits when either end closes. If the daemon is down it prints a hint and exits. |
| `relay.sock` | The socket (0600, owned by you). The daemon unlinks/recreates it on start (stale-socket safe). |

**Systemd user unit** (`~/.config/systemd/user/vscode-native-relay.service`):

```bash
systemctl --user status  vscode-native-relay   # is it alive?
systemctl --user restart vscode-native-relay   # bounce it
systemctl --user disable --now vscode-native-relay   # (disable the layer)
journalctl --user -u vscode-native-relay -f        # per-session log
```

It is enabled in `default.target`, so it starts with your user session
(which is exactly when VS Code is reachable). Each terminal = one daemon
thread + one host shell; closing the terminal kills that shell (SIGHUP → 2 s
→ SIGKILL), so nothing leaks.

**Protocol** (documented in the source): handshake `\x00V1` + size + a JSON
env blob (the connector's terminal *context*: `TERM`, `CWD` — the folder VS
Code has open, `TERM_PROGRAM*`, locale `LANG`/`LC_*`), then raw bytes both
ways; resizes are `\x00RZ` frames. The daemon accepts only the env keys on
its fixed allowlist — the rest of the blob is dropped (see Security
considerations). A `\x00RZ` frame is consumed only when all 7 bytes are
present (a frame split across reads is buffered, not typed); typing that
arrived in the *same* chunk before a complete frame is delivered first, in
order, and only then is the resize applied (dropping it would silently eat
keystrokes typed just before a resize — the socket does not preserve
message boundaries, so typing and a resize do coalesce). A *lone* `\x00` —
e.g. Ctrl-@ — is plain input, so the only way typing can be
consumed as a frame is the exact 7-byte sequence, which is an accepted
protocol ambiguity; a dropped frame is re-sent on the next `SIGWINCH`.

**VS Code settings** (the Flatpak one — see gotcha below; substitute your
`$HOME`):

```jsonc
"terminal.integrated.profiles.linux": {
    "Host (native terminal)": {
        "path": "$HOME/.local/share/vscode-relay/connect.py"
    },
    "zsh": { "path": "$HOME/.local/share/flatpak-host-zsh/bin/zsh" }
},
"terminal.integrated.defaultProfile.linux": "Host (native terminal)",
"terminal.external.linuxExec": "$HOME/.local/share/vscode-relay/connect.py"
```

The profile path is a plain executable script (shebang `python3`), so VS
Code treats it as a custom shell and spawns it directly with a pty.

**Verified end-to-end from inside the sandbox** (`flatpak run` of the
connector under a pty):

- your prompt framework renders (your real rc files — p10k, starship,
  plain `PS1`, whatever)
- host tools work (`docker version` prints the host daemon's version — the
  class of problem this whole project exists to fix)
- backspace deletes correctly — byte-identical to the host's own shell
- resize propagates (remote `$COLUMNS` updates via `SIGWINCH`)
- `exit` in the terminal cleanly tears the whole chain down (rc=0)

**Trade-offs to be aware of**

- The daemon must be running. If it dies, new terminals print a one-line
  hint and exit; `systemctl --user start vscode-native-relay` (or re-login)
  fixes it. Existing terminals die with their socket.
- Latency: one extra unix-socket hop on the loopback per byte — imperceptible.

### Context awareness (workspace cwd + VS Code shell integration)

VS Code "knows" things about its terminals that a plain pty relay would not
forward: *where* the terminal starts and the *shell-integration protocol*
(what powers prompt markers, command-output decorations, "run last command",
exit-code colors, terminal cwd tracking). Both are replicated here:

**Working directory.** The pty host spawns the profile in the workspace
folder (a split terminal gets its parent's cwd, "new terminal in directory"
gets the clicked folder) — `connect.py` simply reports `os.getcwd()` in the
handshake and the daemon `chdir`s the host shell there. No protocol magic:
whatever cwd VS Code would have given a normal terminal, the host shell gets.
(If the path is somehow not visible on the host, the shell falls back to
`$HOME`. `TERM_PROGRAM=vscode` + version, and the locale — `LANG`, `LC_*` —
are forwarded the same way, so the relayed shell sees the same locale VS
Code would give a normal terminal.)

**Shell integration** (zsh only). VS Code cannot inject its zsh integration
script into a custom shell (it only knows how to set up `bash`/`zsh`/`fish`/
`pwsh` directly — for anything else it bails with `unsupportedShell`). But it
does two things separately, and we exploit the second:

1. *Injection* (gated on shell type): VS Code creates a temporary `ZDOTDIR`
   whose `.zshenv/.zprofile/.zshrc/.zlogin` are its four
   `shellIntegration-*.zsh` scripts; they source the user's **real** dotfiles
   (via `$USER_ZDOTDIR`) and then register `precmd`/`preexec` hooks that emit
   `OSC 633` sequences (prompt start, command start, executed command, exit
   code, cwd, prompt type).
2. *Parsing* (not gated): the renderer loads a `shellIntegrationAddon` into
   **every** terminal widget that registers `OSC 633/133/7/9` handlers on the
   byte stream — whoever emits the sequences.

So the daemon, per session, reads the four scripts directly out of your
Flatpak VS Code install (the root-owned app deployment, which is **not**
mounted into the sandbox — see Security considerations) and recreates VS
Code's exact injection: a fresh wrapper `ZDOTDIR` (under
`/run/user/<uid>/vscode-relay/`, removed on exit — also outside the
sandbox's view) + `ZDOTDIR`/`USER_ZDOTDIR`/`VSCODE_INJECTION` env in the
shell's environment. `setup.sh` keeps a copy under
`~/.local/share/vscode-relay/shell-integration/` as a verification
sentinel only. The relayed zsh is byte-for-byte the user's zsh (same dotfiles,
same prompt framework — the wrapper sources them, it doesn't replace them)
and now speaks the integration protocol across the socket.

Result: the native terminal gets the same VS Code chrome as a normal one —
the prompt activity marker, per-command output decorations and exit-code
coloring, the "run last command" / copy-command bellows items, and terminal
cwd tracking.

If your prompt is **powerlevel10k**, one subtlety worth knowing: p10k
*takes over* the protocol. When it sees `VSCODE_SHELL_INTEGRATION` set (i.e.
our wrapper is active), p10k forces its own terminal integration on and
unsets the variable — which makes VS Code's rc-script yield, by design — and
then speaks the legacy **OSC 133 (FinalTerm)** protocol itself: `133;A`/
`133;B` embedded in the prompt, `133;C`/`133;D` around commands. The
renderer parses 133 exactly like 633, which is why a p10k terminal in *any*
VS Code window gets the same chrome. The relay terminal emits byte-for-byte
the same sequences a normal VS Code terminal with p10k would.

- **Disable the integration** (e.g. for debugging): add
  `Environment=RELAY_SHELL_INTEGRATION=0` to the systemd unit and restart.
- **VS Code update:** the daemon reads the scripts live from the active
  install, so an updated VS Code picks them up on the next terminal;
  re-running `./setup.sh` only refreshes the verification copy.

### Pitfall we hit: the pty was left in cooked mode (broken keyboard)

Early on, the relay terminal had broken arrows ("jumped multiple steps") and
backspace, and pressing an arrow printed its raw sequence in the prompt:

```
❯ d^[[C^[[C^[[C
```

The remote shell was never at fault. The problem was the *local* pty: VS
Code (node-pty) spawns the terminal profile on a pty in the kernel's default
**cooked** mode, and a dumb-pipe connector leaves it that way. A cooked pty
runs the kernel's line discipline — a second, invisible terminal emulator —
over the byte stream:

- `ECHO`: the driver re-echoed every key. Arrow bytes (ESC `[` `C`) are
  echoed in caret notation → the literal `^[[C` in the prompt, one per
  keypress.
- `ICANON`: input was line-buffered — the remote shell only saw the line
  when Enter came, while the local driver was already "editing" it.
- `ICRNL`/`ONLCR`: every `\r` became `\n` and every `\n` became `\r\n`
  *again*, on top of the host pty's own translation — newlines arrived as
  `\r\r\n`, the remote zle's cursor model drifted from the screen, and every
  subsequent cursor move landed in the wrong place.

The fix is `make_raw()` in `connect.py`, run before the first byte flows:
put the pty into raw mode so it is a byte-transparent pipe in both
directions — exactly what a real terminal emulator does. Two traps cost real
debugging time:

- `termios.cfmakeraw` does not exist in Python's `termios` module (it's a C
  function; `tty.cfmakeraw` is the wrapper) — so the flags are cleared
  explicitly, which also documents each one.
- CPython's `termios.tcgetattr` returns `(iflag, oflag, cflag, lflag, …)` —
  **`cflag` comes before `lflag`**. Unpacking them swapped makes the
  raw-mode surgery silently operate on the wrong words: no error, and the
  pty stays cooked with the bug intact.

After the fix the terminal stream is **byte-identical to the host's own
terminal** (verified by replaying the same keystrokes — type, arrow,
backspace — against a direct host pty and comparing). `setup.sh` fails
loudly on a regression: the pty must be transparent after the connector
starts, an arrow-keyed line edit must execute as `abXc`, and no caret-echo
litter may appear.

---

## Layer 2: the host-shell bundle (fallback)

```
~/.local/share/flatpak-host-zsh/
├── bin/
│   ├── zsh, zsh-$ZSH_VERSION  # built FROM SOURCE with --prefix=$BUNDLE →
│   │                          # all its internal paths point into the
│   │                          # bundle, not reserved /usr
│   └── <STUB_TOOLS> …         # optional silent stubs for host-only tools
│                              # your rc files call (see Portability)
├── lib/
│   ├── zsh/<ver>/zsh/*.so     # all loadable modules (zle, parameter, …)
│   ├── libncursesw.so.*       # ncurses built for the Flatpak runtime ABI
│   ├── libtinfow.so.*         # → the terminfo lib looks in
│   └── terminfo → …           #   $BUNDLE/share/terminfo
├── include/                   # ncurses headers (build input only)
└── share/
    ├── zsh/<ver>/             # functions, completions (compinit, …)
    └── terminfo/{d,e,l,s,t,v,x}  # terminfo DB seeded from your host
                                  # (xterm*, tmux*, linux, vt100*, …)
```

Key insight: **compile zsh with its prefix inside `$HOME`** (the one path
Flatpak happily shares). The binary's compiled-in module/function search
paths then land inside the bundle, so nothing has to be mounted at reserved
`/usr` locations. The bundled ncurses is built against the runtime's ABI
(unversioned symbols, like Ubuntu's) so the dynamic loader stays quiet.

Persistent plumbing (all user-level, no root needed; `setup.sh` applies
these):

```bash
flatpak override --user --filesystem=~/.local/share/flatpak-host-zsh com.visualstudio.code
flatpak override --user --env=SHELL=$HOME/.local/share/flatpak-host-zsh/bin/zsh com.visualstudio.code
flatpak override --user --env=PATH=$HOME/.local/share/flatpak-host-zsh/bin:/app/bin:/usr/bin com.visualstudio.code
```

- `SHELL` → any sandboxed process that spawns `$SHELL` gets your host zsh.
- `PATH` → a superset of the app's original `PATH` (`/app/bin:/usr/bin` —
  the SDK runtime's dirs), so VS Code itself is unaffected and `zsh`
  resolves.
- `filesystem` → belt-and-braces (the bundle is under `$HOME`, which the app
  already sees).

### Pitfall we hit: missing prompt icons (Nerd Font / powerlevel10k)

If your prompt uses Nerd Font / powerline glyphs (powerlevel10k's
`nerdfont` modes, starship icons, …), the icons render as blanks in the
Flatpak terminal until you tell VS Code which font to use. The font family
itself is **not** a problem: user-installed fonts live in
`~/.local/share/fonts/` and Flatpak shares them with the sandbox at
`/run/host/user-fonts` — fontconfig inside VS Code already sees them. What
was missing was simply pointing `terminal.integrated.fontFamily` at the
family (without it the terminal falls back to the runtime's monospace, which
has no such glyphs). Verify any family resolves inside the sandbox with:

```bash
flatpak run --command=fc-match com.visualstudio.code "YourNerdFont Family"
# → /path/…ttf: "YourNerdFont Family" "Regular"
```

(`setup.sh` auto-detects a "Nerd Font" family if you don't set
`FONT_FAMILY`.) If VS Code is already open, reload the window after changing
the font: `Ctrl+Shift+P` → "Developer: Reload Window".

### Pitfall we hit: backspace not deleting (terminfo)

Pressing backspace in the bundled terminal did nothing. Symptom chain:

- `bindkey` showed `^?` correctly bound to `backward-delete-char` — the
  keymap was fine.
- A pty replay showed zle emitting a **lone space** on backspace instead of
  the normal `cursor-left, space, cursor-left` — and the line buffer was
  wiped. Classic "zle has no terminal description" behavior.
- Cause: zsh's zle gets its cursor sequences via `tgetent()` (ncurses
  termcap-on-terminfo). The bundled ncurses's compiled-in terminfo database
  path must point at a database that actually exists — otherwise terminfo
  lookup fails silently and zle runs in dumb-terminal mode.
- Fix: ncurses is built with `--prefix=$BUNDLE`, so the terminfo lib looks
  in `$BUNDLE/share/terminfo`, which `setup.sh` seeds from your host's
  terminfo DB (`HOST_TERMINFO_DIR`, auto-detected).
- `setup.sh` fails loudly on a terminfo regression (checks the compiled
  path + a live pty backspace test).

(With the relay as the default profile this only matters for the fallback
`zsh` profile — the native terminal's terminfo is the host's, full stop.)

---

## What works now

**Default profile (`Host (native terminal)`):**

- Your exact host shell at a real host pty — the same interactive,
  **non-login** shell mode a regular VS Code terminal uses: rc files,
  prompt framework, history, completions all behave exactly as on the
  host (`RELAY_LOGIN=1` if your PATH setup lives in login files)
- The entire host toolchain: `docker` (+ the daemon), your package manager,
  language runtimes, whatever you have installed
- Your real filesystem everywhere (no sandbox view)
- Resizes, mouse, paste, arrows, backspace — all behave natively
- Context-aware like a normal VS Code terminal: starts in the open
  workspace folder (splits inherit the parent's cwd) and has full VS Code
  shell integration (prompt markers, command decorations, "run last
  command", terminal cwd tracking)

**Fallback profile (`zsh`):**

- Your exact zsh (`$ZSH_VERSION`), interactive, **zero startup
  errors**
- Your rc files fully honored
- Runtime dev tools available out of the box: `git`, `python3`, `coreutils`
- Anything you keep in `$HOME` (version managers, cargo, sdkman, …) works
  as before
- No daemon dependency — still works if you disable the relay

## Security considerations

Read this before using it. The relay's *purpose* is to break the Flatpak
sandbox for the integrated terminal; everything below is either a
consequence of that or a boundary built around it.

**The terminal is a host terminal, by design.**
The `Host (native terminal)` profile gives VS Code a real pty on the host,
running *your* shell with your full user privileges: the host `/usr`,
the host toolchain (so `docker` talks to the *real* daemon), your whole
file system, `~/.ssh`, credentials, `sudo`. Anything that runs in that
terminal — including things you did not type yourself (git hooks of a repo
you open, a `curl | sh` paste, a build that invokes tools) — is as
unconfined as anything you would run in your normal terminal. If you would
not run it in a host terminal, do not run it in the VS Code terminal.

**Who can reach the relay, and what they can and cannot do.**
The daemon listens on a unix socket (`~/.local/share/vscode-relay/relay.sock`,
mode 0600). There is no authentication beyond the file mode: every process
running as you can connect — **including everything inside the VS Code
Flatpak itself** (the extension host, every extension, language servers,
file watchers). Consequences, in increasing order of malice:

- any in-sandbox process can open a host pty and type into it (it gets the
  same terminal you do). A malicious or compromised extension is therefore
  a host code-execution risk in the same sense as any code you choose to
  run;
- `connect.py` is loaded by VS Code from the sandbox-writable relay dir. A
  tampered copy only ever runs *inside* the sandbox, so this is not an
  escape — but don't trust that file blindly;
- the *installed daemon script* lives in that same sandbox-writable dir.
  A sandbox process can replace `vscode_native_relay.py`, and the tampered
  copy executes at the **next daemon restart** (a crash even auto-restarts
  it via `Restart=on-failure`). This adds **no new capability** for the
  attacker — any same-user process can already open fresh host ptys
  straight through the socket, no restart required — but if you suspect
  tampering, re-run `./setup.sh` (it re-installs both scripts from the
  repo) before letting the daemon start again. Mounting the relay dir
  `:ro` in the sandbox is *not* a fix: the kernel requires write
  permission on the socket file itself for `connect(2)` (a 0400 socket is
  refused even by its owner), so a read-only mount would break every
  terminal;
- the daemon does **not** trust the rest of the handshake. The env blob is
  filtered to a fixed allowlist (`TERM`, `TERM_PROGRAM*`, locale
  variables), and `CWD` is used only for a `chdir` that fails safe.
  `LD_PRELOAD`, `PATH`, `BASH_ENV`, `ZDOTDIR`, `SSH_AUTH_SOCK` and the
  like are *dropped*. Without that filter, a malicious extension could
  connect, inject `LD_PRELOAD=$HOME/evil.so` (a file it wrote into the
  already-shared `$HOME`), and own the host's relayed shell. (An env blob
  longer than 4096 bytes is read truncated; if the truncated prefix
  happens to be valid JSON, the rest of the blob is left on the socket and
  typed into the fresh shell as raw input — the connector never sends one
  that large, and any same-user process can already type into its own pty,
  so this is protocol hygiene, not a vulnerability.)
- the VS Code shell-integration scripts are read, per session, from the
  VS Code **Flatpak install** (`/var/lib/flatpak/app/…`, root-owned and not
  mounted into the sandbox) — never from the sandbox-writable relay dir.
  Otherwise a one-time tamper with `shellIntegration-*.zsh` would persist
  as host-side code execution for every later terminal;
- the per-session wrapper `ZDOTDIR` (VS Code's injection scheme, see
  above) is created under `/run/user/<uid>/vscode-relay` (mode 0700, not
  mounted into the sandbox). The one residual race: a sandbox process that
  notices the new dir and rewrites a wrapper file *while* the host shell
  is starting (a window of a few milliseconds, requires an inotify-style
  watch). When `/run/user/<uid>` is missing (e.g. linger-only sessions)
  the daemon falls back to `~/.vscode-relay`, which the sandbox *can*
  reach via `/run/host/home`, and logs a warning;
- the socket is created with `umask 0077` **before** `bind()`, so there is
  no window in which it is world-accessible (the classic bind→chmod race
  that would let another *local user* grab a pty as you);
- thread per connection: a malicious same-user process can spawn shells
  until you run out of file descriptors (self-DoS). There is no rate
  limiting; that is considered acceptable for a same-user-only interface.

**Daemon robustness.** The handshake is parsed so that *any* malformed
input simply drops the connection — on older CPython a deeply nested blob
(e.g. 4 KiB of `[`) raises `RecursionError` (a `RuntimeError`, **not** a
`ValueError`) from `json.loads`, and the parse path is coded not to let
any exception escape into the worker thread. Per-session wrapper ZDOTDIRs
are throwaway: at startup the daemon removes any `zdotdir-*` directories
left behind by a hard stop (`SIGTERM`, crash, reboot), so they cannot
accumulate.

**Forwarded `TERM` and the user-writable terminfo DB.** The forwarded
`TERM` feeds the host shell's terminfo lookup. A malicious same-user
process could plant a hostile entry in `~/.terminfo` (the sandbox can
write `$HOME`) and forward that `TERM` — but the blast radius is the byte
stream of the one terminal it already fully controls (screen-level
tampering, not code execution, no cross-process effect).

**Network exposure: none.** The relay never listens on TCP or any network
interface — only the unix socket. Nothing in this project opens an inbound
network path.

**The daemon's environment.** The relayed shell inherits the environment of
the systemd *user* service, not VS Code's process environment. Locale
variables are forwarded by the connector (see Working directory above);
VS Code-internal variables (`VSCODE_*`) are not present in the relayed
shell. If you need specific variables, add `Environment=` lines to the
unit file and restart the service. The journal also logs one line per
session (pid, shell, size, cwd) — note that if you open sensitive folders.

**Login shell vs. a regular VS Code terminal.** By default the relay
spawns `RELAY_SHELL` **without** `-l` — interactive, non-login — which is
exactly what a *regular* VS Code terminal does, so the relayed terminal
matches a non-Flatpak VS Code terminal on the host in shell mode. Set
`RELAY_LOGIN=1` (see Portability) for the TTY-login variant instead:
`.profile`/`.zprofile`/`.zlogin` are then sourced, which is where most
host PATH setup lives (nvm, sdkman, `~/.local/bin`, …) and what makes
tools whose PATH entry lives only in login files "just work". The cost of
the default is the same constraint a regular VS Code terminal has: such
login-only paths are absent unless you export them from your rc files.

**Other divergences from a regular VS Code terminal.** Everything that
matters for daily use is replicated (workspace cwd, raw-pty transparency,
arrows/backspace, resizes, paste, shell integration). A few details still
differ from a non-Flatpak VS Code terminal:

- **shell exit code**: the relayed terminal always reports exit `0` to VS
  Code. The daemon reaps the host shell and knows its status, but the
  status never crosses the socket, so VS Code's "exited with code N"
  indicator is never shown;
- **environment**: the relayed shell gets the systemd *user service's*
  environment plus the forwarded variables, not VS Code's process
  environment. `VSCODE_*` internals are absent by design. Display/session
  variables (`DISPLAY`, `WAYLAND_DISPLAY`, `DBUS_SESSION_BUS_ADDRESS`,
  `XAUTHORITY`, …) are present only if your desktop session exposes them
  to the user manager — check `systemctl --user show-environment` if GUI
  or clipboard tools misbehave in the relayed terminal;
- **`$SHELL`**: the variable keeps the service environment's value (your
  login shell, e.g. `bash`), while the terminal runs `RELAY_SHELL`
  (e.g. `zsh`) — tools that consult `$SHELL` see the login shell, not the
  shell you are typing in;
- **umask**: the daemon itself runs with `umask 0077` (socket hygiene);
  the relayed child resets it to `0022` before `exec`, so files come out
  `0644`/`0755` like in a normal terminal.

**Building the fallback bundle = building a shell from the internet.**
`setup.sh` downloads the zsh and ncurses source tarballs from
`zsh.org` / `ftp.gnu.org` (HTTPS) and compiles your fallback shell from
that code. There is no checksum by default; pin them with
`ZSH_SHA256=…` / `NCURSES_SHA256=…` (the values `sha256sum` prints for the
tarballs) and re-run. Treat an unpinned build like any other
`curl | bash`.

**Rollback / removal.** `systemctl --user disable --now
vscode-native-relay` stops the daemon; the rollback block below removes
everything. After that the sandbox wall is back up (except for whatever
else you have overridden for the app).

## No warranty

This project is provided **as is, with no warranty of any kind**, whether
expressed, implied, statutory or otherwise — including, but not limited to,
the warranties of merchantability, fitness for a particular purpose, and
non-infringement. It is licensed under the Apache License 2.0
(`LICENSE.txt`), §12 of which states: the software is provided "AS IS",
without warranty of any kind, and in no event shall the copyright holders
or any other contributor be liable for any claim, damages, or other
liability.

That is not a formality. This software installs a daemon that runs
*outside* the sandbox and hands it your shell, rewrites your VS Code
settings, builds a shell from downloaded source, and **deliberately
defeats the Flatpak sandbox** for the integrated terminal. Use it at your
own risk; you are solely responsible for what you run inside the terminal
it provides and for any damage that results.

## Maintenance

- **Rebuild everything (idempotent):** `./setup.sh` — reinstalls the relay
  (scripts + unit + overrides + profile) and rebuilds the bundle from
  source. Add the Portability overrides if they differ on your machine.
- **Relay daemon health:** `systemctl --user status vscode-native-relay`;
  per-session activity in `journalctl --user -u vscode-native-relay`.
  To start it on boot even without a login session:
  `loginctl enable-linger $USER`.
- **The bundle is a build artifact**, not a symlink farm — host
  package-manager upgrades of `zsh`/`ncurses` neither break nor update it.
- **Rollback:**
  ```bash
  systemctl --user disable --now vscode-native-relay
  rm -f ~/.config/systemd/user/vscode-native-relay.service
  flatpak override --user --reset com.visualstudio.code
  rm -rf ~/.local/share/flatpak-host-zsh ~/.local/share/vscode-relay
  # restore the Flatpak settings from the .bak copy, and drop the
  # "Host (native terminal)" + "zsh" profile entries (or restore the .bak)
  # from ~/.config/Code/User/settings.json if you use a non-Flatpak VS Code
  ```

## The settings.json gotcha

Flatpak remaps `XDG_CONFIG_HOME`, so VS Code **Flatpak** does NOT read
`~/.config/Code/User/settings.json`. Its real user settings live at:

```
~/.var/app/com.visualstudio.code/config/Code/User/settings.json
```

(`flatpak run --command=printenv com.visualstudio.code XDG_CONFIG_HOME`
shows the remapped dir.) Edits to `~/.config/Code/...` only matter if you
ever run a non-Flatpak VS Code — `setup.sh` keeps that file in sync as a
mirror (only if it exists; each file gets a `.bak` before the first merge).

## Verification (all run by `setup.sh`, all green)

```bash
# relay daemon alive
systemctl --user is-active vscode-native-relay
# → active

# relay answers with a real host shell
flatpak run --command=python3 com.visualstudio.code \
    ~/.local/share/vscode-relay/connect.py
# → your prompt; host tools work; backspace erases; `exit` closes

# bundle zsh inside the sandbox
flatpak run --command=$HOME/.local/share/flatpak-host-zsh/bin/zsh \
    com.visualstudio.code -l -i -c 'echo FINAL_OK_$ZSH_VERSION'
# → FINAL_OK_<version>
```

`setup.sh` also runs live behavioral pty tests: raw-pty transparency,
arrow-key line editing, typing coalesced with a resize frame (keystrokes
must not be dropped), cwd propagation, shell-integration sequences, and a
backspace regression check — so a re-run after any VS Code / zsh / font
change double as a health check.

Note on the last probe above: you may also see prompt-framework noise in its
output (e.g. `gitstatus failed to initialize` from p10k's instant prompt).
That's the prompt machinery trying to start in a **TTY-less** context —
expected for non-interactive probes like this one. Real terminals have a
TTY, where it works fine.
