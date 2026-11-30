#!/usr/bin/env bash
# Run hermes-bridge against the local Hermes dashboard, and KEEP it pointed at
# the right port — the Hermes Desktop dashboard picks a new port on every
# restart, so we supervise and re-launch the bridge when the port moves. The
# bridge has a persistent key (stable NodeId), so the phone reconnects with no
# re-scan.
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BIN="$ROOT/target/release/hermes-bridge"
# Keep logs + QR in the owner-only bridge dir, NOT world-readable /tmp.
BRIDGE_DIR="$HOME/.hermes-bridge"
mkdir -p "$BRIDGE_DIR"; chmod 700 "$BRIDGE_DIR" 2>/dev/null || true

# Device-management subcommands (1vN allowlist):
#   approve <code>  — confirm a pending phone by the code shown on its screen
#   list            — show paired devices (NodeId prefixes)
#   revoke <id|all> — remove a paired device (by NodeId prefix) or wipe all
# The bridge wrote `<fingerprint> <NodeId>` lines to pending when a phone PAIRed;
# `approve` maps the operator-typed code back to its NodeId. This human
# confirmation defeats a first-scanner — you only type the code on YOUR phone.
PENDING="$BRIDGE_DIR/pending"; ALLOWED="$BRIDGE_DIR/allowed"

# Cross-process lock — same mkdir-mutex on <file>.lock that the Rust bridge uses
# (FileLock), so a concurrent PAIR (Rust add_pending) and an approve/revoke can't
# clobber each other's read-modify-write. Portable (macOS has no flock(1)); steals
# a stale lock after 5s in case a holder crashed.
_mtime() { stat -f %m "$1" 2>/dev/null || stat -c %Y "$1" 2>/dev/null || echo 0; }
lock_acquire() {
  local d="$1.lock" i=0
  while ! mkdir "$d" 2>/dev/null; do
    [ "$(( $(date +%s) - $(_mtime "$d") ))" -gt 5 ] && { rmdir "$d" 2>/dev/null; continue; }
    i=$((i+1)); [ "$i" -gt 200 ] && break; sleep 0.01
  done
}
lock_release() { rmdir "$1.lock" 2>/dev/null || true; }

case "${1:-}" in
  approve)
    CODE="$(printf '%s' "${2:-}" | tr -d '[:space:]-' | tr '[:lower:]' '[:upper:]')"
    [ -n "$CODE" ] || { echo "usage: run-bridge.sh approve <code>"; exit 1; }
    lock_acquire "$PENDING"
    N="$(awk -v c="$CODE" 'toupper($1)==c' "$PENDING" 2>/dev/null | wc -l | tr -d ' ')"
    if [ "$N" = "0" ]; then
      lock_release "$PENDING"
      echo "✗ no pending device with code $CODE — has the phone scanned yet? (code may have expired)"; exit 1
    elif [ "$N" != "1" ]; then
      lock_release "$PENDING"
      echo "✗ $N devices share code $CODE — possible attack. Re-show the QR and re-pair instead of approving."; exit 1
    fi
    NODE="$(awk -v c="$CODE" 'toupper($1)==c {print $2; exit}' "$PENDING")"
    lock_acquire "$ALLOWED"
    touch "$ALLOWED"; chmod 600 "$ALLOWED" 2>/dev/null
    grep -qxF "$NODE" "$ALLOWED" 2>/dev/null || echo "$NODE" >> "$ALLOWED"
    lock_release "$ALLOWED"
    awk -v c="$CODE" 'toupper($1)!=c' "$PENDING" > "$PENDING.tmp" 2>/dev/null && mv "$PENDING.tmp" "$PENDING"
    lock_release "$PENDING"
    echo "✓ approved device (code $CODE) — your phone will connect on its next retry."
    exit 0 ;;
  list)
    if [ ! -s "$ALLOWED" ]; then echo "(no paired devices)"; exit 0; fi
    echo "paired devices:"; n=0
    while IFS= read -r id; do [ -n "$id" ] || continue; n=$((n+1)); echo "  $n. ${id:0:16}..."; done < "$ALLOWED"
    exit 0 ;;
  revoke)
    ARG="${2:-}"; [ -n "$ARG" ] || { echo "usage: run-bridge.sh revoke <nodeid-prefix|all>"; exit 1; }
    lock_acquire "$ALLOWED"
    if [ "$ARG" = "all" ]; then
      : > "$ALLOWED"; chmod 600 "$ALLOWED" 2>/dev/null; lock_release "$ALLOWED"
      echo "✓ revoked all devices."; exit 0
    fi
    # Fixed-string PREFIX match (index==1), NOT regex — so '.' etc. can't over-match.
    if awk -v a="$ARG" 'index($0,a)==1{f=1} END{exit !f}' "$ALLOWED" 2>/dev/null; then
      awk -v a="$ARG" 'index($0,a)!=1' "$ALLOWED" > "$ALLOWED.tmp" 2>/dev/null || true
      mv "$ALLOWED.tmp" "$ALLOWED"; chmod 600 "$ALLOWED" 2>/dev/null
      lock_release "$ALLOWED"
      echo "✓ revoked device(s) matching $ARG."
    else
      lock_release "$ALLOWED"
      echo "✗ no device matching $ARG (use 'list' to see prefixes)."
    fi
    exit 0 ;;
esac

# launchd owns the process lifetime in this mode. Do not fork the legacy
# supervisor, kill another bridge, truncate its logs, or inherit a stale token.
# The bridge scrapes the live dashboard on every phone handshake instead.
if [ "${1:-}" = "--launchd" ]; then
  TARGET="${2:-127.0.0.1:9119}"
  if [[ ! "$TARGET" =~ ^127\.0\.0\.1:[0-9]+$ ]]; then
    echo "--launchd requires a loopback target: 127.0.0.1:<port>" >&2
    exit 1
  fi
  [ -x "$BIN" ] || { echo "Build the release binary before loading launchd." >&2; exit 1; }
  # Exit on timeout so launchd can retry; do not build or start a dashboard here.
  for ((attempt=0; attempt<20; attempt++)); do
    if curl --fail --silent --max-time 2 "http://$TARGET/api/status" >/dev/null; then
      exec env -u HERMES_SESSION_TOKEN -u HERMES_DASHBOARD_SESSION_TOKEN \
        HERMES_DASHBOARD="$TARGET" HERMES_BRIDGE_LOG=launchd "$BIN"
    fi
    sleep 1
  done
  echo "Dashboard not ready at $TARGET; launchd will retry." >&2
  exit 1
fi

LOG="$BRIDGE_DIR/bridge.log"
LEGACY_PID_FILE="$BRIDGE_DIR/legacy.pid"
QR_PNG="$BRIDGE_DIR/qr.png"

OPEN_QR=0
for a in "$@"; do [ "$a" = "--open" ] && OPEN_QR=1; done

open_qr() {
  [ "$OPEN_QR" = "1" ] && [ -f "$QR_PNG" ] || return 0
  if command -v open >/dev/null 2>&1; then open "$QR_PNG"
  elif command -v xdg-open >/dev/null 2>&1; then xdg-open "$QR_PNG"
  fi
}

if [ ! -x "$BIN" ]; then
  echo "building hermes-bridge..."
  ( cd "$ROOT" && cargo build --release )
fi

# Probe only loopback listeners belonging to a dashboard process. Multiple
# profiles can have a dashboard process, including ones without a listener.
current_port() {
  local pid port
  for pid in $(pgrep -f 'hermes_cli[.]main dashboard|(^|/)hermes dashboard'); do
    for port in $(lsof -nP -a -p "$pid" -iTCP -sTCP:LISTEN 2>/dev/null \
                   | grep -oE '127\.0\.0\.1:[0-9]+' | cut -d: -f2 | sort -u); do
      if curl -fsS -m2 "http://127.0.0.1:$port/api/status" 2>/dev/null | grep -q '"version"'; then
        DASHBOARD_PID="$pid"
        PORT="$port"
        return 0
      fi
    done
  done
  return 1
}

current_token() {
  # 1) Prefer our own inherited env: when the AGENT (running inside the dashboard
  #    process) invokes this skill, the token is already in the environment — no
  #    cross-process read needed.
  [ -n "${HERMES_DASHBOARD_SESSION_TOKEN:-}" ] && { printf '%s' "$HERMES_DASHBOARD_SESSION_TOKEN"; return 0; }
  local dpid="$DASHBOARD_PID"
  # 2) Read it out of the dashboard process env.
  if [ -n "$dpid" ]; then
    local t; t="$(ps eww "$dpid" 2>/dev/null | tr ' ' '\n' | grep '^HERMES_DASHBOARD_SESSION_TOKEN=' | cut -d= -f2)"
    [ -n "$t" ] && { printf '%s' "$t"; return 0; }
  fi
  # 3) The agent's shell sandbox often BLOCKS `ps eww` from reading another
  #    process's env, which silently yields an empty token — the device then
  #    pairs ✓ but gets token=none and the ws is dropped ("network connection
  #    lost"). Fall back to scraping the same token the dashboard injects into
  #    its served index.html.
  local port="$PORT"
  [ -n "$port" ] && curl -s -m3 "http://127.0.0.1:$port/" 2>/dev/null \
    | grep -o 'window.__HERMES_SESSION_TOKEN__="[^"]*"' | head -1 \
    | sed 's/.*="//; s/"$//'
}

# The singleton lock reports the running instance's PID. The legacy launcher
# may signal only the bridge it started in this HOME, never a foreground service.
active_bridge_pid() {
  local pid command
  { read -r pid < "$BRIDGE_DIR/bridge.lock"; } 2>/dev/null || return 1
  [[ "$pid" =~ ^[1-9][0-9]*$ ]] || return 1
  command="$(ps -p "$pid" -o comm= 2>/dev/null)" || return 1
  [[ "$command" == */hermes-bridge || "$command" == hermes-bridge ]] || return 1
  printf '%s\n' "$pid"
}

legacy_bridge_pid() {
  local pid owner command
  { read -r owner < "$LEGACY_PID_FILE"; } 2>/dev/null || return 1
  pid="$(active_bridge_pid)" || return 1
  [ "$owner" = "$pid" ] || return 1
  if [ -d "/proc/$pid" ]; then
    command="$(readlink "/proc/$pid/exe" 2>/dev/null)" || return 1
  else
    command="$(ps -p "$pid" -o comm= 2>/dev/null)" || return 1
  fi
  [ "$command" = "$BIN" ] || return 1
  printf '%s\n' "$pid"
}

start_bridge() {
  local port="$PORT" pid owner attempt token=""
  # The independent dashboard injects its current token. Only Desktop needs a
  # token supplied by the launcher when it serves no index.
  if ! curl --fail --silent --max-time 3 "http://127.0.0.1:$port/" \
      | grep 'window.__HERMES_SESSION_TOKEN__="' >/dev/null; then
    token="$(current_token)"
  fi
  lock_acquire "$BRIDGE_DIR/legacy-start"
  if pid="$(active_bridge_pid)"; then
    owner="$(legacy_bridge_pid)" || owner=""
    if [ "$owner" != "$pid" ]; then
      lock_release "$BRIDGE_DIR/legacy-start"
      echo "A bridge is already running outside this launcher. Use its pairing QR or manage it through its service." >&2
      return 1
    fi
    if ! kill "$pid" 2>/dev/null; then
      lock_release "$BRIDGE_DIR/legacy-start"
      return 1
    fi
    for ((attempt=0; attempt<20; attempt++)); do
      kill -0 "$pid" 2>/dev/null || break
      sleep 0.1
    done
  fi
  env HERMES_DASHBOARD="127.0.0.1:$port" HERMES_SESSION_TOKEN="$token" HERMES_BRIDGE_LOG=legacy \
    nohup "$BIN" >/dev/null 2>&1 &
  STARTED_PID=$!
  (umask 077; printf '%s\n' "$STARTED_PID" > "$LEGACY_PID_FILE")
  lock_release "$BRIDGE_DIR/legacy-start"
}

if [ "${1:-}" = "--supervise" ]; then
  LAST_PORT="$2"
  trap 'exit 0' TERM INT
  while true; do
    sleep 15
    current_port || continue
    if [ "$PORT" != "$LAST_PORT" ] || ! legacy_bridge_pid >/dev/null; then
      if start_bridge; then
        LAST_PORT="$PORT"
      fi
    fi
  done
fi

current_port || {
  echo "✗ Hermes dashboard not running."
  echo "  Open Hermes Desktop, OR (no Desktop?) run:  hermes dashboard"
  exit 1
}

echo "→ dashboard at 127.0.0.1:$PORT"
start_bridge || exit 1

# Readiness from this exact process, even when old generations are retained.
READY="HERMES BRIDGE READY ================ pid=$STARTED_PID"
for _ in $(seq 1 20); do
  grep -qFx "================ $READY" "$LOG" 2>/dev/null && break
  kill -0 "$STARTED_PID" 2>/dev/null || break
  sleep 1
done
if grep -qFx "================ $READY" "$LOG" 2>/dev/null; then
  echo "✓ bridge running → 127.0.0.1:$PORT"
  echo "✓ pairing window open — QR: $QR_PNG"
  open_qr
else
  echo "✗ bridge failed to start — see $LOG" >&2
  exit 1
fi

# A per-HOME supervisor PID avoids process-name collisions across installs.
SUPERVISOR_PID_FILE="$BRIDGE_DIR/supervisor.pid"
lock_acquire "$BRIDGE_DIR/supervisor"
if { read -r PID < "$SUPERVISOR_PID_FILE"; } 2>/dev/null &&
   [[ "$PID" =~ ^[1-9][0-9]*$ ]] &&
   [[ "$(ps -p "$PID" -o command= 2>/dev/null)" == *"$ROOT/scripts/run-bridge.sh --supervise "* ]]; then
  echo "→ supervisor already running"
else
  nohup bash "$ROOT/scripts/run-bridge.sh" --supervise "$PORT" >/dev/null 2>&1 &
  (umask 077; printf '%s\n' "$!" > "$SUPERVISOR_PID_FILE")
  disown 2>/dev/null || true
  echo "→ supervisor running (auto-follows dashboard port)"
fi
lock_release "$BRIDGE_DIR/supervisor"
