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
        HERMES_DASHBOARD="$TARGET" "$BIN"
    fi
    sleep 1
  done
  echo "Dashboard not ready at $TARGET; launchd will retry." >&2
  exit 1
fi

LOG="$BRIDGE_DIR/bridge.log"; : > "$LOG"; chmod 600 "$LOG" 2>/dev/null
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

# Find the REAL dashboard — exclude our own supervisor, whose script text also
# contains 'hermes_cli.main dashboard' and would otherwise self-match.
dashboard_pid() {
  local p
  for p in $(pgrep -f 'hermes_cli.main dashboard'); do
    ps -o command= -p "$p" 2>/dev/null | grep -q 'hermes-bridge-supervisor' && continue
    echo "$p"; return 0
  done
  return 1
}

current_port() {
  local dpid; dpid="$(dashboard_pid)"; [ -n "$dpid" ] || return 1
  local p
  for p in $(lsof -nP -p "$dpid" -iTCP -sTCP:LISTEN 2>/dev/null | grep -oE '127\.0\.0\.1:[0-9]+' | cut -d: -f2 | sort -u); do
    if curl -s -m2 "http://127.0.0.1:$p/api/status" 2>/dev/null | grep -q '"version"'; then
      echo "$p"; return 0
    fi
  done
  return 1
}

current_token() {
  # 1) Prefer our own inherited env: when the AGENT (running inside the dashboard
  #    process) invokes this skill, the token is already in the environment — no
  #    cross-process read needed.
  [ -n "${HERMES_DASHBOARD_SESSION_TOKEN:-}" ] && { printf '%s' "$HERMES_DASHBOARD_SESSION_TOKEN"; return 0; }
  local dpid; dpid="$(dashboard_pid)"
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
  local port="${1:-${PORT:-}}"
  [ -n "$port" ] && curl -s -m3 "http://127.0.0.1:$port/" 2>/dev/null \
    | grep -o 'window.__HERMES_SESSION_TOKEN__="[^"]*"' | head -1 \
    | sed 's/.*="//; s/"$//'
}

start_bridge() {
  local port="$1" token="$2"
  pkill -x hermes-bridge 2>/dev/null; sleep 1
  env HERMES_DASHBOARD="127.0.0.1:$port" HERMES_SESSION_TOKEN="$token" nohup "$BIN" > "$LOG" 2>&1 &
}

PORT="$(current_port)" || {
  echo "✗ Hermes dashboard not running."
  echo "  Open Hermes Desktop, OR (no Desktop?) run:  hermes dashboard"
  exit 1
}
TOKEN="$(current_token "$PORT")"
echo "→ dashboard at 127.0.0.1:$PORT  (token ${TOKEN:0:6}...)"
start_bridge "$PORT" "$TOKEN"

# Wait for the bridge to come up (readiness marker carries NO secret — the
# pairing code is never written to the log).
for _ in $(seq 1 20); do grep -q 'HERMES BRIDGE READY' "$LOG" 2>/dev/null && break; sleep 1; done
if grep -q 'HERMES BRIDGE READY' "$LOG" 2>/dev/null; then
  echo "✓ bridge running → 127.0.0.1:$PORT"
  echo "✓ pairing window open — QR: $QR_PNG"
  open_qr
else
  echo "✗ bridge failed to start — see $LOG"; cat "$LOG"; exit 1
fi

# Supervisor (forked to background): follow the dashboard port across Hermes
# Desktop restarts. Start it ONLY if one isn't already running — the agent's
# sandbox can block `pkill`, so we must NOT rely on killing old ones; instead
# never spawn a duplicate. Duplicates pile up and fight over the bridge, churning
# the pairing code (every restart = new code → the scanned QR goes stale →
# "ERR unauthorized"). A single long-lived supervisor adapts to port changes itself.
# Serialise the check-and-spawn so two concurrent run-bridge invocations can't
# both see "no supervisor" and each spawn one (the TOCTOU both reviewers flagged).
lock_acquire "$BRIDGE_DIR/supervisor"
if pgrep -f 'hermes-bridge-supervisor' >/dev/null 2>&1; then
  echo "→ supervisor already running (reused — not spawning a duplicate)"
else
(
  exec -a hermes-bridge-supervisor bash -c '
    PORT="'"$PORT"'"; ROOT="'"$ROOT"'"; BIN="'"$BIN"'"; LOG="'"$LOG"'"
    dashboard_pid() { local p; for p in $(pgrep -f "hermes_cli.main dashboard"); do ps -o command= -p "$p" 2>/dev/null | grep -q "hermes-bridge-supervisor" && continue; echo "$p"; return 0; done; return 1; }
    current_port() { local d p; d="$(dashboard_pid)"; [ -n "$d" ] || return 1; for p in $(lsof -nP -p "$d" -iTCP -sTCP:LISTEN 2>/dev/null | grep -oE "127\.0\.0\.1:[0-9]+" | cut -d: -f2 | sort -u); do curl -s -m2 "http://127.0.0.1:$p/api/status" 2>/dev/null | grep -q "\"version\"" && { echo "$p"; return 0; }; done; return 1; }
    current_token() { [ -n "${HERMES_DASHBOARD_SESSION_TOKEN:-}" ] && { printf "%s" "$HERMES_DASHBOARD_SESSION_TOKEN"; return 0; }; local d; d="$(dashboard_pid)"; ps eww "$d" 2>/dev/null | tr " " "\n" | grep "^HERMES_DASHBOARD_SESSION_TOKEN=" | cut -d= -f2; }
    while true; do
      sleep 15
      np="$(current_port)" || continue
      if [ "$np" != "$PORT" ] || ! pgrep -x hermes-bridge >/dev/null; then
        PORT="$np"; tok="$(current_token)"
        pkill -x hermes-bridge 2>/dev/null; sleep 1
        env HERMES_DASHBOARD="127.0.0.1:$PORT" HERMES_SESSION_TOKEN="$tok" nohup "$BIN" >> "$LOG" 2>&1 &
        echo "⟳ $(date +%H:%M:%S) dashboard moved → $PORT, bridge restarted" >> "$LOG"
      fi
    done
  '
) >/dev/null 2>&1 &
disown 2>/dev/null || true
echo "→ supervisor running (auto-follows dashboard port)"
fi
lock_release "$BRIDGE_DIR/supervisor"
