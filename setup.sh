#!/bin/bash
#
# headless-studio-setup.sh — Interactive setup for a macOS Inference Server
# inference server, run ONCE as your ADMIN user over SSH.
#
# What it does:
#   0. Preflight (interface, admin IPs, service username, Remote Login check)
#   1. Creates the 'llm' standard service user if missing; installs your
#      desktop's SSH public key into ITS authorized_keys; manages the
#      Remote Login per-user ALLOW LIST (com.apple.access_ssh service ACL)
#   2. Locks down the GUI/login path and hardens sshd (password auth off)
#   3. Installs Homebrew + oMLX + herdr (as admin — binaries are machine-wide)
#   4. Sets up the service user's home (~/.omlx, API key, ~/bin/infermgr)
#      and optionally starts herdr + oMLX as that user
#   5. Optional: GPU wired-memory LaunchDaemon
#   6. pf firewall: default deny, SSH/ping exceptions for admin IPs,
#      with a 5-minute auto-disable watchdog before it sticks
#
# NOTES ON THE SSH ALLOW LIST:
#   * System Settings → Sharing → Remote Login has TWO gates beyond sshd:
#     the per-user allow list ("Only these users"), enforced via the
#     com.apple.access_ssh group, and an "Allow full disk access for remote
#     users" toggle. A user NOT on the allow list cannot SSH even with a
#     perfect key and account — sshd just fails the session.
#   * This script ensures the service user is admitted to the allow list,
#     and keeps YOUR admin account admitted during bootstrap.
#   * FDA-for-remote-users: leave OFF (the service user's workload lives in
#     its home directory; FDA would only widen blast radius). Enable it
#     manually only if you ever hit TCC "Operation not permitted" walls.
#
# NOTE ON THE oMLX TAP:
#   * `brew tap jundot/omlx` (shorthand) tries to clone github.com/jundot/
#     homebrew-omlx, which does NOT exist (404 → git asks for credentials
#     → "terminal prompts disabled"). The formula lives in the MAIN repo.
#     Use the explicit tap URL: brew tap jundot/omlx https://github.com/jundot/omlx
#
# NOTE ON sudo -u:
#   * `sudo -u llm` inherits the CALLING user's cwd (e.g. ~/Downloads),
#     which llm cannot traverse (macOS user homes are drwxr-x--- + TCC).
#     bash then spews "getcwd: Permission denied" noise and any relative
#     path would misbehave. Every sudo -u invocation below begins with
#     cd "$HOME" to neutralize this.
#
# NOTE ON ask_yn (bug found 2026-12-04, fixed):
#   * ask_yn originally returned its answer via EXIT STATUS, but every
#     caller captured it with $( ) — which captures STDOUT. Result: every
#     yes/no gate read as "no" regardless of input. It now PRINTS 0 (yes)
#     or 1 (no) on stdout, matching the $( ) call sites.
#
# NOTES ON herdr CLI ground truth (verified against herdr 0.9.5, 2026-12-07):
#   * `herdr workspace list` and `herdr pane list` print JSON — parse with
#     python3 (fallback sed/regex), never awk column surgery.
#   * PANE IDs are TWO segments: <workspace>:p<N> (e.g. w9:p1). Tabs have
#     their own three-part tab_id (w9:t1) — do NOT conflate the two when
#     extracting pane ids.
#   * `herdr pane run <PANE_ID> <COMMAND>...` is variadic — pass the
#     command as separate argv tokens, NOT one quoted string.
#   * Server socket: ~/.config/herdr/herdr.sock — poll it; do not sleep
#     a fixed duration and hope.
#
# NOTE ON the Inference Manager (merged 2026-12-07):
#   * Phase 4 installs ~/bin/infermgr (commands: up | down | restart |
#     status [--show-key] | update). On re-run it refreshes the binary.
#   * infermgr refuses to run as root (brew needs the admin USER, not
#     root; $HOME-relative paths; llm-writable file = sudo priv-esc vector).
#   * `update` splits identities by design: admin pastes the brew line,
#     then the service user runs the llm-side refresh.
#
# USAGE
#   scp headless-studio-setup.sh admin@studio:~
#   ssh admin@studio
#   cd /tmp && chmod +x ~/headless-studio-setup.sh && ~/headless-studio-setup.sh
#
# NOTES
#   * Re-runnable: completed steps are detected and skipped.
#   * KEEP THIS SSH SESSION OPEN THROUGH THE FIREWALL PHASE.
#   * macOS 15+, Apple Silicon.

set -u

# ────────────────────────────── helpers ──────────────────────────────────
BOLD=$'\033[1m'; DIM=$'\033[2m'; RED=$'\033[31m'; GRN=$'\033[32m'; YLW=$'\033[33m'; RST=$'\033[0m'

say()  { printf '%s\n' "${BOLD}==>${RST} $*"; }
ok()   { printf '  %s✓%s %s\n' "$GRN" "$RST" "$*"; }
warn() { printf '  %s!%s %s\n' "$YLW" "$RST" "$*"; }
die()  { printf '  %s✗ %s%s\n' "$RED" "$*" "$RST" >&2; exit 1; }

ask() { # ask "Question" "default" -> answer on stdout
  local q="$1" def="${2:-}" ans
  if [[ -n $def ]]; then
    read -r -p "$(printf '%s' "${DIM}${q} ${YLW}[${def}]${RST} ")" ans || ans=""
  else
    read -r -p "$(printf '%s' "${BOLD}${q}${RST} ")" ans || ans=""
  fi
  printf '%s' "${ans:-$def}"
}

ask_yn() { # ask_yn "Question" default(yes|no) -> PRINTS "0"=yes "1"="no" on stdout
  # Callers use [[ $(ask_yn ...) == 0 ]], so the answer must go to STDOUT.
  local q="$1" def="${2:-yes}" suffix ans
  [[ $def == yes ]] && suffix="Y/n" || suffix="y/N"
  read -r -p "$(printf '%s' "${DIM}${q} ${YLW}[${suffix}]${RST} ")" ans || ans=""
  ans=${ans:-$def}
  if [[ $ans =~ ^[Yy] ]]; then printf '0'; else printf '1'; fi
}

pause_here() {
  printf '\n  %s(press Enter to continue)%s' "$DIM" "$RST"; read -r _
}

phase() { printf '\n%s══ %s ══%s\n' "$BOLD" "$*" "$RST"; }

hostname_short() { scutil --get ComputerName 2>/dev/null | tr -d ' ' || echo studio; }

# Deployment configuration (customize here, not in phase bodies)
PORT_OMLX=8383                    # oMLX API port (loopback-only; clients reach it via SSH tunnel)
MODEL_DIR=".omlx/models"          # oMLX model directory (relative to the service account's $HOME)
MEMORY_GUARD="balanced"            # oMLX memory-guard policy (balanced | strict | unbounded — as supported by your oMLX build)
WIRED_LIMIT_PCT=93                # Phase 5: % of RAM the GPU wired-memory daemon raises the ceiling to
PF_ANCHOR_NAME="studio-headless"  # pf anchor file name under /etc/pf.anchors/ (referenced from /etc/pf.conf)

# globals filled by preflight
EXT_IF="en0"; ADMIN_IPS=""; LLM_USER="llm"; HOST_HINT=""; LOCAL_IP=""

# ────────────────────────────── phase 0: preflight ────────────────────────
preflight() {
  phase "Phase 0: Preflight"

  [[ $(uname) == Darwin && $(uname -m) == arm64 ]] || die "This script targets macOS on Apple Silicon."
  [[ $(id -u) -ne 0 ]] || die "Do not run this script as root — run as an Administrator user."
  id -Gn | tr ' ' '\n' | grep -qx admin || die "Run as a member of the Administrators group."
  sudo -v || die "This script needs sudo."
  ok "Running as an Administrator - User: '$(whoami)'"

  sw_vers | sed 's/^/  /'

  EXT_IF=$(route get default 2>/dev/null | awk '/interface:/ {print $2; exit}')
  EXT_IF=$(ask "Network Interface for Firewall rules" "${EXT_IF:-en0}")

  LOCAL_IP=$(ipconfig getifaddr "$EXT_IF" 2>/dev/null || true)
  say "Server IP on $EXT_IF: ${LOCAL_IP:-unknown}"

  read -r -p "$(printf '%s' "${DIM}Client IP address(es) allowed for SSH access, comma-separated — not this machine's address: ${RST}")" ADMIN_IPS
  ADMIN_IPS=$(printf '%s' "$ADMIN_IPS" | tr -d ' ')
  [[ -n $ADMIN_IPS ]] || die "Minimum of one Client IP is required - more can be added later."
  ok "Client IPs: $ADMIN_IPS"

  printf '%s' "$ADMIN_IPS" | grep -q "$LOCAL_IP" && \
    die "You entered this server's IP ($LOCAL_IP) as the only client-side IP — pf would then only admit SSH from the server itself, locking you out. Enter your client IP address(es)."

  LLM_USER=$(ask "Service username to create/use" "llm")
  [[ -n $LLM_USER ]] || die "Need a username for service account."
  ok "Service Account: $LLM_USER"

  HOST_HINT=$(hostname_short)
  fdesetup status 2>/dev/null | grep -q "FileVault is On" && \
    warn "FileVault is ON: Note - CLI-created users have no SecureToken. Harmless for a headless service account, as it never unlocks the disk."

  # Remote Login must be ON for any of this to matter
  if sudo systemsetup -getremotelogin | grep -q "Off"; then
    warn "Remote Login (sshd) is currently OFF."
    if [[ $(ask_yn "Enable Remote Login now?" "yes") == 0 ]]; then
      sudo systemsetup -setremotelogin on && ok "Remote Login Enabled"
    else
      warn "Continuing without Remote Login — SSH setup will not work until it's on."
    fi
  else
    ok "Remote Login is ON"
  fi

  pause_here
}

# ─────────── ssh allow list (com.apple.access_ssh service ACL) ───────────
# The Sharing pane's "Only these users" list is backed by this group.
# Group EXISTS  → only members can SSH; llm must be in it.
# Group ABSENT  → all users can SSH; restriction handled later by AllowUsers.
ensure_ssh_allowlist() {
  if dscl . -read /Groups/com.apple.access_ssh >/dev/null 2>&1; then
    say "SSH Allow List is ACTIVE."
    if sudo dseditgroup -o checkmember -m "$LLM_USER" com.apple.access_ssh >/dev/null 2>&1; then
      ok "'$LLM_USER' is already on the Allow List"
    else
      sudo dseditgroup -o edit -a "$LLM_USER" -t user com.apple.access_ssh \
        || die "Unable to add '$LLM_USER' to SSH Allow List (com.apple.access_ssh)."
      ok "Added '$LLM_USER' to SSH Allow List"
    fi
    # keep the bootstrap admin admitted so this session never gets orphaned
    if ! sudo dseditgroup -o checkmember -m "$(whoami)" com.apple.access_ssh >/dev/null 2>&1; then
      sudo dseditgroup -o edit -a "$(whoami)" -t user com.apple.access_ssh
      warn "Added Administrator user '$(whoami)' to preserve active session."
      warn "Suggestion: Remove current Administrator user from the SSH Allow List manually once pf + hardening are verified:"
      warn "  System Settings → Sharing → Remote Login ⓘ, or: sudo dseditgroup -o delete -m $(whoami) com.apple.access_ssh"
    fi
  else
    say "No SSH Allow List exists — Remote Login currently allows ALL users (not recommended)."
    say "(sshd 'AllowUsers $LLM_USER' in Phase 2 will restrict SSH to the LLM Service Account.)"
    if [[ $(ask_yn "Also create the GUI allow list now with '$LLM_USER' + '$(whoami)'?" "no") == 0 ]]; then
      sudo dseditgroup -o create -q com.apple.access_ssh
      sudo dseditgroup -o edit -a "$LLM_USER"  -t user com.apple.access_ssh
      sudo dseditgroup -o edit -a "$(whoami)"  -t user com.apple.access_ssh
      ok "SSH Allow List created with '$LLM_USER' and '$(whoami)'"
    else
      ok "Unrestricted for now — In Phase 2, AllowUsers will restrict to '$LLM_USER'"
    fi
  fi

  say "One more GUI-only toggle to decide on (no CLI option):"
  say "  System Settings → General → Sharing → Remote Login (ⓘ) →"
  say "  'Allow Full Disk Access (FDA) for Remote Users' — Recommended: LEAVE OFF."
  say "  '$LLM_USER' runs entirely within home directory (inference, models, cache, herdr),"
  say "  no FDA required; enabling it would only widen potential attack surface."
  pause_here
}

# ───────────────── phase 1: service user + key install ───────────────────
phase_llm_user() {
  phase "Phase 1: Service User ('$LLM_USER') + SSH Key + Allow List"

  if dscl . -read "/Users/$LLM_USER" >/dev/null 2>&1; then
    ok "User '$LLM_USER' already exists"
  else
    say "Creating Standard User '$LLM_USER' (no admin rights)."
    say "Set Password"
    local pw pw2
    while :; do
      read -r -s -p "  Password for $LLM_USER: " pw; echo
      read -r -s -p "  Confirm: " pw2; echo
      [[ $pw == "$pw2" && -n $pw ]] && break
      warn "Password fields empty or mismatched. Please try again."
    done
    # Password appears briefly in the process list; this is a local-only,
    # single-admin machine and the account is key-auth-only afterward.
    sudo sysadminctl -addUser "$LLM_USER" -fullName "LLM Service Account" -password "$pw" \
      || die "sysadminctl failed to create the user."
    unset pw pw2
    [[ -d "/Users/$LLM_USER" ]] || sudo createhomedir -c "$LLM_USER" >/dev/null 2>&1
    dscl . -read "/Users/$LLM_USER" UniqueID >/dev/null 2>&1 || die "Failed to create user."
    ok "Created Standard User '$LLM_USER' (home: /Users/$LLM_USER)"
  fi

  # authorized_keys for the service user
  say "Paste client-side Public Key (Client: ssh-keygen -t ed25519)"
  say "(Leave EMPTY to skip if a key is already installed and verified.)"
  local key
  read -r key
  if [[ $key == ssh-* || $key == ecdsa-* ]]; then
    sudo mkdir -p "/Users/$LLM_USER/.ssh"
    if sudo grep -qF "$key" "/Users/$LLM_USER/.ssh/authorized_keys" 2>/dev/null; then
      ok "Public Key already installed."
    else
      printf '%s\n' "$key" | sudo tee -a "/Users/$LLM_USER/.ssh/authorized_keys" >/dev/null
      ok "Public Key installed."
    fi
    sudo chown -R "$LLM_USER" "/Users/$LLM_USER/.ssh"
    sudo chmod 700 "/Users/$LLM_USER/.ssh"
    sudo chmod 600 "/Users/$LLM_USER/.ssh/authorized_keys"
    # Fingerprint display — compare against `ssh-keygen -lf` on the desktop
    say "Installed key fingerprint (compare with the desktop's 'ssh-keygen -lf ~/.ssh/<key>.pub'):"
    sudo ssh-keygen -lf "/Users/$LLM_USER/.ssh/authorized_keys" | sed 's/^/  /'
    warn "Client must have the matching Private Key installed!"
    warn "If it's a non-default filename, add an ssh_config Host block with 'IdentityFile'."
  else
    warn "No Public Key added."
    warn "Continuing. Note that '$LLM_USER' will not have SSH access until a Public Key is provided."
  fi

  # The allow list gates SSH BEFORE keys/passwords are even considered
  ensure_ssh_allowlist

  if [[ $(ask_yn "Have you verified 'ssh ${LLM_USER}@${LOCAL_IP}' works from the Client with no password prompt?" "no") == 0 ]]; then
    ok "Key Login for '$LLM_USER' Confirmed."
    HARDEN_SSHD=1
  else
    warn "Do this NOW in another Terminal Session. Password Authentication hardening is skipped until verified."
    warn "Re-run the script after it works."
    HARDEN_SSHD=0
  fi
}

# ───────────────── phase 2: login path + sshd hardening ──────────────────
phase_lockdown() {
  phase "Phase 2: GUI Lockdown + SSH Hardening"

  sudo defaults delete /Library/Preferences/com.apple.loginwindow autoLoginUser 2>/dev/null \
    && ok "Removed Auto-Login." || ok "Auto-Login is not configured."

  sudo defaults write /Library/Preferences/com.apple.loginwindow GuestEnabled -bool false && ok "Guest Account Disabled"

  # Keep the headless server awake while ON POWER: disable idle system sleep
  # for the AC profile ONLY (-c). Deliberately NOT '-a':
  #   * Desktops (Studio/mini) have no battery profile, so -c === -a there.
  #   * Laptops on battery keep their normal sleep settings — a portable
  #     that ran '-a' would never idle-sleep on battery, and a laptop bagged
  #     awake can overheat. Serving-on-battery was never the design goal;
  #     if someone uses a MacBook as the inference box on wall power, -c
  #     keeps it awake exactly while plugged in.
  # Display sleep is left at the machine's current setting — moot on a
  # headless box (no GUI session). Takes effect immediately, survives
  # reboots (pmset is persistent). Idempotent: same value re-set is a no-op.
  # Parser reads the AC Power section when per-profile output exists
  # (laptops); on desktops there is only one unnamed section, so fall back
  # to the first sleep line.
  local cur_sleep
  cur_sleep=$(pmset -g custom | awk '/^AC Power:/{ac=1} ac && /^[[:space:]]*sleep[[:space:]]/{print $2; exit}')
  [[ -z "$cur_sleep" ]] && cur_sleep=$(pmset -g custom | awk '/^[[:space:]]*sleep[[:space:]]/{print $2; exit}')
  if [[ "$cur_sleep" == 0 ]]; then
    ok "Idle sleep already disabled for the power-adapter profile."
  else
    [[ -n "$cur_sleep" ]] && say "Current idle sleep (on power): ${cur_sleep} min."
    sudo pmset -c sleep 0 \
      && ok "Idle sleep disabled on wall power (network stays up; battery sleep untouched; display sleep unchanged)." \
      || warn "Could not disable system sleep — the box may hibernate when idle on power."
  fi

  for svc in com.apple.screensharing com.apple.AppleFileServer; do
    if sudo launchctl list "$svc" &>/dev/null; then
      sudo launchctl unload -w "/System/Library/LaunchDaemons/${svc}.plist" 2>/dev/null \
        && ok "Stopped $svc" || warn "Could not unload $svc (may be off already)."
    else
      ok "$svc not running."
    fi
  done

  if [[ ${HARDEN_SSHD:-1} == 0 ]]; then
    warn "sshd left as-is, key login not yet verified."
    return 0
  fi

  # Key-only enforcement strands password-authenticated admin sessions: the
  # CURRENT session survives the sshd restart, but once it ends there is no
  # way back in without console access (observed 2026-12-08). Guard the
  # admin's own key path BEFORE writing the hardening config.
  if [[ -s "$HOME/.ssh/authorized_keys" ]]; then
    ok "Key Authorization already in place for Administrator User '$USER'"
  else
    warn "No ~/.ssh/authorized_keys for current Administrator User ('$USER')."
    warn "After key-only enforcement, a password-based admin SSH login"
    warn "cannot reconnect — recovery would require console access."
    if [[ $(ask_yn "Install the public key for current Administrator User?" "yes") == 0 ]]; then
      say "Paste the Client's Public Key (the same Public Key installed for '$LLM_USER' would be valid):"
      read -r akey
      if [[ -n $akey ]]; then
        mkdir -p "$HOME/.ssh" && chmod 700 "$HOME/.ssh"
        printf '%s\n' "$akey" >> "$HOME/.ssh/authorized_keys"
        chmod 600 "$HOME/.ssh/authorized_keys"
        ok "Key installed for Administrator User ('$USER')"
      else
        warn "No Public Key provided — proceed only if you have console access to this machine."
      fi
    fi
  fi

  local conf="/etc/ssh/sshd_config.d/99-headless-hardening.conf"
  if grep -q 'Include.*/etc/ssh/sshd_config.d' /etc/ssh/sshd_config 2>/dev/null && sudo mkdir -p /etc/ssh/sshd_config.d; then
    if [[ ! -f $conf ]]; then
      sudo tee "$conf" >/dev/null <<'EOF'
PasswordAuthentication no
KbdInteractiveAuthentication no
ChallengeResponseAuthentication no
PermitRootLogin no
PubkeyAuthentication yes
EOF
      ok "Wrote drop-in $conf"
    else ok "Drop-in $conf already present"; fi
  else
    sudo cp /etc/ssh/sshd_config /etc/ssh/sshd_config.pre-headless
    for line in "PasswordAuthentication no" "KbdInteractiveAuthentication no" \
                "ChallengeResponseAuthentication no" "PermitRootLogin no" \
                "PubkeyAuthentication yes"; do
      sudo sed -i '' "s/^#\?${line%% *}[[:space:]].*/$line/" /etc/ssh/sshd_config 2>/dev/null
      grep -q "^$line" /etc/ssh/sshd_config || echo "$line" | sudo tee -a /etc/ssh/sshd_config >/dev/null
    done
    ok "Edited /etc/ssh/sshd_config (backup: sshd_config.pre-headless)"
  fi

  if [[ $(ask_yn "Restrict SSH to '$LLM_USER' only (No SSH access for Administrator User)?" "yes") == 0 ]]; then
    echo "AllowUsers $LLM_USER" | sudo tee -a /etc/ssh/sshd_config >/dev/null
    ok "AllowUsers: $LLM_USER  (Administrator User will NOT have SSH access — deliberate)"
    warn "NOTE: This stacks with the GUI allow list — both must admit '$LLM_USER'."
  fi

  # Validate BEFORE restarting, so a bad config can't kill the door
  if ! sudo /usr/sbin/sshd -t 2>/tmp/sshd_t.err; then
    cat /tmp/sshd_t.err | sed 's/^/  /'
    die "sshd config FAILED validation — Service not restarted. Fix and run this script again."
  fi
  ok "Service Configuration for sshd PASSED validation."

  say "Restarting sshd (CURRENT session remains open)..."
  sudo launchctl kickstart -k system/com.openssh.sshd && ok "Service sshd Restarted"
  warn "Confirm 'ssh ${LLM_USER}@${LOCAL_IP}' from the client still works before moving on."
  pause_here
}

# ───────────────── phase 3: software install (as admin) ──────────────────
ensure_brew() {
  if command -v brew >/dev/null; then ok "Homebrew present"; eval "$(brew shellenv)"; return; fi
  say "Installing Homebrew as the admin user..."
  /bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh)" || die "brew install failed"
  local brew_bin=/opt/homebrew/bin/brew
  [[ -x $brew_bin ]] || brew_bin=/usr/local/bin/brew
  eval "$("$brew_bin" shellenv)"
  ok "Homebrew installed"
}

install_omlx() {
  # IMPORTANT: the shorthand `brew tap jundot/omlx` clones github.com/
  # jundot/homebrew-omlx, which does NOT exist (verified 2026-12-04: HTTP 404).
  # The formula lives in the MAIN repository, so the tap needs the explicit URL.
  brew tap jundot/omlx https://github.com/jundot/omlx \
    || die "oMLX tap failed — check that https://github.com/jundot/omlx is reachable"
  # Homebrew 6+ requires trusting third-party formulas before install;
  # harmless no-op on older versions.
  brew trust --formula jundot/omlx/omlx 2>/dev/null \
    || brew trust jundot/omlx 2>/dev/null || true
  # Custom-kernel builds need FULL Xcode with the Metal toolchain (CLT alone
  # lacks `metal`). Homebrew's installer only ever installs CLT, so check on
  # THIS machine before choosing the flag. Without kernels, models fall back
  # to slower generic paths (per the formula: GLM-5.2 prefill ~30x slower).
  local omlx_args=()
  # Detection deliberately EXECUTES the Metal compiler, not `xcrun -f metal`:
  # since Xcode 26 `metal` is a shim whose mere presence does NOT prove the
  # separately-downloaded Metal toolchain behind it works (formula source
  # says the -f lookup "succeeds and the build then fails much later with
  # an opaque CMake error"). `xcrun metal --version` is the formula's own
  # recommended preflight; a stale xcrun cache can false-negative, cured
  # by: rm -f "${TMPDIR:-/tmp}/xcrun_db"
  if [[ "$(xcode-select -p)" == "/Applications/Xcode.app"* ]] \
     && /usr/bin/xcrun metal --version >/dev/null 2>&1; then
    omlx_args=(--with-custom-kernel)
    say "Full Xcode + Metal toolchain detected — building oMLX with custom kernels"
  else
    warn "No full Xcode/Metal toolchain — installing oMLX WITHOUT custom kernels."
    warn "For native kernels later: install Xcode, run 'xcodebuild -downloadComponent"
    warn "MetalToolchain', then 'brew reinstall omlx --with-custom-kernel'."
  fi
  # Formula prompts to confirm kernel-less installs (30s timeout, cancels on
  # miss); echo y satisfies it when installing without the kernels, and is a
  # harmless no-op when the kernel flag is present.
  # NOTE the array-expansion guard: macOS ships bash 3.2, where set -u treats
  # "${arr[@]}" of an EMPTY array as an unbound variable (fixed in bash 4.4).
  # The + form expands to nothing when the array is empty, safely under set -u.
  echo y | brew install ${omlx_args[@]+"${omlx_args[@]}"} jundot/omlx/omlx \
    || die "oMLX install failed — run 'omlx --help' docs check; the formula requires macOS 15+ on Apple Silicon"
}

phase_software() {
  phase "Phase 3: oMLX + Herdr Installation"

  # Binaries in /opt/homebrew/bin are executable by every user on the box,
  # so we install ONCE here and run as '$LLM_USER' later. Package updates
  # are performed by the admin in future sessions.
  ensure_brew

  if command -v omlx >/dev/null; then
    ok "oMLX installed ($(omlx --version 2>/dev/null || echo present))"
  else
    say "Installing oMLX..."
    install_omlx
    ok "oMLX Installed."
  fi

  if command -v herdr >/dev/null; then ok "Herdr Installed"
  else
    say "Installing Herdr..."
    brew install herdr || die "Herdr Installation Failed."
    ok "Herdr Installed."
  fi

  sudo mdutil -i off "/Users/$LLM_USER/.omlx" >/dev/null 2>&1 && ok "Spotlight off for the Model Directory." || true
}

# ───────────── phase 4: service-user home setup + (optional) start ────────
phase_service_home() {
  phase "Phase 4: '$LLM_USER' Home Setup (models, oMLX API Key, infermgr)"

  # NOTE: every sudo -u starts with 'cd "$HOME"' — see header note. Without
  # it, sudo inherits the admin caller's cwd (e.g. ~/Downloads), which the
  # service user cannot traverse, producing getcwd errors and relative-path
  # hazards.
  sudo -u "$LLM_USER" -H bash -c "cd \"\$HOME\" && mkdir -p ~/$MODEL_DIR ~/bin ~/.omlx ~/.config/herdr && umask 077" \
    || die "Could not set up /Users/$LLM_USER"

  sudo -u "$LLM_USER" -H bash -c \
    'cd "$HOME" && { [[ -s ~/.omlx/api.key ]] || { openssl rand -hex 12 > ~/.omlx/api.key; chmod 600 ~/.omlx/api.key; }; }' \
    && ok "oMLX API Key: /Users/$LLM_USER/.omlx/api.key"

  # ── Inference Manager ────────────────────────────────────────────────
  sudo tee "/Users/$LLM_USER/bin/infermgr" >/dev/null <<'EOS'
#!/bin/bash
#
# infermgr — Inference Manager for a macOS Inference Server appliance.
#
# Manages the oMLX + Herdr inference stack as the 'llm' service user.
#
# USAGE
#   infermgr up          (or --up)       Start services: herdr server + oMLX pane
#   infermgr down        (or --down)     Stop managed services (oMLX, then herdr server)
#   infermgr restart     (or --restart)  Restart the stack (down, then up)
#   infermgr status      (or --status)   Show what's running (incl. served models)
#   infermgr status --show-key           Status, printing the API key value
#   infermgr update      (or --update)   Full refresh sequence (see UPDATE MODE below)
#   infermgr help                        Usage
#
# DESIGN NOTES
#   * Runs entirely as the unprivileged service user. No sudo, ever.
#     HARD RULE: do NOT run this script with sudo/as root —
#       - Homebrew refuses to run as root (the admin part would fail anyway)
#       - $HOME-relative paths would point at /var/root, not the service
#         user's home (wrong key file, wrong Herdr socket)
#       - llm-side services launched as root would leave root-owned files
#         inside the service user's directories
#       - this file is WRITABLE BY THE SERVICE USER; running it via sudo
#         would make it a privilege-escalation vector (decision 2026-12-07)
#     A guard (check_identity) refuses EUID 0 for every command.
#   * Idempotent: `up` on a running stack verifies and exits cleanly.
#   * Fails LOUD: every step names the exact command that failed.
#   * Internal calls never `exit` — sub-actions `return` so wrappers like
#     `update` can continue after invoking them (review finding 2026-12-07).
#   * `status` shows NO key material by default (just "present"); the full
#     key is printed only with the explicit --show-key flag — status output
#     tends to get pasted/shared/logged, and a bearer credential shouldn't
#     ride along (decision 2026-12-07).
#   * `status` also lists the models oMLX is currently serving, read from
#     the /v1/models API endpoint (decision 2026-12-07).
#   * Written against herdr 0.9.5 ground truth:
#       - workspace/pane list print JSON
#       - pane IDs are TWO segments (<ws>:p<N>, e.g. w9:p1); tab IDs are
#         three-part (w9:t1) — never conflate
#       - pane run is variadic
#       - server socket: ~/.config/herdr/herdr.sock
#   * oMLX settings persist in ~/.omlx/settings.json — restarts need no flags.
#
# UPDATE MODE:
#   Package upgrades are ADMIN work (Homebrew is machine-wide and owned by
#   the admin account); stack restarts are LLM Service Account work. So `update`:
#     1. Prints the exact admin commands to run in an admin session
#     2. Waits for you to confirm you've run them
#     3. Performs the llm-side sequence: bounce herdr server (new binary),
#        relaunch oMLX in a fresh pane, verify the stack answers
#
#   `update` spans two identities (admin for brew, service user for the
#   stack) and CANNOT be collapsed into one — not even with sudo, which
#   breaks brew (refuses root) and the stack ($HOME paths) simultaneously.
#
# INSTALL
#   chmod 755 ~/bin/infermgr

set -u

# ───────────────────────── constants ─────────────────────────────────────
PORT=8383
KEYFILE="$HOME/.omlx/api.key"
MODELS="$HOME/__MODEL_DIR__"
SOCKET="$HOME/.config/herdr/herdr.sock"
WORKSPACE_LABEL="infer"
STARTUP_MATCH="startup"
TAG="[infermgr]"
SHOW_KEY=0

# ───────────────────────── helpers ───────────────────────────────────────
fail() { echo "$TAG ERROR: $*" >&2; exit 1; }
step() { echo "$TAG $*"; }

check_identity() {
  # NEVER allow root/sudo. See DESIGN NOTES: brew refuses root, $HOME
  # relativity breaks, root-owned files would corrupt the stack, and this
  # file is service-user-writable (sudo-ing it = priv-esc vector).
  if [[ ${EUID:-$(id -u)} -eq 0 ]]; then
    echo "$TAG ERROR: refusing to run as root." >&2
    echo "  The stack (Herdr, oMLX, ~/.omlx) belongs to the unprivileged service" >&2
    echo "  user, and Homebrew refuses to run as root. Run as the service user," >&2
    echo "  WITHOUT sudo. For 'update', the admin part (brew) runs separately" >&2
    echo "  as the admin user — that's by design." >&2
    exit 1
  fi
}

need_key() { [[ -f $KEYFILE ]] || fail "missing $KEYFILE"; }

api_check() { # -> 0 if oMLX answers /v1/models
  curl -s -m 5 "http://127.0.0.1:$PORT/v1/models" \
    -H "Authorization: Bearer $(cat "$KEYFILE")" | grep -q .
}

api_models_json() { # -> prints the raw /v1/models response, or nothing
  [[ -f $KEYFILE ]] || return 1
  curl -s -m 5 "http://127.0.0.1:$PORT/v1/models" \
    -H "Authorization: Bearer $(cat "$KEYFILE")"
}

models_list() { # -> prints served model IDs, one per line (empty if none/unreachable)
  local json
  json=$(api_models_json) || return 1
  [[ -n $json ]] || return 1
  printf '%s' "$json" | python3 -c '
import json,sys
try:
    d=json.loads(sys.stdin.read())
    for m in d.get("data",[]):
        print(m.get("id",""))
except Exception:
    pass' 2>/dev/null
  # sed fallback if python3 yielded nothing but data ids exist
  if ! printf '%s' "$json" | python3 -c 'import json,sys; json.loads(sys.stdin.read())' >/dev/null 2>&1; then
    printf '%s' "$json" | sed -n 's/.*"id": *"\([^"]*\)".*/\1/p'
  fi
}

omlx_running() { lsof -nP -iTCP:$PORT -sTCP:LISTEN >/dev/null 2>&1; }

workspace_id() { # -> prints workspace id for $WORKSPACE_LABEL, or empty
  local json wsid
  json=$(herdr workspace list 2>/dev/null) || return 1
  wsid=$(printf '%s' "$json" | python3 -c '
import json,sys
try:
    d=json.loads(sys.stdin.read())
    for w in d.get("result",{}).get("workspaces",[]):
        if w.get("label")=="'"$WORKSPACE_LABEL"'":
            print(w.get("workspace_id","")); break
except Exception:
    pass' 2>/dev/null)
  if [[ -z ${wsid:-} ]]; then
    wsid=$(printf '%s' "$json" | sed -n \
      "s/.*\"label\":\"$WORKSPACE_LABEL\"[^}]*\"workspace_id\":\"\([^\"]*\)\".*/\1/p")
  fi
  printf '%s' "$wsid"
}

find_pane() { # -> prints pane id of the workspace, or empty
  local wsid pane
  wsid=$(workspace_id) || return 1
  [[ -n $wsid ]] || return 1
  pane=$(herdr pane list --workspace "$wsid" \
         | grep -oE '"pane_id":"[^"]*"' | head -1 | sed 's/.*:"//;s/"//')
  printf '%s' "$pane"
}

herdr_server_up() {
  pgrep -f "herdr server" >/dev/null 2>&1 && [[ -S $SOCKET ]] \
    && herdr status >/dev/null 2>&1
}

# Shared primitive: stop just the oMLX process (graceful Ctrl+C in its pane).
# Returns 0 on confirmed stop; the caller decides how to handle failure.
stop_omlx() {
  local pane _i stopped=0
  pane=$(find_pane)
  if [[ -z $pane ]]; then
    fail "port $PORT busy but no pane found — stop manually: lsof -nP -iTCP:$PORT"
  fi
  step "sending ctrl+c to oMLX pane ($pane)"
  herdr pane send-keys "$pane" ctrl+c \
    || fail "pane send-keys failed for $pane — check key syntax: herdr pane send-keys --help"
  for _i in $(seq 1 20); do
    omlx_running || { stopped=1; break; }
    sleep 1
  done
  [[ $stopped == 1 ]] || fail "oMLX still listening on $PORT after 20s — inspect: herdr pane read $pane --lines 80"
  step "oMLX stopped"
}

# Shared primitive: ensure herdr server is up, polling the socket.
wait_herdr_server() {
  local ready=0 _i
  for _i in $(seq 1 30); do
    if herdr_server_up; then ready=1; break; fi
    sleep 1
  done
  [[ $ready == 1 ]] || fail "herdr server not ready after 30s (socket: $SOCKET). Run 'herdr server' in the foreground to see why."
  step "herdr server ready"
}

# ───────────────────────── actions ───────────────────────────────────────
do_up() {
  need_key
  cd "$HOME" || fail "cannot cd \$HOME"

  # oMLX Server
  if omlx_running; then
    if api_check; then
      step "oMLX already up and answering on port $PORT"
      return 0
    else
      fail "port $PORT busy but API not answering — try: $0 restart"
    fi
  fi

  # 1) Herdr Server
  if ! herdr_server_up; then
    step "starting herdr server (background)"
    mkdir -p "$HOME/.config/herdr"
    nohup herdr server >>"$HOME/.config/herdr/infermgr-server.log" 2>&1 &
  fi
  wait_herdr_server

  # 2) Herdr Workspace
  local wsid
  wsid=$(workspace_id)
  if [[ -z $wsid ]]; then
    step "creating workspace '$WORKSPACE_LABEL'"
    herdr workspace create --label "$WORKSPACE_LABEL" --cwd "$HOME" --no-focus \
      || fail "herdr workspace create failed"
    wsid=$(workspace_id)
  fi
  [[ -n $wsid ]] || fail "could not resolve workspace id for '$WORKSPACE_LABEL'"
  step "workspace: $wsid"

  # 3) Herdr Pane
  local pane
  pane=$(find_pane)
  [[ -n $pane ]] || fail "no pane in workspace $wsid — run: herdr pane list --workspace $wsid"
  step "target pane: $pane"

  # 4) Launch oMLX (variadic pane run — separate tokens)
  local keyval
  keyval=$(cat "$KEYFILE")
  step "starting oMLX in pane"
  herdr pane run "$pane" \
    omlx serve --host 127.0.0.1 --port "$PORT" --model-dir "$MODELS" \
               --memory-guard __MEMORY_GUARD__ --api-key "$keyval" \
    || fail "herdr pane run failed (invalid pane id or command?)"

  # 5) oMLX Health Check
  step "waiting for oMLX startup line (up to 300s)..."
  if herdr pane wait-output "$pane" --match "$STARTUP_MATCH" --timeout 300000; then
    sleep 2
    if api_check; then
      step "oMLX is answering on 127.0.0.1:$PORT"
      return 0
    else
      fail "started but API not answering — inspect: herdr pane read $pane --lines 80"
    fi
  else
    fail "no startup line within 300s — inspect: herdr pane read $pane --lines 80"
  fi
}

do_down() {
  need_key
  cd "$HOME" || fail "cannot cd \$HOME"

  # Stop oMLX first (it lives inside the herdr server; graceful Ctrl+C)
  if omlx_running; then
    stop_omlx
  else
    step "oMLX not running"
  fi

  # Then the herdr server (also ends all panes)
  if herdr_server_up; then
    step "stopping herdr server"
    herdr server stop || fail "herdr server stop failed"
    step "herdr server stopped"
  else
    step "herdr server not running"
  fi
  step "stack is down"
}

do_restart() {
  do_down
  step "restarting..."
  do_up
}

do_status() {
  cd "$HOME" || fail "cannot cd \$HOME"
  echo "$TAG status:"
  if herdr_server_up; then
    echo "  herdr server: RUNNING (pid $(pgrep -f "herdr server" | head -1))"
  else
    echo "  herdr server: down"
  fi
  if omlx_running; then
    if api_check; then
      echo "  oMLX:          RUNNING — API answering on port $PORT"
      # Served models (from /v1/models)
      local models
      models=$(models_list)
      if [[ -n $models ]]; then
        local count
        count=$(printf '%s\n' "$models" | grep -c .)
        echo "  models (${count}):"
        printf '%s\n' "$models" | sed 's/^/    /'
      else
        echo "  models:        none served (add models via the admin dashboard)"
      fi
    else
      echo "  oMLX:          LISTENING but API not answering"
    fi
  else
    echo "  oMLX:          down"
  fi
  local wsid pane
  wsid=$(workspace_id 2>/dev/null)
  pane=$(find_pane 2>/dev/null)
  echo "  workspace:     ${wsid:-none}   pane: ${pane:-none}"
  if [[ -f $KEYFILE ]]; then
    if [[ $SHOW_KEY == 1 ]]; then
      echo "  api key:       $(cat "$KEYFILE")"
    else
      echo "  api key:       present (hidden — use: $0 status --show-key)"
    fi
  else
    echo "  api key:       MISSING"
  fi
}

do_update() {
  need_key
  cd "$HOME" || fail "cannot cd \$HOME"

  cat <<'EOM'
[infermgr] update: package upgrades are Administrator User work (Homebrew is machine-wide).

  ── Administrator User — run these in an admin SSH/console session ──────────────

     brew update && brew upgrade omlx herdr

     (Read the oMLX release notes first. Watch for: flag changes — compare
      'omlx serve --help' on the new binary; the launchd/PTY issue #1814;
      memory-guard behavior changes.)

     NOTE: this script refuses to run under sudo — brew needs the ADMIN
     user (not root), and the stack restart below needs the SERVICE user.
     Two identities, by design.

  ────────────────────────────────────────────────────────────────────────
EOM

  local ans
  while :; do
    read -r -p "[infermgr] Have you run the admin part above? [y/N] " ans
    ans=${ans:-N}
    [[ $ans =~ ^[Yy] ]] && break
    if [[ $ans =~ ^[Qq] ]]; then
      echo "$TAG aborted — run the admin commands, then re-run: $0 update"
      exit 1
    fi
    read -r -p "[infermgr] Waiting for the Administrator User. Press Enter to re-check, or 'q' to abort. " ans
    if [[ $ans =~ ^[Qq] ]]; then
      echo "$TAG aborted — run the admin commands, then re-run: $0 update"
      exit 1
    fi
  done

  step "llm-side refresh starting"

  # 1) Stop Herdr Server: Allow new Herdr binary to take over.
  if herdr_server_up; then
    step "restarting herdr server (layout restores; processes do NOT)"
    herdr server stop || fail "herdr server stop failed"
  fi
  if ! herdr_server_up; then
    step "Starting Herdr Server on the new binary"
    mkdir -p "$HOME/.config/herdr"
    nohup herdr server >>"$HOME/.config/herdr/infermgr-server.log" 2>&1 &
  fi
  wait_herdr_server

  # 2) Stop oMLX Server: Allow new oMLX binary to take over.
  if omlx_running; then
    step "oMLX still running — stopping it."
    stop_omlx
  fi

  # 3) Start the Stack using the new binaries, with Health Check
  step "relaunching oMLX on the new binary"
  do_up

  # 4) Show Version Banners
  local pane
  pane=$(find_pane)
  if [[ -n $pane ]]; then
    step "pane output tail (verify the new version banner):"
    herdr pane read "$pane" --source recent-unwrapped --lines 15 | sed 's/^/    /'
  fi
  step "update complete"
}

usage() {
  cat <<'EOF'
  infermgr — Inference Manager (oMLX + Herdr Stack)

Usage: infermgr <command> [options]

Commands (leading -- accepted on all):
  up | --up            Start services (Herdr Server + oMLX Herdr Pane);
  down | --down        Stop managed services (oMLX first, then Herdr)
  restart | --restart  Restart the full stack
  status | --status    Show running state, including served models
                       option: --show-key   print the API key value
                       (by default the key is NEVER displayed — status output
                        tends to get pasted/shared/logged; opt in explicitly)
  update | --update    Full refresh: prints admin brew commands, then performs
                       the service user functions: herdr bounce + oMLX relaunch + verify.
                       NEVER run this (or any command) with sudo — the script
                       refuses root; brew needs the admin user, not root.
  help                 This message
EOF
}

# ───────────────────────── dispatch ─────────────────────────────────────
check_identity

cmd="${1:-help}"
cmd="${cmd#--}"           # accept both '--up' and 'up'

# Second argument (options). Currently only status recognizes --show-key.
opt="${2:-}"
opt="${opt#--}"
if [[ $cmd == status && $opt == show-key ]]; then
  SHOW_KEY=1
elif [[ -n $opt ]]; then
  echo "$TAG ignoring unknown option '--$opt' for command '$cmd'" >&2
fi

case "$cmd" in
  up)      do_up ;;
  down)    do_down ;;
  restart) do_restart ;;
  status)  do_status ;;
  update)  do_update ;;
  help|-h) usage ;;
  *)       usage; exit 1 ;;
esac
EOS
  # Substitute deployment-config placeholders (the heredoc cannot see
  # setup.sh variables; infermgr must stay self-contained once deployed)
  sudo sed -i '' -e "s|__MODEL_DIR__|$MODEL_DIR|" -e "s|__MEMORY_GUARD__|$MEMORY_GUARD|" \
    "/Users/$LLM_USER/bin/infermgr"
  sudo chown "$LLM_USER" "/Users/$LLM_USER/bin/infermgr"
  sudo chmod 755 "/Users/$LLM_USER/bin/infermgr"
  ok "Wrote /Users/$LLM_USER/bin/infermgr (Inference Manager: up | down | restart | status | update)"
  warn "Health Check matches the string 'startup' — tighten it to your oMLX build's"
  warn "exact startup line once you see it in the pane (avoids false positives)."

  if [[ $(ask_yn "Start herdr + oMLX as '$LLM_USER' now?" "yes") == 0 ]]; then
    say "Attempting detached start via sudo -u ..."
    # The log must be opened INSIDE the sudo -u boundary; otherwise the
    # admin shell creates a ROOT-owned first-start.log in the service
    # user's .omlx dir, and every later llm-side redirect into it fails
    # with EACCES (observed 2026-12-08).
    sudo -u "$LLM_USER" -H bash -c \
      'nohup setsid ~/bin/infermgr up >> ~/.omlx/first-start.log 2>&1 < /dev/null &' \
      || warn "Detached start did not spawn cleanly"
    disown
    sleep 25
    if sudo -u "$LLM_USER" -H bash -c \
      "cd \"\$HOME\" && curl -s -m 5 http://127.0.0.1:${PORT_OMLX}/v1/models -H \"Authorization: Bearer \$(cat ~/.omlx/api.key)\" | head -c 200" \
      | grep -q .; then
      ok "oMLX is answering on 127.0.0.1:${PORT_OMLX} (log: /Users/$LLM_USER/.omlx/first-start.log)"
    else
      warn "API not answering yet — check the start log:"
      warn "--- last 20 lines of first-start.log (read as the service user) ---"
    sudo -u "$LLM_USER" -H bash -c 'tail -n 20 ~/.omlx/first-start.log' 2>/dev/null || true
    warn "--------------------------------------------------------------"
      warn "or attach interactively:  ssh -t ${LLM_USER}@${LOCAL_IP} herdr"
    fi
    warn "If this start didn't survive your admin logout, the canonical path is simply:"
    warn "  ssh ${LLM_USER}@${LOCAL_IP} '~/bin/infermgr up'   (then log out; it survives)"
  else
    say "Start anytime with:  ssh ${LLM_USER}@${LOCAL_IP} '~/bin/infermgr up'"
  fi

  say "Inference Manager commands (as the service user):"
  say "  ~/bin/infermgr up        start (idempotent)      | status   view state+models"
  say "  ~/bin/infermgr down      stop                    | update   full refresh flow"
  say "  ~/bin/infermgr restart   bounce the stack        | help     usage"
  say "Day-to-day access from the desktop:"
  say "  interactive :  ssh -t ${LLM_USER}@${LOCAL_IP} herdr"
  say "  API tunnel  :  ssh -L ${PORT_OMLX}:127.0.0.1:${PORT_OMLX} ${LLM_USER}@${LOCAL_IP}"
  pause_here
}

# ───────────────── phase 5: wired-limit daemon (optional) ─────────────────
phase_wired_limit() {
  phase "Phase 5: GPU Wired Memory Limit (optional)"

  # Derive the default from the ACTUAL machine — macOS caps GPU wired memory
  # at ~75% of RAM out of the box; a boot-time daemon can raise it (default: WIRED_LIMIT_PCT%).
  # Read physical RAM at runtime instead of assuming a configuration.
  local ram_gb default_gb gb mb
  ram_gb=$(( $(sysctl -n hw.memsize) / 1024 / 1024 / 1024 ))
  default_gb=$(( ram_gb * WIRED_LIMIT_PCT / 100 ))
  say "This machine has ${ram_gb} GB of RAM."
  say "macOS lets the GPU wire roughly 75% of that by default (~$(( ram_gb * 75 / 100 )) GB)."
  say "A boot-time daemon can raise the ceiling (recommended default: ${default_gb} GB, ~${WIRED_LIMIT_PCT}%)."
  if [[ $(ask_yn "Install a boot-time LaunchDaemon raising it?" "no") == 0 ]]; then
    gb=$(ask "GPU wired limit in GB" "$default_gb")
    mb=$(( gb * 1024 ))
    if sudo tee /Library/LaunchDaemons/local.wiredlimit.plist >/dev/null <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>Label</key><string>local.wiredlimit</string>
  <key>ProgramArguments</key><array>
    <string>/usr/sbin/sysctl</string>
    <string>iogpu.wired_limit_mb=${mb}</string>
  </array>
  <key>RunAtLoad</key><true/>
</dict></plist>
EOF
    then
      sudo launchctl load /Library/LaunchDaemons/local.wiredlimit.plist 2>/dev/null
      ok "Wired limit daemon installed (${gb} GB / ${mb} MB)"
      warn "Watch memory_pressure and swap during the first big load."
    fi
  else
    ok "Skipped — per-session: sudo sysctl iogpu.wired_limit_mb=<value> (BEFORE starting oMLX)"
  fi
}

# ───────────────── phase 6: pf firewall ───────────────────────────────────
phase_pf() {
  phase "Phase 6: pf Firewall — Default Deny, Explicit Allow"

  say "Plan:"
  say "  * block ALL inbound on $EXT_IF"
  say "  * allow SSH (22/tcp) only from: $ADMIN_IPS"
  say "  * allow ICMP echo (ping) from those IPs"
  say "  * outbound allowed (stateful)"
  echo

  [[ $(ask_yn "Continue with these rules?" "yes") == 0 ]] || { warn "pf skipped; re-run later."; return 0; }

  local anchor="/etc/pf.anchors/$PF_ANCHOR_NAME"
  sudo mkdir -p /etc/pf.anchors
  sudo cp "$anchor" "${anchor}.bak" 2>/dev/null || true
  sudo tee "$anchor" >/dev/null <<EOF
# Managed by setup.sh — edit admin IPs here
ext_if = "$EXT_IF"
table <admin> persist { $ADMIN_IPS }
set skip on lo0
block in all
pass out all keep state
pass in on \$ext_if proto tcp from <admin> to (\$ext_if) port 22
pass in on \$ext_if inet proto icmp from <admin> icmp-type echoreq
EOF
  ok "Wrote $anchor"

  sudo cp /etc/pf.conf /etc/pf.conf.pre-studio 2>/dev/null || true
  if ! sudo grep -q "$PF_ANCHOR_NAME" /etc/pf.conf; then
    printf '\nanchor "%s"\nload anchor "%s" from "/etc/pf.anchors/%s"\n' \
      "$PF_ANCHOR_NAME" "$PF_ANCHOR_NAME" "$PF_ANCHOR_NAME" \
      | sudo tee -a /etc/pf.conf >/dev/null
    ok "Hooked anchor into /etc/pf.conf (backup: pf.conf.pre-studio)"
  else
    ok "pf.conf already references the anchor"
  fi

  if ! sudo pfctl -nf /etc/pf.conf; then
    sudo cp /etc/pf.conf.pre-studio /etc/pf.conf 2>/dev/null
    die "pf syntax check FAILED — reverted pf.conf, nothing was applied."
  fi
  ok "pf rules parse cleanly"

  echo
  say "${YLW}READ FIRST:${RST}"
  say "1. Answer everything BEFORE pf turns on. The moment pf enables, an"
  say "   SSH-hosted setup session freezes/drops (established connections"
  say "   cannot create state under the new ruleset — known pf behavior)."
  say "2. A 5-minute auto-disable watchdog arms before pf turns on."
  say "3. If the SSH test works, cancel the watchdog from ANY fresh admin"
  say "   session or the console: sudo pkill -f 'sleep 300'"
  pause_here

  # All decisions happen BEFORE pf turns on: once pf enables, an SSH-hosted
  # session freezes/drops (established connections cannot create state; only
  # fresh SYNs match the pass rule) — observed 2026-12-08. After enable, the
  # watchdog must be cancelable out-of-band from any fresh admin session.
  local want_boot_daemon=0
  [[ $(ask_yn "Install LaunchDaemon so pf re-enables at boot?" "yes") == 0 ]] && want_boot_daemon=1

  [[ $(ask_yn "Arm watchdog and enable pf now?" "yes") == 0 ]] || { warn "pf left untouched."; return 0; }

  if [[ $want_boot_daemon == 1 ]]; then
    sudo tee /Library/LaunchDaemons/local.pf.plist >/dev/null <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>Label</key><string>local.pf</string>
  <key>ProgramArguments</key><array>
    <string>/sbin/pfctl</string><string>-f</string><string>/etc/pf.conf</string><string>-e</string>
  </array>
  <key>RunAtLoad</key><true/>
</dict></plist>
EOF
    sudo launchctl load /Library/LaunchDaemons/local.pf.plist 2>/dev/null
    ok "pf boot daemon installed"
    warn "If the SSH test below FAILS, remove it before rebooting:"
    warn "  sudo launchctl unload /Library/LaunchDaemons/local.pf.plist && sudo rm /Library/LaunchDaemons/local.pf.plist"
  fi

  sudo sh -c 'sleep 300 && pfctl -d >/dev/null 2>&1' &
  local wd_pid=$!
  ok "Watchdog armed (PID $wd_pid): pf auto-disables in 300s."

  sudo pfctl -f /etc/pf.conf && sudo pfctl -E
  ok "pf ENABLED. Active rules:"
  sudo pfctl -sr | sed 's/^/  /'

  say ""
  say "${YLW}EXPECT THIS SESSION TO DROP if you are running setup over SSH.${RST}"
  say "That is normal pf behavior, not a failure. Keep reading from a fresh"
  say "terminal. TEST NOW from the desktop (${ADMIN_IPS%%,*} ...):"
  say "  ssh ${LLM_USER}@${LOCAL_IP} 'echo alive'"
  say ""
  say "If the test WORKS, cancel the watchdog from any admin session or the"
  say "console (this session may already be gone):"
  say "  sudo pkill -f 'sleep 300'"
  say "If the test FAILS, do nothing — pf disables itself within 5 minutes."

  # Opportunistic in-session confirm: only reachable if the session survived
  # (e.g. setup run from the console). The out-of-band path above is the
  # primary one for SSH-hosted runs.
  if [[ $(ask_yn "Session still alive? Did the SSH test WORK? Cancel the watchdog?" "no") == 0 ]]; then
    sudo kill "$wd_pid" 2>/dev/null && ok "Watchdog canceled — pf stays enabled."
  else
    say "Watchdog left running — pf will disable itself within 5 minutes."
    say "Fix Client IPs in $anchor and re-run this phase."
  fi

  say "Client IPs later:  temp: sudo pfctl -t admin -T add <ip> | permanent: edit $anchor + sudo pfctl -f /etc/pf.conf"
  pause_here
}

# ────────────────────────────── main ─────────────────────────────────────
main() {
  clear 2>/dev/null || true
  printf '%smacOS Inference Server Setup — llm service account + oMLX + herdr + hardened SSH + pf%s\n\n' "$BOLD" "$RST"
  say "Run this ONCE as Administrator User via SSH. Re-runnable."
  echo

  HARDEN_SSHD=1
  preflight
  phase_llm_user
  phase_lockdown
  phase_software
  phase_service_home
  phase_wired_limit
  phase_pf

  phase "Done"
  say "Verification checklist:"
  echo "   1. ssh ${LLM_USER}@${LOCAL_IP}              — key login works?"
  echo "   2. Password SSH attempt                    — refused?"
  echo "   3. Remote Login allow list                 — '${LLM_USER}' admitted, admin removed when ready"
  echo "   4. 'Full disk access for remote users'    — OFF?"
  echo "   5. ~/bin/infermgr status (as $LLM_USER)   — stack up? models served?"
  echo "   6. Non-admin device on LAN                 — SSH times out?"
  echo "   7. REBOOT TEST: pf re-enables, then:  ssh ${LLM_USER}@${LOCAL_IP} '~/bin/infermgr up'"
  echo
  say "Client ~/.ssh/config convenience:"
  echo "   Host <HOSTNAME>"
  echo "     HostName ${LOCAL_IP:-<studio-ip>}"
  echo "     User ${LLM_USER}"
  echo "     IdentityFile ~/.ssh/<your-private-key-file>"
  echo "     IdentitiesOnly yes"
  echo "     LocalForward ${PORT_OMLX} 127.0.0.1:${PORT_OMLX}"
  echo
  ok "Complete. Remember: keep the pf anchor handy — /etc/pf.anchors/$PF_ANCHOR_NAME"
}

main "$@"
