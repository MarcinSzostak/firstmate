#!/usr/bin/env bash
# fm-lavish-poll.sh - the permanent Lavish feedback sensor.
#
# Dispatched once per due cadence by bin/fm-watch.sh's authenticated check
# sweep (state/lavish-watch.check.sh, armed unconditionally by
# bin/fm-bootstrap.sh; see docs/configuration.md "Lavish feedback sensor").
#
# Design: one persistent, unbounded `lavish-axi poll <file>` per currently
# open Lavish Editor board - lavish-axi's own normal usage - run inside a
# dedicated, per-FM_HOME tmux session so the primary watch cycle is never
# blocked waiting on it. Each invocation of this script is a short
# RECONCILIATION pass, not a poll itself:
#   - Every currently open board (discovered from a bare `lavish-axi` call -
#     no hard-coded board list) with no tracked listener gets one armed.
#   - A board whose listener is still running is left alone untouched - this
#     is what prevents a duplicate listener/duplicate consumption.
#   - A board whose listener has finished (fresh feedback, a layout_warning,
#     an ended session, or a crash) has its captured output read, persisted,
#     and queued if there is anything to report, then is immediately
#     re-armed with a fresh listener so no feedback window is ever left
#     unattended.
#   - A tracked listener for a board that is no longer open is torn down
#     (no re-arm): closing a board must not leave an orphaned listener
#     process running forever.
# A dedicated lock (state/.lavish-poll.lock) makes an overlapping
# reconciliation pass a silent no-op instead of a race that could arm two
# listeners, or persist the same captured payload twice, for the same board.
#
# A timeout, an empty capture, or a "waiting" status is normal and produces no
# output. Any other poll result is persisted verbatim to
# state/lavish-inbox/<id>.txt - atomic publish via a same-directory temp file
# renamed into place, mode 600, a collision-safe unique name from mktemp -
# BEFORE anything is queued or printed. Nothing is ever summarized or
# truncated in the persisted file or in the wake payload: the wake carries
# only a pointer to it.
#
# Exit 0 always: a Lavish problem must never fail the shared watch cycle.
# Prints one "lavish-feedback: <inbox-file> (session: <board-file>)" line per
# board with new feedback this pass (already durably queued); prints nothing
# when there is nothing to report, including when lavish-axi or tmux is not
# installed.
#
# Env:
#   FM_HOME, FM_STATE_OVERRIDE       - as elsewhere
#   FM_LAVISH_AXI_BIN=lavish-axi     - override binary name/path (tests)
#   FM_LAVISH_TMUX_BIN=tmux          - override tmux binary name/path (tests)
#   FM_LAVISH_DISCOVERY_BOUND_SECS=10 - external process-group bound applied
#                                       ONLY to the brief bare-`lavish-axi`
#                                       discovery call, which is a normal
#                                       quick request/response, never to the
#                                       per-board listener poll (that one is
#                                       intentionally unbounded/backgrounded)
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=bin/fm-wake-lib.sh disable=SC1091
. "$SCRIPT_DIR/fm-wake-lib.sh"

LAVISH_BIN="${FM_LAVISH_AXI_BIN:-lavish-axi}"
TMUX_BIN="${FM_LAVISH_TMUX_BIN:-tmux}"
DISCOVERY_BOUND="${FM_LAVISH_DISCOVERY_BOUND_SECS:-10}"
LOCK_DIR="$STATE/.lavish-poll.lock"
INBOX_DIR="$STATE/lavish-inbox"
LISTENER_DIR="$STATE/lavish-listeners"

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
# Used ONLY for the brief discovery call below - the per-board listener poll
# is deliberately unbounded (that is the point of this design) and runs
# detached inside its own tracked tmux window instead. Sets BOUNDED_OUT
# (combined stdout+stderr) and BOUNDED_RC. Always returns 0 itself; callers
# check BOUNDED_RC.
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

# list_open_session_files <sessions-listing-stdout>: print the "file" column
# of every row whose "status" column is "open" in lavish-axi's bare
# `sessions[N]{file,status,url,pending_prompts}:` listing (its documented
# machine-readable discovery output; no board list is ever hard-coded here).
# One path per line, deduplicated, in listing order. A path may contain
# spaces; comma-splitting the row leaves it intact.
list_open_session_files() {
  local text=$1 line in_table=0 row rest file status seen=""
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
    [ "$status" = open ] || continue
    [ -n "$file" ] || continue
    case "$seen" in *"|$file|"*) continue ;; esac
    seen="$seen|$file|"
    printf '%s\n' "$file"
  done <<<"$text"
}

# poll_status <poll-stdout>: the nested "status:" value from lavish-axi's
# `session: { file, status, ... }` poll output, or nothing when no such line
# is present (an error response, or an empty/not-yet-finished capture).
poll_status() {
  local out=$1 line
  line=$(printf '%s\n' "$out" | grep -m1 '^  status:') || return 1
  strip_quotes "$(trim "${line#*status:}")"
}

# fm_slug <path>: a filesystem-safe, tmux-window-safe fragment derived from a
# session path, for a readable, stable-per-board identifier. Stability (not
# randomness) is the point here - it is how a later reconciliation pass
# recognizes "this board already has a listener".
fm_slug() {
  local s
  s=$(printf '%s' "$1" | tr -c 'A-Za-z0-9' '-')
  s=$(printf '%s' "$s" | sed 's/-\{2,\}/-/g; s/^-//; s/-$//')
  s=${s: -40}
  printf '%s' "${s:-lavish}"
}

# home_slug: a short, stable, machine-unique fragment derived from FM_HOME, so
# concurrent firstmate homes on the same machine (main + secondmate + scout
# worktrees) never collide on the same tmux session name.
home_slug() {
  if command -v shasum >/dev/null 2>&1; then
    printf '%s' "$FM_HOME" | shasum -a 256 2>/dev/null | cut -c1-12
  elif command -v sha256sum >/dev/null 2>&1; then
    printf '%s' "$FM_HOME" | sha256sum 2>/dev/null | cut -c1-12
  else
    fm_slug "$FM_HOME"
  fi
}

SESSION="fm-lavish-$(home_slug)"

tmux_q() {  # quiet tmux call
  "$TMUX_BIN" "$@" >/dev/null 2>&1
}

# listener_state <window-target>: "alive" (still polling), "finished" (the
# poll process exited; remain-on-exit kept the pane so its capture survives),
# or "missing" (the window/session is gone entirely - killed outside this
# script, or never existed).
listener_state() {
  local target=$1 dead
  dead=$("$TMUX_BIN" list-panes -t "$target" -F '#{pane_dead}' 2>/dev/null | head -1) || true
  [ -n "$dead" ] || { printf 'missing'; return; }
  if [ "$dead" = 1 ]; then printf 'finished'; else printf 'alive'; fi
}

meta_get() {  # <meta-file> <key>
  grep -m1 "^$2=" "$1" 2>/dev/null | cut -d= -f2-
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

# arm_listener <file>: start one persistent, unbounded `lavish-axi poll <file>`
# (no --timeout-ms - the intentional long-poll) inside a dedicated tracked
# tmux window, redirected to a captured output file, and record the mapping
# durably so the next reconciliation pass recognizes it.
arm_listener() {
  local file=$1 slug meta outfile window cmd
  prepare_dir "$LISTENER_DIR" || return 1
  slug=$(fm_slug "$file")
  meta="$LISTENER_DIR/$slug.meta"
  outfile="$LISTENER_DIR/$slug.out"
  window="fm-lavish-$slug"
  : > "$outfile"
  chmod 600 "$outfile" 2>/dev/null || true
  cmd="$(printf '%q' "$LAVISH_BIN") poll $(printf '%q' "$file") > $(printf '%q' "$outfile") 2>&1"
  if tmux_q has-session -t "$SESSION"; then
    tmux_q new-window -d -t "$SESSION" -n "$window" "$cmd" || return 1
  else
    tmux_q new-session -d -s "$SESSION" -n "$window" "$cmd" || return 1
    tmux_q set-option -t "$SESSION" remain-on-exit on || true
  fi
  {
    printf 'file=%s\n' "$file"
    printf 'window=%s:%s\n' "$SESSION" "$window"
    printf 'outfile=%s\n' "$outfile"
    printf 'armed_at=%s\n' "$(date +%s)"
  } > "$meta"
  chmod 600 "$meta" 2>/dev/null || true
}

# persist_feedback <session-file> <poll-stdout>: atomically publish the
# complete raw poll payload (plus two metadata lines) to a unique,
# collision-safe, mode-600 file under state/lavish-inbox/, then durably queue
# one "check" wake pointing at it. Prints the pointer line on success.
persist_feedback() {
  local file=$1 poll_out=$2 slug tmp final base
  prepare_dir "$INBOX_DIR" || return 1
  slug=$(fm_slug "$file")
  tmp=$(umask 077; mktemp "$INBOX_DIR/.${slug}-XXXXXX") || return 1
  {
    printf 'session: %s\n' "$file"
    printf 'polled_at: %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    printf '\n'
    printf '%s\n' "$poll_out"
  } > "$tmp" || { rm -f -- "$tmp"; return 1; }
  chmod 600 "$tmp" || { rm -f -- "$tmp"; return 1; }
  base=$(basename "$tmp")
  final="$INBOX_DIR/${base#.}.txt"
  if ! mv -f -- "$tmp" "$final"; then
    rm -f -- "$tmp"
    return 1
  fi
  fm_wake_append check "$(basename "$final")" \
    "check: lavish feedback: $final (session: $file)" || true
  printf 'lavish-feedback: %s (session: %s)\n' "$final" "$file"
}

# reap_closed_listeners <open-files-marker>: tear down (kill window, drop
# meta+outfile) every tracked listener whose board is no longer in the
# discovered open set. No re-arm - a closed board must not leave an orphaned
# listener running forever.
reap_closed_listeners() {
  local marker=$1 meta file window slug
  [ -d "$LISTENER_DIR" ] || return 0
  for meta in "$LISTENER_DIR"/*.meta; do
    [ -e "$meta" ] || continue
    file=$(meta_get "$meta" file)
    case "$marker" in *"|$file|"*) continue ;; esac
    window=$(meta_get "$meta" window)
    [ -z "$window" ] || tmux_q kill-window -t "$window"
    slug=$(basename "$meta" .meta)
    rm -f -- "$meta" "$LISTENER_DIR/$slug.out"
  done
}

# reconcile_board <file>: arm a fresh listener for a newly discovered board;
# leave an already-running listener untouched (this is the no-duplicate
# guarantee); or, for a listener that has finished, persist whatever it
# captured (if anything actionable), tear it down, and immediately re-arm a
# fresh one so the board is never left unattended.
reconcile_board() {
  local file=$1 slug meta window state outfile payload status
  slug=$(fm_slug "$file")
  meta="$LISTENER_DIR/$slug.meta"
  if [ ! -e "$meta" ]; then
    arm_listener "$file"
    return
  fi
  window=$(meta_get "$meta" window)
  state=$(listener_state "$window")
  [ "$state" != alive ] || return 0

  outfile=$(meta_get "$meta" outfile)
  payload=$(cat "$outfile" 2>/dev/null || true)
  status=$(poll_status "$payload") || status=
  if [ -n "$status" ] && [ "$status" != waiting ]; then
    persist_feedback "$file" "$payload" || true
  fi
  [ -z "$window" ] || tmux_q kill-window -t "$window"
  rm -f -- "$meta" "$outfile"
  arm_listener "$file"
}

main() {
  command -v "$LAVISH_BIN" >/dev/null 2>&1 || exit 0
  command -v "$TMUX_BIN" >/dev/null 2>&1 || exit 0

  fm_lock_try_acquire "$LOCK_DIR" || exit 0
  trap 'fm_lock_release "$LOCK_DIR"' EXIT

  bounded_run "$DISCOVERY_BOUND" "$LAVISH_BIN"
  [ "$BOUNDED_RC" -eq 0 ] || exit 0
  local sessions marker file
  sessions=$(list_open_session_files "$BOUNDED_OUT")

  marker="|"
  while IFS= read -r file; do
    [ -n "$file" ] || continue
    marker="$marker$file|"
  done <<<"$sessions"
  reap_closed_listeners "$marker"

  [ -n "$sessions" ] || exit 0
  while IFS= read -r file; do
    [ -n "$file" ] || continue
    reconcile_board "$file"
  done <<<"$sessions"
}

main
