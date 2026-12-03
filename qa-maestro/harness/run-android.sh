#!/usr/bin/env bash
# Starts a disposable Seira server (fake engine, no keys), pairs the app on the running emulator twice through its
# own code form (client scope, then admin + client), and runs each scenario's Maestro flow for that pairing.
# A client flow passes when the behaviour it describes shows on screen; an admin flow is the comparison.
#
# Env: QA_DIR (this qa-maestro folder), SERVER_DIR (a seira-bot/seira checkout with dependencies installed),
#      APK, OUT (evidence folder), SCENARIOS (space separated), APP_ID, BOT_NAME (optional).
set -uo pipefail

: "${QA_DIR:?}" "${SERVER_DIR:?}" "${APK:?}" "${OUT:?}" "${SCENARIOS:?}"
APP_ID="${APP_ID:-bot.seira.companion}"
BOT_NAME="${BOT_NAME:-Fixture Starter}"
FLOWS="$QA_DIR/flows"
PAIR_FLOW="$QA_DIR/harness/pair-android.yaml"
mkdir -p "$OUT/server" "$OUT/runs"
RESULTS="$OUT/results.tsv"
printf 'scope\tscenario\tresult\tnote\n' > "$RESULTS"
failures=0

log() { printf '[qa] %s\n' "$*"; }
result() { printf '%s\t%s\t%s\t%s\n' "$1" "$2" "$3" "${4:-}" >> "$RESULTS"; }

if [ ! -f "$APK" ]; then
  APK="$(find "$(dirname "$APK")" -maxdepth 1 -name '*.apk' | head -n 1)"
  [ -n "$APK" ] || { echo "::error::no debug APK was built"; exit 1; }
fi

# --- Server ---------------------------------------------------------------------------------------------------------
( cd "$SERVER_DIR" && exec node --experimental-strip-types scripts/control-seira.ts launch ) \
  > "$OUT/server/launch.json" 2> "$OUT/server/launch.err" &
SERVER_PID=$!
stop_server() {
  kill -TERM "$SERVER_PID" 2>/dev/null
  wait "$SERVER_PID" 2>/dev/null
  local log_path
  log_path="$(jq -r '.logPath // empty' "$OUT/server/launch.json" 2>/dev/null)"
  [ -n "$log_path" ] && [ -f "$log_path" ] && cp "$log_path" "$OUT/server/server.log"
}
trap stop_server EXIT

URL=""
for _ in $(seq 1 90); do
  URL="$(jq -r 'select(.ok == true) | .url' "$OUT/server/launch.json" 2>/dev/null || true)"
  [ -n "$URL" ] && break
  if ! kill -0 "$SERVER_PID" 2>/dev/null; then
    echo "::error::the server exited before it was ready"; cat "$OUT/server/launch.err"; exit 1
  fi
  sleep 2
done
[ -n "$URL" ] || { echo "::error::the server was not ready after 180 s"; cat "$OUT/server/launch.err"; exit 1; }
PORT="${URL##*:}"
# The emulator reaches the runner's loopback at 10.0.2.2; the app accepts plain HTTP to a private IP literal.
ADDRESS="10.0.2.2:$PORT"
log "server ready on port $PORT"
curl -sf -H "origin: $URL" "$URL/api/bots" | jq '[.bots[] | {id, name}]' > "$OUT/server/bots.json" || true

# Loopback without a session is the owner on a headless server, so it may open a pairing with any scopes.
mint_code() {
  curl -sf -X POST "$URL/api/auth/pairing" -H 'content-type: application/json' -H "origin: $URL" \
    --data "{\"scopes\":$1,\"label\":\"QA $2\",\"ttlMs\":600000}" | jq -r '.code // empty'
}

# Every session id on the server, as a JSON array. Fails when the list cannot be read.
session_ids() {
  local body
  body="$(curl -sf -H "origin: $URL" "$URL/api/auth/sessions")" || return 1
  jq -ce '[.sessions[].id]' <<< "$body"
}

# The one session whose id is not in the JSON array $1: the session a pairing just opened. The app may rename it,
# and a paired app session is an ordinary session (not a token), so only the id tells it apart. Prints
# {id, label, scopes, createdAt}; fails with a message on stderr when there is no new session or more than one.
new_session_since() {
  local before="$1" body fresh count
  body="$(curl -sf -H "origin: $URL" "$URL/api/auth/sessions")" \
    || { echo "could not read /api/auth/sessions after pairing" >&2; return 1; }
  fresh="$(jq -c --argjson before "$before" \
    '[.sessions[] | select(.id as $id | $before | index($id) | not) | {id, label, scopes, createdAt}]' <<< "$body")" \
    || { echo "could not parse /api/auth/sessions after pairing" >&2; return 1; }
  count="$(jq 'length' <<< "$fresh")"
  if [ "$count" != 1 ]; then
    echo "expected exactly one new session after pairing, found $count: $fresh" >&2
    return 1
  fi
  jq -c '.[0]' <<< "$fresh"
}

# --- Device ---------------------------------------------------------------------------------------------------------
adb install -r "$APK" > "$OUT/install.log" 2>&1 || { echo "::error::adb install failed"; cat "$OUT/install.log"; exit 1; }

maestro test --help > "$OUT/maestro-help.txt" 2>&1 || true
MAESTRO_OUT_FLAGS=()
grep -q -- '--test-output-dir' "$OUT/maestro-help.txt" && MAESTRO_OUT_FLAGS+=(--test-output-dir)
grep -q -- '--debug-output' "$OUT/maestro-help.txt" && MAESTRO_OUT_FLAGS+=(--debug-output)

# Runs one flow with a screen recording and the device log beside it. Returns Maestro's exit code.
run_flow() {
  local scope="$1" name="$2" file="$3"; shift 3
  local dir="$OUT/runs/$scope/$name"
  mkdir -p "$dir"
  local flags=()
  for flag in "${MAESTRO_OUT_FLAGS[@]}"; do
    case "$flag" in
      --test-output-dir) flags+=(--test-output-dir "$dir") ;;
      --debug-output) flags+=(--debug-output "$dir/debug") ;;
    esac
  done
  adb logcat -c 2>/dev/null || true
  adb shell rm -f /sdcard/qa-screen.mp4 >/dev/null 2>&1
  adb shell screenrecord --bit-rate 4000000 --time-limit 180 /sdcard/qa-screen.mp4 >/dev/null 2>&1 &
  local recorder=$!
  ( cd "$dir" && maestro test --format junit --output "$dir/report.xml" "${flags[@]}" \
      -e APP_ID="$APP_ID" -e SCOPE="$scope" "$@" "$file" ) > "$dir/maestro.log" 2>&1
  local code=$?
  adb shell pkill -INT screenrecord >/dev/null 2>&1 || true
  wait "$recorder" 2>/dev/null
  sleep 2
  adb pull /sdcard/qa-screen.mp4 "$dir/screen.mp4" >/dev/null 2>&1 || true
  adb logcat -d -v threadtime > "$dir/logcat.txt" 2>/dev/null || true
  return "$code"
}

run_scope() {
  local scope="$1" scopes_json="$2"
  log "pairing a $scope session"
  mkdir -p "$OUT/runs/$scope/pair"
  # Read again for each scope, so the admin pairing (after the client one) sees only its own session as new.
  local before
  if ! before="$(session_ids)"; then
    result "$scope" pair FAIL "could not list sessions before pairing"; failures=$((failures + 1))
    for scenario in $SCENARIOS; do result "$scope" "$scenario" SKIP "not paired"; done
    return
  fi
  echo "$before" > "$OUT/runs/$scope/pair/sessions-before.json"
  local code
  code="$(mint_code "$scopes_json" "$scope")"
  if [ -z "$code" ]; then
    result "$scope" pair FAIL "the server gave no pairing code"; failures=$((failures + 1)); return
  fi
  if ! run_flow "$scope" pair "$PAIR_FLOW" -e SERVER_ADDRESS="$ADDRESS" -e PAIR_CODE="$code"; then
    result "$scope" pair FAIL "pairing flow failed; see runs/$scope/pair"
    failures=$((failures + 1))
    for scenario in $SCENARIOS; do result "$scope" "$scenario" SKIP "not paired"; done
    return
  fi
  local session
  if ! session="$(new_session_since "$before" 2> "$OUT/runs/$scope/pair/session.err")"; then
    result "$scope" pair FAIL "$(cat "$OUT/runs/$scope/pair/session.err")"; failures=$((failures + 1))
    for scenario in $SCENARIOS; do result "$scope" "$scenario" SKIP "not paired"; done
    return
  fi
  echo "$session" > "$OUT/runs/$scope/pair/session.json"
  local want
  want="$(jq -c 'sort' <<< "$scopes_json")"
  if [ "$(jq -c '.scopes | sort' <<< "$session")" != "$want" ]; then
    result "$scope" pair FAIL "server session scopes $session, wanted $want"; failures=$((failures + 1))
    for scenario in $SCENARIOS; do result "$scope" "$scenario" SKIP "wrong scopes"; done
    return
  fi
  result "$scope" pair PASS "server session scopes $(jq -c .scopes <<< "$session")"

  for scenario in $SCENARIOS; do
    local flow="$FLOWS/$scenario-$scope.yaml"
    if [ ! -f "$flow" ]; then result "$scope" "$scenario" SKIP "no flow $scenario-$scope.yaml"; continue; fi
    log "running $scenario ($scope)"
    if run_flow "$scope" "$scenario" "$flow" -e BOT_NAME="$BOT_NAME"; then
      result "$scope" "$scenario" PASS
    else
      result "$scope" "$scenario" FAIL "see runs/$scope/$scenario"; failures=$((failures + 1))
    fi
  done
}

run_scope client '["client"]'
run_scope admin '["admin","client"]'

# --- Summary --------------------------------------------------------------------------------------------------------
{
  echo "### Results"
  echo
  echo "| Session | Scenario | Result | Note |"
  echo "| --- | --- | --- | --- |"
  tail -n +2 "$RESULTS" | while IFS=$'\t' read -r scope scenario res note; do
    echo "| $scope | $scenario | $res | $note |"
  done
  echo
  echo "A client flow that passes shows the behaviour it describes. Evidence is in the qa-android artifact."
} > "$OUT/summary.md"
cat "$OUT/summary.md"
[ -n "${GITHUB_STEP_SUMMARY:-}" ] && cat "$OUT/summary.md" >> "$GITHUB_STEP_SUMMARY"
exit $(( failures > 0 ? 1 : 0 ))
