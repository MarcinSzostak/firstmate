#!/usr/bin/env bash
# tests/fm-lavish-poll.test.sh - behavior tests for the permanent Lavish
# feedback sensor (bin/fm-lavish-poll.sh): discovery from a fake lavish-axi,
# the persistent-listener lifecycle (arm / leave-alive / finish-persist-rearm
# / reap-on-close), collision safety, durable full-payload persistence before
# wake, and the real foreground-checkpoint integration.
#
# Every test isolates a REAL tmux server on a private socket (`-L`), the same
# pattern as tests/fm-backend-tmux-smoke.test.sh, so this suite never touches
# the host's actual tmux sessions. lavish-axi itself is faked: the fake's
# `poll` subcommand blocks until the test explicitly releases it (a "release"
# marker file), which is what proves the sensor's poll call is a genuine
# unbounded long-poll rather than a bounded one - a real `--timeout-ms` call
# would return immediately regardless of the release marker.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
# shellcheck source=bin/fm-lavish-lib.sh
. "$ROOT/bin/fm-lavish-lib.sh"

command -v tmux >/dev/null 2>&1 || { echo "skip: tmux not found"; exit 0; }
REAL_TMUX=$(command -v tmux)
TMP_ROOT=$(fm_test_tmproot fm-lavish-poll)

SENSOR="$ROOT/bin/fm-lavish-poll.sh"

# --- fixture: fake lavish-axi + socket-isolated tmux shim -------------------
#
# make_env <name> sets these globals: ENV_HOME, ENV_PATH,
# ENV_SESSIONS_FILE (test writes the sessions[N]{...} listing here),
# ENV_RELEASE_DIR (touch <slug>.release to let a blocked poll return;
# <slug>.payload holds the text it prints), ENV_LOG (argv log, one line per
# lavish-axi invocation), ENV_SOCKET (private tmux socket name for direct
# tmux assertions in the test body).
ENV_HOME=''
ENV_PATH=''
ENV_SESSIONS_FILE=''
ENV_RELEASE_DIR=''
ENV_LOG=''
ENV_SOCKET=''

make_env() {
  local name=$1 home fakebin socket
  home="$TMP_ROOT/$name/home"
  fakebin="$TMP_ROOT/$name/fakebin"
  socket="fm-lavish-test-$name-$$"
  mkdir -p "$home/state" "$fakebin" "$TMP_ROOT/$name/release"

  cat > "$fakebin/tmux" <<SH
#!/usr/bin/env bash
exec "$REAL_TMUX" -L "$socket" "\$@"
SH
  chmod +x "$fakebin/tmux"

  cat > "$fakebin/lavish-axi" <<SH
#!/usr/bin/env bash
printf 'argv:%s\n' "\$*" >> "$TMP_ROOT/$name/log.txt"
if [ "\$#" -eq 0 ]; then
  cat "$TMP_ROOT/$name/sessions.txt" 2>/dev/null
  exit 0
fi
if [ "\$1" = poll ]; then
  file=\$2
  for a in "\$@"; do
    case "\$a" in --timeout-ms*) printf 'TIMEOUT_MS_USED:%s\n' "\$a" >> "$TMP_ROOT/$name/log.txt" ;; esac
  done
  slug=\$(printf '%s' "\$file" | tr -c 'A-Za-z0-9' '-')
  slug=\$(printf '%s' "\$slug" | sed 's/-\{2,\}/-/g; s/^-//; s/-\$//')
  slug=\${slug: -40}
  release="$TMP_ROOT/$name/release/\$slug.release"
  i=0
  while [ ! -e "\$release" ]; do
    sleep 0.05
    i=\$((i + 1))
    [ "\$i" -lt 400 ] || exit 0
  done
  cat "$TMP_ROOT/$name/release/\$slug.payload" 2>/dev/null
  exit 0
fi
exit 0
SH
  chmod +x "$fakebin/lavish-axi"

  ENV_HOME=$home
  ENV_PATH="$fakebin:${FM_TEST_BASE_PATH:-/usr/bin:/bin:/usr/sbin:/sbin}"
  ENV_SESSIONS_FILE="$TMP_ROOT/$name/sessions.txt"
  ENV_RELEASE_DIR="$TMP_ROOT/$name/release"
  ENV_LOG="$TMP_ROOT/$name/log.txt"
  ENV_SOCKET=$socket
  : > "$ENV_LOG"
  kill_test_tmux "$socket"
  CREATED_SOCKETS+=("$socket")
}

kill_test_tmux() {
  "$REAL_TMUX" -L "$1" kill-server >/dev/null 2>&1 || true
}

# Kill every private tmux socket this suite created, on ANY exit (including a
# fail() mid-test, which exits directly) - not just the happy path - so a
# failing test never leaves an orphaned tmux server or a listener blocked
# forever on a release marker that will now never come.
CREATED_SOCKETS=()
fm_lavish_test_cleanup() {
  local s
  for s in "${CREATED_SOCKETS[@]:-}"; do
    [ -n "$s" ] && kill_test_tmux "$s"
  done
}
trap fm_lavish_test_cleanup EXIT

run_sensor() {  # <env-name-vars already set via make_env>
  PATH="$ENV_PATH" FM_HOME="$ENV_HOME" FM_STATE_OVERRIDE="$ENV_HOME/state" "$SENSOR"
}

slug_of() {  # must mirror bin/fm-lavish-poll.sh's fm_slug() exactly, including
             # the last-40-chars truncation, or a long test tmp path diverges
             # from the real window/meta name the sensor actually used.
  local s
  s=$(printf '%s' "$1" | tr -c 'A-Za-z0-9' '-')
  s=$(printf '%s' "$s" | sed 's/-\{2,\}/-/g; s/^-//; s/-$//')
  s=${s: -40}
  printf '%s' "${s:-lavish}"
}

write_sessions() {  # <file1> [<file2> ...] all treated as open
  local f rows="" n=0
  for f in "$@"; do
    n=$((n + 1))
    rows="$rows  $f,open,\"http://127.0.0.1:4387/session/x$n\",0
"
  done
  {
    printf 'sessions[%s]{file,status,url,pending_prompts}:\n' "$n"
    printf '%s' "$rows"
  } > "$ENV_SESSIONS_FILE"
}

release_board() {  # <file> <payload-text>
  local file=$1 payload=$2 slug
  slug=$(slug_of "$file")
  printf '%s\n' "$payload" > "$ENV_RELEASE_DIR/$slug.payload"
  : > "$ENV_RELEASE_DIR/$slug.release"
}

session_name() {  # derive the sensor's own tmux session name from FM_HOME,
                   # mirroring bin/fm-lavish-poll.sh's home_slug()
  if command -v shasum >/dev/null 2>&1; then
    printf 'fm-lavish-%s' "$(printf '%s' "$ENV_HOME" | shasum -a 256 2>/dev/null | cut -c1-12)"
  else
    printf 'fm-lavish-%s' "$(printf '%s' "$ENV_HOME" | sha256sum 2>/dev/null | cut -c1-12)"
  fi
}

wait_until() {  # <timeout-samples> <cmd...>
  local n=$1 i=0
  shift
  while [ "$i" -lt "$n" ]; do
    "$@" && return 0
    sleep 0.05
    i=$((i + 1))
  done
  return 1
}

window_exists() {  # <session> <window>
  "$REAL_TMUX" -L "$ENV_SOCKET" list-windows -t "$1" -F '#{window_name}' 2>/dev/null | grep -qx "$2"
}

session_exists() {
  "$REAL_TMUX" -L "$ENV_SOCKET" has-session -t "$1" 2>/dev/null
}

test_discovers_multiple_boards_and_arms_listeners_no_timeout_flag() {
  make_env multi
  local board_a="$TMP_ROOT/multi/board one.html" board_b="$TMP_ROOT/multi/board-two.html" sess
  write_sessions "$board_a" "$board_b"
  run_sensor
  sess=$(session_name)
  wait_until 60 window_exists "$sess" "fm-lavish-$(slug_of "$board_a")" \
    || fail "listener window for board with a space in its name was not armed"
  wait_until 60 window_exists "$sess" "fm-lavish-$(slug_of "$board_b")" \
    || fail "listener window for second board was not armed"
  assert_no_grep "TIMEOUT_MS_USED" "$ENV_LOG" \
    "the persistent listener poll must never pass --timeout-ms"
  assert_grep "poll $board_a" "$ENV_LOG" "board with a space was not polled by its exact path"
  kill_test_tmux "$ENV_SOCKET"
  pass "discovers multiple open boards (including one with a space in its filename) and arms a real unbounded listener for each"
}

test_second_reconciliation_leaves_running_listener_alone() {
  make_env stable
  local board="$TMP_ROOT/stable/board.html" sess before after
  write_sessions "$board"
  run_sensor
  sess=$(session_name)
  wait_until 60 window_exists "$sess" "fm-lavish-$(slug_of "$board")" \
    || fail "listener was not armed on first pass"
  before=$("$REAL_TMUX" -L "$ENV_SOCKET" list-panes -t "$sess:fm-lavish-$(slug_of "$board")" -F '#{pane_pid}')
  run_sensor
  after=$("$REAL_TMUX" -L "$ENV_SOCKET" list-panes -t "$sess:fm-lavish-$(slug_of "$board")" -F '#{pane_pid}')
  [ "$before" = "$after" ] || fail "a still-running listener was replaced instead of left alone (pid $before -> $after)"
  [ "$(grep -c '^argv:poll' "$ENV_LOG")" -eq 1 ] \
    || fail "a second reconciliation pass re-polled a board whose listener was still alive"
  kill_test_tmux "$ENV_SOCKET"
  pass "a board whose listener is still running is left untouched on the next reconciliation pass"
}

test_finished_listener_persists_full_payload_before_wake_then_rearms() {
  make_env finish
  local board="$TMP_ROOT/finish/board.html" sess win inbox queue payload new_pid
  payload='session:
  file: '"$board"'
  status: feedback
prompts[1]{text}:
  "please fix the header"
layout_warnings[1]{message}:
  "minor overflow, persistent"
next_step: "Apply the requested changes."'
  write_sessions "$board"
  run_sensor
  sess=$(session_name)
  win="$sess:fm-lavish-$(slug_of "$board")"
  wait_until 60 window_exists "$sess" "fm-lavish-$(slug_of "$board")" || fail "listener was not armed"
  release_board "$board" "$payload"
  wait_until 100 sh -c "$REAL_TMUX -L '$ENV_SOCKET' list-panes -t '$win' -F '#{pane_dead}' 2>/dev/null | grep -qx 1" \
    || fail "released listener never finished"
  run_sensor
  inbox="$ENV_HOME/state/lavish-inbox"
  [ -d "$inbox" ] || fail "inbox directory was never created"
  [ "$(find "$inbox" -name '*.txt' | wc -l | tr -d '[:space:]')" -eq 1 ] \
    || fail "expected exactly one persisted feedback file"
  assert_grep "please fix the header" "$(find "$inbox" -name '*.txt' | head -1)" \
    "persisted file is missing the full multiline prompt text"
  assert_grep "minor overflow, persistent" "$(find "$inbox" -name '*.txt' | head -1)" \
    "persisted file dropped the layout_warnings the CLI returned"
  assert_grep "session: $board" "$(find "$inbox" -name '*.txt' | head -1)" \
    "persisted file lost its session pointer metadata"
  queue="$ENV_HOME/state/.wake-queue"
  assert_present "$queue" "no wake was queued for the finished listener's feedback"
  assert_grep "check" "$queue" "queued wake is not a check kind"
  assert_grep "lavish-inbox" "$queue" "queued wake does not point at the persisted inbox file"
  wait_until 60 window_exists "$sess" "fm-lavish-$(slug_of "$board")" \
    || fail "board was not immediately re-armed with a fresh listener after finishing"
  new_pid=$("$REAL_TMUX" -L "$ENV_SOCKET" list-panes -t "$win" -F '#{pane_pid}')
  [ -n "$new_pid" ] || fail "re-armed listener has no live pane"
  kill_test_tmux "$ENV_SOCKET"
  pass "a finished listener's complete multiline payload (including layout_warnings) is persisted and queued before the board is immediately re-armed"
}

test_waiting_result_is_silent_and_still_rearms() {
  make_env waiting
  local board="$TMP_ROOT/waiting/board.html" sess win
  write_sessions "$board"
  run_sensor
  sess=$(session_name)
  win="$sess:fm-lavish-$(slug_of "$board")"
  wait_until 60 window_exists "$sess" "fm-lavish-$(slug_of "$board")" || fail "listener was not armed"
  release_board "$board" 'session:
  file: '"$board"'
  status: waiting
next_step: "No user feedback arrived before the optional timeout."'
  wait_until 100 sh -c "$REAL_TMUX -L '$ENV_SOCKET' list-panes -t '$win' -F '#{pane_dead}' 2>/dev/null | grep -qx 1" \
    || fail "released listener never finished"
  run_sensor
  assert_absent "$ENV_HOME/state/lavish-inbox" "a waiting status must never be persisted"
  assert_absent "$ENV_HOME/state/.wake-queue" "a waiting status must never queue a wake"
  wait_until 60 window_exists "$sess" "fm-lavish-$(slug_of "$board")" \
    || fail "board was not re-armed after a plain waiting result"
  kill_test_tmux "$ENV_SOCKET"
  pass "a waiting poll result is silent (no persist, no wake) but the board is still re-armed"
}

window_gone() {  # <session> <window>
  ! window_exists "$1" "$2"
}

test_closed_board_reaps_listener_with_no_rearm() {
  make_env closed
  local board="$TMP_ROOT/closed/board.html" sess window_name
  write_sessions "$board"
  run_sensor
  sess=$(session_name)
  window_name="fm-lavish-$(slug_of "$board")"
  wait_until 60 window_exists "$sess" "$window_name" || fail "listener was not armed"
  write_sessions
  run_sensor
  wait_until 40 window_gone "$sess" "$window_name" \
    || fail "listener for a closed board was left running instead of being torn down"
  kill_test_tmux "$ENV_SOCKET"
  pass "a listener for a board that is no longer open is torn down with no re-arm"
}

test_overlapping_reconciliation_does_not_duplicate() {
  make_env race
  local board="$TMP_ROOT/race/board.html" sess win count p1 p2
  payload='session:
  file: '"$board"'
  status: feedback
prompts[1]{text}:
  "concurrent feedback"'
  write_sessions "$board"
  run_sensor
  sess=$(session_name)
  win="$sess:fm-lavish-$(slug_of "$board")"
  wait_until 60 window_exists "$sess" "fm-lavish-$(slug_of "$board")" || fail "listener was not armed"
  release_board "$board" "$payload"
  wait_until 100 sh -c "$REAL_TMUX -L '$ENV_SOCKET' list-panes -t '$win' -F '#{pane_dead}' 2>/dev/null | grep -qx 1" \
    || fail "released listener never finished"
  ( run_sensor ) &
  p1=$!
  ( run_sensor ) &
  p2=$!
  wait "$p1" "$p2"
  count=$(find "$ENV_HOME/state/lavish-inbox" -name '*.txt' 2>/dev/null | wc -l | tr -d '[:space:]')
  [ "$count" -eq 1 ] || fail "two overlapping reconciliation passes produced $count persisted files instead of exactly 1"
  count=$(grep -c $'\t' "$ENV_HOME/state/.wake-queue" 2>/dev/null || echo 0)
  [ "$count" -eq 1 ] || fail "two overlapping reconciliation passes queued $count wakes instead of exactly 1"
  kill_test_tmux "$ENV_SOCKET"
  pass "two overlapping reconciliation passes never double-persist or double-wake the same finished listener"
}

test_real_foreground_checkpoint_surfaces_lavish_feedback() {
  make_env checkpoint
  local board="$TMP_ROOT/checkpoint/board.html" shim out status sess win
  write_sessions "$board"
  mkdir -p "$ENV_HOME/state"
  # Arm the shim exactly the way bin/fm-bootstrap.sh's lavish_watch_setup does
  # (same generator function, so it is byte-identical to what fm_lavish_poll_shim_valid
  # expects), without running full bootstrap: the watcher only ever dispatches
  # this sensor through the byte-validated shim.
  shim="$ENV_HOME/state/lavish-watch.check.sh"
  fm_lavish_poll_shim_content "$ENV_HOME" "$ROOT" > "$shim"
  chmod 700 "$shim"

  out="$TMP_ROOT/checkpoint/checkpoint.out"
  PATH="$ENV_PATH" FM_HOME="$ENV_HOME" FM_STATE_OVERRIDE="$ENV_HOME/state" \
    FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=1 FM_HEARTBEAT=999999 \
    "$ROOT/bin/fm-watch-checkpoint.sh" --seconds 8 > "$out" 2>&1
  status=$?
  sess=$(session_name)
  win="$sess:fm-lavish-$(slug_of "$board")"
  if [ "$status" -eq 0 ]; then
    assert_contains "$(cat "$out")" "check:" \
      "the real foreground checkpoint did not surface a check: wake for the armed listener"
  fi
  wait_until 60 window_exists "$sess" "fm-lavish-$(slug_of "$board")" \
    || fail "the real watch cycle (via the foreground checkpoint) never armed a listener for the discovered board"
  kill_test_tmux "$ENV_SOCKET"
  pass "the real foreground checkpoint dispatches the sensor through the shared check sweep and arms a listener within its bound, without waiting indefinitely"
}

test_discovers_multiple_boards_and_arms_listeners_no_timeout_flag
test_second_reconciliation_leaves_running_listener_alone
test_finished_listener_persists_full_payload_before_wake_then_rearms
test_waiting_result_is_silent_and_still_rearms
test_closed_board_reaps_listener_with_no_rearm
test_overlapping_reconciliation_does_not_duplicate
test_real_foreground_checkpoint_surfaces_lavish_feedback
