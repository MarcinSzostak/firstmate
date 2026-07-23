#!/usr/bin/env bash
# tests/fm-lavish-poll.test.sh - behavior tests for the permanent Lavish
# feedback sensor (bin/fm-lavish-poll.sh): discovery from a fake lavish-axi,
# the dead-poll detection condition (pending_prompts > 0 and no live poll
# process, via a fake `ps`), owning-task resolution from worktree=, the
# wake-once-per-episode marker lifecycle, and the real foreground-checkpoint
# integration. The sensor must NEVER call `lavish-axi poll` - every test
# asserts that directly from the fake's invocation log.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
# shellcheck source=bin/fm-lavish-lib.sh
. "$ROOT/bin/fm-lavish-lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-lavish-poll)
SENSOR="$ROOT/bin/fm-lavish-poll.sh"

# --- fixture: fake lavish-axi + fake ps --------------------------------------
#
# make_env <name> sets: ENV_HOME, ENV_PATH, ENV_PS_BIN (pass as
# FM_LAVISH_PS_BIN, never shadowed onto plain "ps" - see below),
# ENV_SESSIONS_FILE (test writes the sessions[N]{...} listing here, one row
# per board with its pending_prompts), ENV_PS_FILE (test writes fake
# `ps -eww -o args=` output lines here to simulate which processes, if any,
# are live), ENV_LOG (argv log, one line per lavish-axi invocation - used to
# assert `poll` is never called).
ENV_HOME=''
ENV_PATH=''
ENV_PS_BIN=''
ENV_SESSIONS_FILE=''
ENV_PS_FILE=''
ENV_LOG=''

make_env() {
  local name=$1 home fakebin
  home="$TMP_ROOT/$name/home"
  fakebin="$TMP_ROOT/$name/fakebin"
  mkdir -p "$home/state" "$fakebin"

  cat > "$fakebin/lavish-axi" <<SH
#!/usr/bin/env bash
printf 'argv:%s\n' "\$*" >> "$TMP_ROOT/$name/log.txt"
if [ "\$#" -eq 0 ]; then
  cat "$TMP_ROOT/$name/sessions.txt" 2>/dev/null
  exit 0
fi
exit 0
SH
  chmod +x "$fakebin/lavish-axi"

  # A dedicated fake-ps binary, referenced ONLY via FM_LAVISH_PS_BIN (never
  # shadowed onto PATH as plain "ps"): fm-watch.sh's own run_check_capture
  # uses the REAL system ps internally (`ps -o pgid= -p <pid>`) to track its
  # child's process group, and a PATH-wide ps fake that ignores its
  # arguments would corrupt that bookkeeping and get the check killed.
  : > "$TMP_ROOT/$name/ps.txt"
  cat > "$fakebin/fake-ps" <<SH
#!/usr/bin/env bash
printf 'PID TTY TIME CMD\n'
cat "$TMP_ROOT/$name/ps.txt" 2>/dev/null
exit 0
SH
  chmod +x "$fakebin/fake-ps"

  ENV_HOME=$home
  ENV_PATH="$fakebin:${FM_TEST_BASE_PATH:-/usr/bin:/bin:/usr/sbin:/sbin}"
  ENV_PS_BIN="$fakebin/fake-ps"
  ENV_SESSIONS_FILE="$TMP_ROOT/$name/sessions.txt"
  ENV_PS_FILE="$TMP_ROOT/$name/ps.txt"
  ENV_LOG="$TMP_ROOT/$name/log.txt"
  : > "$ENV_LOG"
}

run_sensor() {
  PATH="$ENV_PATH" FM_HOME="$ENV_HOME" FM_STATE_OVERRIDE="$ENV_HOME/state" \
    FM_LAVISH_PS_BIN="$ENV_PS_BIN" "$SENSOR"
}

write_sessions() {  # <file>:<pending> [<file>:<pending> ...] all open
  local spec f pending rows="" n=0
  for spec in "$@"; do
    f=${spec%:*}
    pending=${spec##*:}
    n=$((n + 1))
    rows="$rows  $f,open,\"http://127.0.0.1:4387/session/x$n\",$pending
"
  done
  {
    printf 'sessions[%s]{file,status,url,pending_prompts}:\n' "$n"
    printf '%s' "$rows"
  } > "$ENV_SESSIONS_FILE"
}

set_live_poller() {  # <file> - fake ps reports one process polling <file>
  printf '4242 ?? 0:00 lavish-axi poll %s\n' "$1" > "$ENV_PS_FILE"
}

clear_live_pollers() {
  : > "$ENV_PS_FILE"
}

slug_of() {  # must mirror bin/fm-lavish-poll.sh's fm_slug() exactly
  local s
  s=$(printf '%s' "$1" | tr -c 'A-Za-z0-9' '-')
  s=$(printf '%s' "$s" | sed 's/-\{2,\}/-/g; s/^-//; s/-$//')
  s=${s: -40}
  printf '%s' "${s:-lavish}"
}

alert_marker() {  # <file>
  printf '%s/state/lavish-alerts/%s.alert' "$ENV_HOME" "$(slug_of "$1")"
}

test_dead_poll_with_pending_wakes_once_with_task_owner() {
  make_env owner
  local worktree="$TMP_ROOT/owner/worktree" board queue
  mkdir -p "$worktree/inner"
  board="$worktree/inner/board.html"
  printf 'worktree=%s\n' "$worktree" > "$ENV_HOME/state/task-abc.meta"
  write_sessions "$board:2"
  clear_live_pollers
  run_sensor
  assert_no_grep 'argv:poll' "$ENV_LOG" "the sensor must never call lavish-axi poll"
  assert_present "$(alert_marker "$board")" "no alert marker was written for a dead poll with pending feedback"
  queue="$ENV_HOME/state/.wake-queue"
  assert_present "$queue" "no wake was queued for the dead poll"
  assert_grep "$(printf '\tcheck\t')" "$queue" "queued wake is not a check kind"
  assert_grep "$board" "$queue" "queued wake does not name the board"
  assert_grep "task-abc" "$queue" "queued wake did not resolve the owning task from worktree="
  assert_grep "2 pending" "$queue" "queued wake dropped the pending feedback count"
  pass "a board with pending feedback and no live poller wakes once, naming its owning task, without ever polling"
}

test_no_pending_feedback_is_silent() {
  make_env quiet
  local board="$TMP_ROOT/quiet/board.html"
  write_sessions "$board:0"
  clear_live_pollers
  run_sensor
  assert_absent "$(alert_marker "$board")" "a board with zero pending feedback must never raise an alert"
  assert_absent "$ENV_HOME/state/.wake-queue" "a board with zero pending feedback must never queue a wake"
  assert_no_grep 'argv:poll' "$ENV_LOG" "the sensor must never call lavish-axi poll"
  pass "a board with no pending feedback is silent regardless of listener state"
}

test_live_listener_suppresses_the_alert() {
  make_env live
  local board="$TMP_ROOT/live/board.html"
  write_sessions "$board:5"
  set_live_poller "$board"
  run_sensor
  assert_absent "$(alert_marker "$board")" "a board someone is actively polling must never raise an alert"
  assert_absent "$ENV_HOME/state/.wake-queue" "a board someone is actively polling must never queue a wake"
  assert_no_grep 'argv:poll' "$ENV_LOG" "the sensor must never call lavish-axi poll, even to check liveness"
  pass "a board with a live poll process is left alone even with pending feedback"
}

test_dead_poll_wakes_only_once_per_episode() {
  make_env once
  local board="$TMP_ROOT/once/board.html" queue count
  write_sessions "$board:3"
  clear_live_pollers
  run_sensor
  run_sensor
  run_sensor
  queue="$ENV_HOME/state/.wake-queue"
  count=$(grep -c "$board" "$queue")
  [ "$count" -eq 1 ] || fail "expected exactly 1 queued wake across 3 passes of the same still-dead episode, got $count"
  pass "a still-dead board is not re-woken on every reconciliation pass"
}

test_recovery_clears_the_alert_and_allows_a_future_rewake() {
  make_env recover
  local board="$TMP_ROOT/recover/board.html" queue count
  write_sessions "$board:4"
  clear_live_pollers
  run_sensor
  assert_present "$(alert_marker "$board")" "alert marker was not created for the initial dead episode"

  # The board recovers: someone starts polling it.
  set_live_poller "$board"
  run_sensor
  assert_absent "$(alert_marker "$board")" "alert marker was not cleared once the board was polled again"

  # It goes dead again later (a genuinely new episode): must be able to re-wake.
  clear_live_pollers
  write_sessions "$board:1"
  run_sensor
  assert_present "$(alert_marker "$board")" "a fresh dead episode after recovery did not raise a new alert"
  queue="$ENV_HOME/state/.wake-queue"
  count=$(grep -c "$board" "$queue")
  [ "$count" -eq 2 ] || fail "expected 2 queued wakes across two distinct dead episodes, got $count"
  pass "recovery clears the alert, and a later fresh dead episode can wake again"
}

test_closed_board_clears_its_alert() {
  make_env closed
  local board="$TMP_ROOT/closed/board.html"
  write_sessions "$board:2"
  clear_live_pollers
  run_sensor
  assert_present "$(alert_marker "$board")" "alert marker was not created before the board closed"
  write_sessions
  run_sensor
  assert_absent "$(alert_marker "$board")" "a closed board's alert marker was not cleaned up"
  pass "a board that is no longer open has its alert marker cleaned up"
}

test_unowned_board_wakes_with_unknown_task() {
  make_env unowned
  local board="$TMP_ROOT/unowned/board.html" queue
  write_sessions "$board:1"
  clear_live_pollers
  run_sensor
  queue="$ENV_HOME/state/.wake-queue"
  assert_grep "task unknown" "$queue" "a board matching no tracked task's worktree should resolve to task unknown, not fail silently"
  pass "a board matching no tracked task's worktree still wakes, naming the task as unknown"
}

test_multiple_boards_handled_independently() {
  make_env multi
  local dead="$TMP_ROOT/multi/dead board.html" alive="$TMP_ROOT/multi/alive-board.html" idle="$TMP_ROOT/multi/idle-board.html"
  write_sessions "$dead:2" "$alive:3" "$idle:0"
  set_live_poller "$alive"
  run_sensor
  assert_present "$(alert_marker "$dead")" "the genuinely dead board (with a space in its name) was not alerted"
  assert_absent "$(alert_marker "$alive")" "the actively-polled board was incorrectly alerted"
  assert_absent "$(alert_marker "$idle")" "the zero-pending board was incorrectly alerted"
  assert_no_grep 'argv:poll' "$ENV_LOG" "the sensor must never call lavish-axi poll"
  pass "three boards in different states (dead, live, idle) are each handled correctly in one pass, including a filename with a space"
}

test_real_foreground_checkpoint_surfaces_dead_poll() {
  make_env checkpoint
  local board="$TMP_ROOT/checkpoint/board.html" shim out status
  write_sessions "$board:1"
  clear_live_pollers
  mkdir -p "$ENV_HOME/state"
  # Arm the shim exactly the way bin/fm-bootstrap.sh's lavish_watch_setup does
  # (same generator function, so it is byte-identical to what
  # fm_lavish_poll_shim_valid expects), without running full bootstrap.
  shim="$ENV_HOME/state/lavish-watch.check.sh"
  fm_lavish_poll_shim_content "$ENV_HOME" "$ROOT" > "$shim"
  chmod 700 "$shim"

  out="$TMP_ROOT/checkpoint/checkpoint.out"
  PATH="$ENV_PATH" FM_HOME="$ENV_HOME" FM_STATE_OVERRIDE="$ENV_HOME/state" \
    FM_LAVISH_PS_BIN="$ENV_PS_BIN" \
    FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=1 FM_HEARTBEAT=999999 \
    "$ROOT/bin/fm-watch-checkpoint.sh" --seconds 8 > "$out" 2>&1
  status=$?
  expect_code 0 "$status" "the real foreground checkpoint should surface the dead-poll check wake and exit 0"
  assert_contains "$(cat "$out")" "check:" \
    "the real foreground checkpoint did not surface a check: wake for the dead poll"
  assert_contains "$(cat "$out")" "$board" \
    "the surfaced wake did not name the board"
  assert_no_grep 'argv:poll' "$ENV_LOG" "the sensor must never call lavish-axi poll"
  pass "the real foreground checkpoint dispatches the sensor through the shared check sweep and surfaces the dead-poll wake within its bound, without waiting indefinitely"
}

test_dead_poll_with_pending_wakes_once_with_task_owner
test_no_pending_feedback_is_silent
test_live_listener_suppresses_the_alert
test_dead_poll_wakes_only_once_per_episode
test_recovery_clears_the_alert_and_allows_a_future_rewake
test_closed_board_clears_its_alert
test_unowned_board_wakes_with_unknown_task
test_multiple_boards_handled_independently
test_real_foreground_checkpoint_surfaces_dead_poll
