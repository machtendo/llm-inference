#!/bin/bash
#
# infermgr — Inference Manager for a headless Mac Studio appliance.
#
# Manages the oMLX + herdr inference stack as the 'llm' service user.
#
# USAGE
#   infermgr up          (or --up)       Start services: herdr server + oMLX pane
#   infermgr down        (or --down)     Stop managed services (oMLX, then herdr server)
#   infermgr restart     (or --restart)  Restart the stack (down, then up)
#   infermgr status      (or --status)   Show what's running (bonus, free)
#   infermgr status --show-key           Status, printing the API key value
#   infermgr update      (or --update)   Full refresh sequence (see UPDATE MODE below)
#   infermgr help                        Usage
#
# DESIGN NOTES
#   * Runs entirely as the unprivileged service user. No sudo, ever.
#     HARD RULE: do NOT run this script with sudo/as root —
#       - Homebrew refuses to run as root (the admin part would fail anyway)
#       - $HOME-relative paths would point at /var/root, not the service
#         user's home (wrong key file, wrong herdr socket)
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
# UPDATE MODE (the README's "full refresh sequence"):
#   Package upgrades are ADMIN work (Homebrew is machine-wide and owned by
#   the admin account); stack restarts are LLM work. So `update`:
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
#   (replace ~/bin/omlx-up with this; keep omlx-up as a thin alias if desired:
#    alias omlx-up='~/bin/infermgr up')

set -u

# ───────────────────────── constants ─────────────────────────────────────
PORT=8383
KEYFILE="$HOME/.omlx/api.key"
MODELS="$HOME/.omlx/models"
SOCKET="$HOME/.config/herdr/herdr.sock"
WORKSPACE_LABEL="infer"
STARTUP_MATCH="startup"          # tighten to "Started server process" for precision
TAG="[infermgr]"
SHOW_KEY=0                      # set by --show-key on the status command

# ───────────────────────── helpers ───────────────────────────────────────
fail() { echo "$TAG ERROR: $*" >&2; exit 1; }
step() { echo "$TAG $*"; }

check_identity() {
  # NEVER allow root/sudo. See DESIGN NOTES: brew refuses root, $HOME
  # relativity breaks, root-owned files would corrupt the stack, and this
  # file is service-user-writable (sudo-ing it = priv-esc vector).
  if [[ ${EUID:-$(id -u)} -eq 0 ]]; then
    echo "$TAG ERROR: refusing to run as root." >&2
    echo "  The stack (herdr, oMLX, ~/.omlx) belongs to the unprivileged service" >&2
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

  # Idempotent: stack already healthy?
  if omlx_running; then
    if api_check; then
      step "oMLX already up and answering on port $PORT"
      return 0
    else
      fail "port $PORT busy but API not answering — try: $0 restart"
    fi
  fi

  # 1) herdr server
  if ! herdr_server_up; then
    step "starting herdr server (background)"
    nohup herdr server >>"$HOME/.config/herdr/omlx-up-server.log" 2>&1 &
  fi
  wait_herdr_server

  # 2) workspace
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

  # 3) pane
  local pane
  pane=$(find_pane)
  [[ -n $pane ]] || fail "no pane in workspace $wsid — run: herdr pane list --workspace $wsid"
  step "target pane: $pane"

  # 4) launch oMLX (variadic pane run — separate tokens)
  local keyval
  keyval=$(cat "$KEYFILE")
  step "starting oMLX in pane"
  herdr pane run "$pane" \
    omlx serve --host 127.0.0.1 --port "$PORT" --model-dir "$MODELS" \
               --memory-guard balanced --api-key "$keyval" \
    || fail "herdr pane run failed (invalid pane id or command?)"

  # 5) healthcheck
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
[infermgr] update: package upgrades are ADMIN work (Homebrew is machine-wide).

  ── ADMIN PART — run these in an admin SSH/console session ──────────────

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
    read -r -p "[infermgr] Waiting for the admin part. Press Enter to re-check, or 'q' to abort. " ans
    if [[ $ans =~ ^[Qq] ]]; then
      echo "$TAG aborted — run the admin commands, then re-run: $0 update"
      exit 1
    fi
  done

  step "llm-side refresh starting"

  # 1) bounce herdr server so the new herdr binary takes over
  if herdr_server_up; then
    step "restarting herdr server (layout restores; processes do NOT)"
    herdr server stop || fail "herdr server stop failed"
  fi
  if ! herdr_server_up; then
    step "starting herdr server on the new binary"
    nohup herdr server >>"$HOME/.config/herdr/omlx-up-server.log" 2>&1 &
  fi
  wait_herdr_server

  # 2) oMLX: stop the old-binary process if it somehow survived the server bounce
  if omlx_running; then
    step "oMLX still running (old binary) — stopping it"
    stop_omlx
  fi

  # 3) bring the stack up on the new binaries (includes healthcheck)
  step "relaunching oMLX on the new binary"
  do_up

  # 4) show the version banners so you can eyeball that the upgrade took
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
infermgr — Inference Manager (oMLX + herdr, as the service user)

Usage: infermgr <command> [options]

Commands (leading -- accepted on all):
  up | --up            Start services (herdr server + oMLX pane); idempotent
  down | --down        Stop managed services (oMLX first, then herdr server)
  restart | --restart  Restart the stack
  status | --status    Show running state, incl. served models
                       option: --show-key   print the API key value
                       (by default the key is NEVER displayed — status output
                        tends to get pasted/shared/logged; opt in explicitly)
  update | --update    Full refresh: prints admin brew commands, then performs
                       the llm-side herdr bounce + oMLX relaunch + verify.
                       NEVER run this (or any command) with sudo — the script
                       refuses root; brew needs the admin user, not root.
  help                 This message
EOF
}

# ───────────────────────── dispatch ─────────────────────────────────────
main() {
  check_identity

  local cmd="${1:-help}"
  cmd="${cmd#--}"           # accept both '--up' and 'up'

  # Second argument (options). Currently only status recognizes --show-key.
  local opt="${2:-}"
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
}

main "$@"
