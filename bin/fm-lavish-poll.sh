#!/usr/bin/env bash
# fm-lavish-poll.sh - the permanent Lavish feedback sensor.
#
# Dispatched once per due cadence by bin/fm-watch.sh's authenticated check
# sweep (state/lavish-watch.check.sh, armed unconditionally by
# bin/fm-bootstrap.sh; see docs/configuration.md "Lavish feedback sensor").
#
# This sensor NEVER calls `lavish-axi poll` and never consumes a board's
# queued feedback. Doing so would race the board's own author for delivery -
# lavish-axi's server hands queued feedback to whichever caller polls first,
# so a sensor that polls competes with, and can permanently starve, the
# crewmate that actually has the context to act on it. Feedback handling stays
# with the author; this sensor's whole job is DETECTING that nobody is
# listening and DURABLY WAKING firstmate to resume that author - never taking
# over the conversation itself.
#
# Each dispatch is a short, read-only reconciliation pass:
#   1. Discover every currently open board and its `pending_prompts` count
#      from a bare `lavish-axi` call (non-consuming; no board list is ever
#      hard-coded).
#   2. A board is a DEAD POLL - the established condition - when
#      `pending_prompts > 0` (the captain queued feedback) AND no OS process
#      on this machine is currently running `lavish-axi poll <that file>`
#      (checked via `ps`, never by polling). pending_prompts == 0 or a live
#      poll process both mean someone will see it naturally; neither wakes
#      anything.
#   3. On a first-seen dead poll, resolve the board's owning task by matching
#      its file path against every state/*.meta `worktree=` prefix in this
#      home, then durably queue one "check" wake (bin/fm-wake-lib.sh)
#      identifying the board and, when resolved, the task to resume. A marker
#      under state/lavish-alerts/ prevents re-waking every cadence for a
#      board that is still dead; it clears once the board recovers (someone
#      polls it) or closes.
#
# Exit 0 always: a Lavish problem must never fail the shared watch cycle.
# Prints one "lavish-dead-poll: <board-file> (task: <id|unknown>, N pending)"
# line per newly detected dead poll (already durably queued); prints nothing
# otherwise, including when lavish-axi is not installed.
#
# Env:
#   FM_HOME, FM_STATE_OVERRIDE        - as elsewhere
#   FM_LAVISH_AXI_BIN=lavish-axi      - override binary name/path (tests)
#   FM_LAVISH_PS_BIN=ps               - override the process-list command (tests)
#   FM_LAVISH_DISCOVERY_BOUND_SECS=10 - external process-group bound applied
#                                       to the brief bare-`lavish-axi`
#                                       discovery call (a normal quick
#                                       request/response, never a poll)
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=bin/fm-wake-lib.sh disable=SC1091
. "$SCRIPT_DIR/fm-wake-lib.sh"

LAVISH_BIN="${FM_LAVISH_AXI_BIN:-lavish-axi}"
PS_BIN="${FM_LAVISH_PS_BIN:-ps}"
DISCOVERY_BOUND="${FM_LAVISH_DISCOVERY_BOUND_SECS:-10}"
LOCK_DIR="$STATE/.lavish-poll.lock"
ALERT_DIR="$STATE/lavish-alerts"

trim() {
  local s=${1:-}
  s="${s#"${s%%[![:space:]]*}"}"
  s="${s%"${s##*[![:space:]]}"}"
  printf '%s' "$s"
}

strip_quotes() {
  local s
  s=$(trim "${1:-}")
  case "$s" in
    \"*\") s=${s#\"}; s=${s%\"} ;;
  esac
  trim "$s"
}

HAVE_TIMEOUT=none
if command -v timeout >/dev/null 2>&1; then HAVE_TIMEOUT=timeout
elif command -v gtimeout >/dev/null 2>&1; then HAVE_TIMEOUT=gtimeout
elif command -v perl >/dev/null 2>&1; then HAVE_TIMEOUT=perl
fi

# bounded_run <seconds> <cmd...>: run <cmd...> with a hard external bound,
# killing its whole process group on expiry so a hung child never lingers.
# Used only for the brief discovery call below. Sets BOUNDED_OUT (combined
# stdout+stderr) and BOUNDED_RC. Always returns 0 itself; callers check
# BOUNDED_RC.
BOUNDED_OUT=
BOUNDED_RC=0
bounded_run() {
  local secs=$1
  shift
  BOUNDED_OUT=
  BOUNDED_RC=0
  case "$HAVE_TIMEOUT" in
    timeout)
      BOUNDED_OUT=$(timeout "$secs" "$@" 2>&1)
      BOUNDED_RC=$?
      ;;
    gtimeout)
      BOUNDED_OUT=$(gtimeout "$secs" "$@" 2>&1)
      BOUNDED_RC=$?
      ;;
    perl)
      BOUNDED_OUT=$(perl -e '
        my $t = shift;
        my $pid = fork;
        die "fork failed\n" unless defined $pid;
        if (!$pid) { setpgrp(0, 0); exec @ARGV; die "exec failed: $!\n"; }
        local $SIG{ALRM} = sub { kill "TERM", -$pid; select undef, undef, undef, 0.2; kill "KILL", -$pid; exit 124; };
        alarm $t;
        waitpid $pid, 0;
        exit($? >> 8);
      ' "$secs" "$@" 2>&1)
      BOUNDED_RC=$?
      ;;
    *)
      BOUNDED_OUT=$("$@" 2>&1)
      BOUNDED_RC=$?
      ;;
  esac
  return 0
}

# list_open_sessions <sessions-listing-stdout>: print "file<TAB>pending" for
# every row whose "status" column is "open" in lavish-axi's bare
# `sessions[N]{file,status,url,pending_prompts}:` listing (its documented
# machine-readable discovery output; no board list is ever hard-coded here).
# One row per line, deduplicated by file, in listing order. A path may
# contain spaces; comma-splitting the row leaves it intact.
list_open_sessions() {
  local text=$1 line in_table=0 row rest file status pending seen=""
  while IFS= read -r line; do
    case "$line" in
      sessions\[*)
        in_table=1
        continue
        ;;
    esac
    [ "$in_table" -eq 1 ] || continue
    case "$line" in
      '  '*) ;;
      *) in_table=0; continue ;;
    esac
    row=${line#  }
    file=$(strip_quotes "$(trim "${row%%,*}")")
    rest=${row#*,}
    status=$(strip_quotes "$(trim "${rest%%,*}")")
    rest=${rest#*,}
    rest=${rest#*,}
    pending=$(strip_quotes "$(trim "$rest")")
    case "$pending" in ''|*[!0-9]*) pending=0 ;; esac
    [ "$status" = open ] || continue
    [ -n "$file" ] || continue
    case "$seen" in *"|$file|"*) continue ;; esac
    seen="$seen|$file|"
    printf '%s\t%s\n' "$file" "$pending"
  done <<<"$text"
}

# fm_slug <path>: a filesystem-safe fragment derived from a session path, for
# a readable, stable-per-board alert-marker name.
fm_slug() {
  local s
  s=$(printf '%s' "$1" | tr -c 'A-Za-z0-9' '-')
  s=$(printf '%s' "$s" | sed 's/-\{2,\}/-/g; s/^-//; s/-$//')
  s=${s: -40}
  printf '%s' "${s:-lavish}"
}

prepare_dir() {  # <dir>
  local dir=$1
  if [ -e "$dir" ] || [ -L "$dir" ]; then
    [ -d "$dir" ] && [ ! -L "$dir" ] || return 1
  else
    (umask 077; mkdir -p "$dir") 2>/dev/null || return 1
  fi
  chmod 700 "$dir" 2>/dev/null || true
  return 0
}

# poll_process_alive <file>: 0 (true) iff some OS process on this machine is
# currently running `lavish-axi poll <file>` - the board's author (or anyone
# else) actively listening. Read-only: never calls lavish-axi itself, so it
# cannot consume the board's queued feedback.
poll_process_alive() {
  local file=$1 lines
  lines=$("$PS_BIN" -eww -o args= 2>/dev/null | grep -F -- "$file") || return 1
  printf '%s\n' "$lines" | grep -Fq -- 'lavish-axi' || return 1
  printf '%s\n' "$lines" | grep -Fq -- 'poll'
}

# board_owner_task <file>: the task id whose recorded worktree (state/<id>.meta
# `worktree=`) is a directory prefix of <file>, or empty when no tracked task
# in this home owns it (e.g. a board opened directly in the primary checkout,
# or from an already-torn-down task).
board_owner_task() {
  local file=$1 meta wt id
  for meta in "$STATE"/*.meta; do
    [ -e "$meta" ] || continue
    wt=$(grep -m1 '^worktree=' "$meta" 2>/dev/null | cut -d= -f2-)
    [ -n "$wt" ] || continue
    case "$file" in
      "$wt"|"$wt"/*)
        id=$(basename "$meta" .meta)
        printf '%s' "$id"
        return 0
        ;;
    esac
  done
  return 1
}

# reconcile_board <file> <pending>: apply the dead-poll condition and durable
# once-per-episode wake/marker bookkeeping for one open board.
reconcile_board() {
  local file=$1 pending=$2 slug marker task reason
  slug=$(fm_slug "$file")
  marker="$ALERT_DIR/$slug.alert"

  if [ "$pending" -le 0 ] 2>/dev/null || poll_process_alive "$file"; then
    rm -f -- "$marker"
    return 0
  fi

  # pending > 0 and nobody is listening: a dead poll. Wake once per episode -
  # a marker already present means this exact episode already woke firstmate.
  [ -e "$marker" ] && return 0

  prepare_dir "$ALERT_DIR" || return 1
  printf 'file=%s\n' "$file" > "$marker" || return 1
  chmod 600 "$marker" 2>/dev/null || true

  task=$(board_owner_task "$file") || task=unknown
  reason="check: lavish dead poll: $file has $pending pending feedback message(s) and no active listener - resume task $task's crewmate to run \`lavish-axi poll $file\`"
  fm_wake_append check "$slug" "$reason" || true
  printf 'lavish-dead-poll: %s (task: %s, %s pending)\n' "$file" "$task" "$pending"
}

# reap_closed_alerts <open-files-marker>: drop the alert marker for any board
# that is no longer open, so a closed board never carries a stale alert if it
# (or a same-path board) reopens later.
reap_closed_alerts() {
  local marker=$1 f file
  [ -d "$ALERT_DIR" ] || return 0
  for f in "$ALERT_DIR"/*.alert; do
    [ -e "$f" ] || continue
    file=$(grep -m1 '^file=' "$f" 2>/dev/null | cut -d= -f2-)
    if [ -n "$file" ]; then
      case "$marker" in *"|$file|"*) continue ;; esac
    fi
    rm -f -- "$f"
  done
}

main() {
  command -v "$LAVISH_BIN" >/dev/null 2>&1 || exit 0

  fm_lock_try_acquire "$LOCK_DIR" || exit 0
  trap 'fm_lock_release "$LOCK_DIR"' EXIT

  bounded_run "$DISCOVERY_BOUND" "$LAVISH_BIN"
  [ "$BOUNDED_RC" -eq 0 ] || exit 0
  local rows marker file pending
  rows=$(list_open_sessions "$BOUNDED_OUT")

  marker="|"
  while IFS=$'\t' read -r file pending; do
    [ -n "$file" ] || continue
    marker="$marker$file|"
  done <<<"$rows"
  reap_closed_alerts "$marker"

  [ -n "$rows" ] || exit 0
  while IFS=$'\t' read -r file pending; do
    [ -n "$file" ] || continue
    reconcile_board "$file" "$pending"
  done <<<"$rows"
}

main
