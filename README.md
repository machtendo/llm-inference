# Headless Mac Studio Inference Server

A hardened, headless Mac Studio running [oMLX](https://omlx.ai) behind [herdr](https://herdr.dev), serving LLM inference to your LAN — and nothing else.

```
┌─────────────┐   SSH (key-only)    ┌──────────────────────────────────┐
│ Desktop Mac │ ──────────────────▶ │ Mac Studio (headless appliance)   │
│             │                     │                                   │
│  ssh studio │   SSH tunnel 8383   │  sshd ← the ONLY listening service │
│  browser ───┼──────────────────▶  │   ├─ llm user (standard, no admin) │
│  (admin UI) │                     │   │    └─ herdr server             │
└─────────────┘                     │   │         └─ oMLX pane (127.0.0.1) │
                                    │   └─ admin user (console-only)     │
                                    │  pf: default-deny inbound          │
                                    └──────────────────────────────────┘
```

## Design principles

| Principle | Implementation |
|---|---|
| **Least privilege** | All services run as the `llm` standard user — no sudo rights, home-confined workload. Only two tiny root LaunchDaemons exist (pf enable, optional wired-limit). |
| **Loopback-only services** | oMLX binds 127.0.0.1 only. Remote access is exclusively via SSH tunnel — the same tunnel that carries authentication. |
| **Single door** | sshd is the only listening service. Keys only, no passwords, no root, and optionally `AllowUsers llm` so even the admin account can't SSH (console only). |
| **Default-deny perimeter** | pf blocks all inbound; SSH/ping admitted only from an explicit admin-IP table. |
| **Human at the privilege boundary** | The admin password is only ever typed by a person at a sudo prompt. Nothing automated escalates. |
| **Fail loud** | Every gate either validates before acting (sshd -t, pfctl -nf) or fails with the exact command that failed. |

## Components

| Component | Role | Runs as |
|---|---|---|
| `llm` user | Unprivileged service account; owns everything user-space | — |
| sshd | Single network door; key-only auth | root |
| herdr 0.9.5 | Terminal multiplexer; owns the PTY that keeps `omlx serve` alive (the launchd/PTY workaround for [oMLX issue #1814](https://github.com/jundot/omlx/issues/1814)) | `llm` |
| oMLX | MLX-based inference server; binds 127.0.0.1:8383 | `llm` |
| `~/bin/infermgr` | Inference Manager: `up` / `down` / `restart` / `status` / `update` | `llm` |
| `local.pf` LaunchDaemon | Re-enables pf at boot | root |
| `local.wiredlimit` LaunchDaemon (optional) | Raises GPU wired-memory ceiling at boot | root |

## Daily operations (from the desktop)

```bash
# Everything in one alias-friendly config block (~/.ssh/config):
Host studio
  HostName <studio-ip>
  User llm
  IdentityFile ~/.ssh/<your-private-key-file>
  IdentitiesOnly yes
  LocalForward 8383 127.0.0.1:8383

ssh studio                             # shell on the box (port forward rides along)
ssh studio '~/bin/infermgr up'        # bring the stack up after a reboot
ssh studio '~/bin/infermgr status'     # stack state + served models at a glance
open http://127.0.0.1:8383/admin       # oMLX admin dashboard (through the tunnel)
ssh -t studio herdr                    # attach to the oMLX pane interactively
```

### The Inference Manager

`~/bin/infermgr` is the single entry point for managing the stack (runs as the `llm` user, **never with sudo** — it hard-refuses root):

| Command | Action |
|---|---|
| `up` | Start herdr server + oMLX pane; idempotent (verifies and exits if already healthy) |
| `down` | Graceful, ordered teardown: Ctrl+C to oMLX, wait for the port to free, then stop the herdr server |
| `restart` | `down` + `up` |
| `status` | herdr/oMLX running state, workspace/pane IDs, served model list, API key presence (hidden — `status --show-key` prints the key) |
| `update` | Full refresh sequence (see below) |

Both `--up`-style flags and plain subcommands work.

### After a reboot

```bash
ssh studio '~/bin/infermgr up'
# (optionally raise the wired limit first if loading 3-bit-class models:)
ssh studio 'sudo sysctl iogpu.wired_limit_mb=243712'   # needs admin pw
```

`infermgr up` is idempotent: if the stack is already up it verifies the API and exits.

### Changing oMLX configuration

- **Live changes** (models, memory guard, ports): oMLX `/admin` dashboard — changes are written by the oMLX process itself, so ownership stays correct.
- **File edits** (`~/.omlx/settings.json`): only while the server is stopped (`infermgr down` or the pane is idle), then `infermgr up`. A running server won't re-read the file and may overwrite your edit.

### Restarting the oMLX server

The oMLX dashboard's Restart button is unavailable by design here — it only works when the server runs under oMLX's own menu-bar/launchd supervisor, which this setup deliberately avoids (the launchd/PTY hang issue). herdr is the supervisor. Instead:

```bash
~/bin/infermgr restart
```

## Keeping things up to date

Nothing auto-updates — deliberately. An inference appliance breaking because a release changed a flag overnight is worse than a manual, notes-checked upgrade every few weeks. The rhythm: **packages update as admin; the stack restarts as `llm`.**

| Component | How | Notes |
|---|---|---|
| oMLX | `brew upgrade omlx` | Fast-moving; **read the release notes first** — watch for flag changes (`omlx serve --help` against the new binary before scripting) and the launchd/PTY issue (#1814) |
| herdr | `brew upgrade herdr` | Built-in `herdr update` is disabled for Homebrew installs — brew is the update path. Server-side fixes need a herdr server restart to take effect |
| Homebrew | `brew update` | Before any install/upgrade |
| macOS | Software Update, manually | Defer automatic restarts — an unattended reboot mid-model-load kills the load |
| Models | oMLX dashboard / HF downloader | "Updating" a model = re-download the newer revision |

### The full refresh: `infermgr update`

One command now wraps the whole documented sequence. It deliberately spans two identities — brew needs the **admin user** (not root), and the stack restart needs the **service user**; that split cannot be collapsed, not even with sudo (brew refuses root; the stack's `$HOME` paths would break; and the llm-writable script under sudo would be a priv-esc vector — `infermgr` hard-refuses EUID 0 for this reason).

```bash
# 1. As ADMIN (SSH into the admin account — or console):
brew update && brew upgrade omlx herdr

# 2. As llm:
~/bin/infermgr update      # prints the admin commands as a reminder, waits for
                           # your confirmation (retry loop), then: bounces the
                           # herdr server onto the new binary, stops any old-binary
                           # oMLX, relaunches via `up` (healthcheck included), and
                           # tails the pane so you can eyeball the new version banner
```

Key facts that make this sequence make sense:

- **A herdr server restart restores layout, not processes** — panes come back as bare shells. That's why the refresh bounces herdr and then re-runs `up`.
- **The running oMLX keeps running the old binary after an upgrade** — the relaunch inside `update` is what moves you onto the new version.
- **If oMLX's startup banner wording changes** in a release, align the `--match "startup"` string in `infermgr` (tighten to `"Started server process"` if you want precision).
- **`brew services` / `omlx start` are never used here** — that's the launchd path that hangs headless (#1814). Foreground-in-a-herdr-pane is the supported shape.

### macOS updates

Patch manually in a window you choose (model loads die with unattended reboots). After the reboot ritual:

```bash
ssh studio '~/bin/infermgr up'                  # stack back up
ssh studio 'sudo pfctl -si | head -3'           # pf re-enabled by its LaunchDaemon (admin pw)
```

The two LaunchDaemons (`local.pf`, `local.wiredlimit`) need no maintenance — they call stock system tools.

## Security model

```
Internet ──▶ [pf: block in all] ──▶ (only SSH from <admin> IPs survives)
                                        │
                                        ▼
                              sshd (key-only, no passwords)
                                        │
                                        ▼
                              llm user (standard, home-confined)
                                        │
                          ┌─────────────┴─────────────┐
                          ▼                           ▼
                   herdr server                 oMLX (127.0.0.1:8383)
```

- A compromised oMLX process gets: the `llm` account, its models, and its cache. It cannot sudo, cannot reach other users' data (TCC + perms), and its listener is unreachable from the network.
- A compromised desktop key gets: an `llm` shell. Same blast radius.
- Recovery from anything: the admin account (console access, holds sudo) is not reachable via network at all once `AllowUsers llm` is set.
- The macOS **Application Firewall is not used** — it is per-app and cannot do IP-based rules. pf does the real work.
- The Remote Login **per-user allow list** (`com.apple.access_ssh` group) stacks with sshd's `AllowUsers`: both must admit `llm`.

## Lessons baked into the setup (gotcha reference)

These were all hit during bring-up. Each is handled in the script; this list exists so nobody debugs them twice.

1. **`brew tap jundot/omlx` fails with "terminal prompts disabled"** — the shorthand clones a nonexistent `homebrew-omlx` repo (GitHub 404 → phantom credential prompt). Use the explicit tap URL: `brew tap jundot/omlx https://github.com/jundot/omlx`.
2. **Remote Login has a per-user allow list** — a user missing from `com.apple.access_ssh` cannot SSH *even with a perfect key*. Enforced before key/password auth is considered.
3. **Non-default SSH key filenames are silently not offered** — if the desktop's key isn't `~/.ssh/id_*`-named, add an `IdentityFile` + `IdentitiesOnly yes` Host block, or auth silently falls back to password.
4. **`sudo -u llm` inherits the caller's cwd** — if you run from `~/Downloads`, the `llm` user can't traverse it: `getcwd: Permission denied` noise and broken relative paths. Always `cd "$HOME"` first in `sudo -u` shells.
5. **herdr's `workspace list` / `pane list` print JSON** — never parse with awk column surgery; extract fields (`"pane_id":"…"`) with python3 or a tolerant regex.
6. **herdr pane IDs are two-segment** (`w9:p1`); tab IDs are three-part (`w9:t1`). Don't conflate them when scripting.
7. **`herdr pane run` is variadic** — pass the command as separate tokens, not one quoted string.
8. **Connection refused on the tunnel = nothing listening server-side** — `channel 3: open failed` means the forwarded port has no listener; check `lsof -nP -iTCP:8383` before suspecting the network.
9. **macOS keyboard-interactive auth is single-shot** — a wrong password closes the connection (`Connection closed by ...`) instead of the classic three retries.
10. **A Mac with no GUI login runs no user LaunchAgents** — that's why herdr/oMLX are brought up over SSH per boot rather than auto-started, and why the only LaunchDaemons are root-owned (pf, wired limit).
11. **Spotlight churn hurts model loads** — `mdutil -i off` on the model dir; the SSD cache thrash matters more than the RAM.
12. **The oMLX dashboard's Restart button is intentionally dead here** — it requires oMLX's own launchd supervisor (the one that hangs headless). Restart via `infermgr restart`.
13. **Never run `sudo infermgr`** — brew needs the admin user, not root; the stack's paths assume the service user; and a service-user-writable script run under sudo is a priv-esc vector. The tool refuses EUID 0 on every command.

## Hardware/model context

- **Machine**: Mac Studio, high-memory configuration (Apple Silicon, large unified-memory pool)
- **Engine**: oMLX with MLX; memory guard `balanced` by default
- **Wired-memory ceiling**: default ~75–80% of RAM (~192–204GB usable); raised to ~238GB *per-session or via the optional LaunchDaemon* — always **before** starting oMLX, which reads the Metal ceiling once at startup
- **Reference builds** (as of Nov–Dec 2026 research): gen-1 Inkling Small at ~141GB (daily driver class), Inkling 2 Small at ~3-bit (~225GB, requires the raised ceiling, borderline), Inkling 2 Mini at ~20GB (fast tier / co-resident)

## File map

```
/Users/llm/
├── .omlx/
│   ├── api.key                # API key (600, llm-owned)
│   ├── models/                # MLX model directory (Spotlight-indexing off)
│   └── settings.json          # written by oMLX/dashboard; edit only when stopped
├── bin/
│   ├── infermgr               # Inference Manager: up/down/restart/status/update
└── .config/herdr/
    ├── herdr.sock             # API socket (server owns all PTYs)
    └── herdr-server.log

/etc/ssh/sshd_config.d/99-headless-hardening.conf   # password auth off, etc.
/etc/pf.anchors/studio-headless                      # firewall rules (edit admin IPs here)
/etc/pf.conf                                         # + anchor hook at bottom
/Library/LaunchDaemons/local.pf.plist                # pf at boot
/Library/LaunchDaemons/local.wiredlimit.plist        # optional wired-limit at boot
```

## Setup

Run `setup.sh` once as the admin user, over SSH. See the script header for the phase-by-phase breakdown. It is re-runnable: completed phases are detected and skipped.

One-liner (stdin stays attached to your terminal for the interactive prompts). `latest` is a moving tag that tracks the most recent release; to pin an exact version, substitute `v0.1.2`:

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/machtendo/llm-inference/latest/setup.sh)
```

Review-first (recommended the first time — it is a sudo-heavy hardening script):

```bash
curl -fsSL https://raw.githubusercontent.com/machtendo/llm-inference/latest/setup.sh -o setup.sh
less setup.sh      # read it, then run when satisfied
bash setup.sh
```

Order-of-operations cheat sheet:

1. DHCP reservation for the Studio *and* the desktop (stable IPs keep pf honest)
2. Run the script as admin; it creates `llm`, installs your key, manages the allow list
3. Verify key login from the desktop **before** answering "yes" to the sshd-hardening gate
4. Keep the session open through the firewall phase; the pf watchdog (5-min auto-disable) protects you
5. Reboot test: pf re-enables, `ssh studio '~/bin/infermgr up'` brings the stack up

## Verify

```bash
ssh studio 'lsof -nP -iTCP:22 -sTCP:LISTEN'          # sshd listening
ssh studio '~/bin/infermgr status'                   # stack + served models
ssh studio 'sudo pfctl -si | head -5'                # firewall counters
ssh studio 'memory_pressure | tail -1'              # green = healthy
```

A phone on the LAN (not in the admin table) should time out on SSH — that's default-deny working.

---

*Built 2026-12-04, updated 2026-12-07. oMLX via `brew tap jundot/omlx https://github.com/jundot/omlx`; herdr 0.9.5 (Apache 2.0); pf per-stock macOS. Keep the anchor file handy.*
