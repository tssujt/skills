#!/usr/bin/env bash
# herdr-tui-inbox.sh — file-based status inbox for Herdr TUI workers.
#
# Workers write small status files instead of prompting the orchestrator.
# A detached, LLM-free watcher wakes the orchestrator with one line only when
# something needs attention, and `gate` refuses a readiness claim until every
# assigned worker is complete, idle, committed, and reported.
#
# Usage:
#   herdr-tui-inbox.sh init   <state-dir> <orchestrator-target> <worker> [worker ...]
#   herdr-tui-inbox.sh write  <state-dir> <worker> <working|blocked|complete> [options]
#       --claim TOKEN         claim from the coordinator's handoff
#       --summary TEXT        one line, <= 200 chars (also appended to <worker>.log)
#       --check NAME=VALUE    VALUE: pass|pending|fail|baseline|skipped (repeatable, merged)
#       --pending TEXT        outstanding item with owner (repeatable; replaces the list)
#       --needs TEXT          decision or dependency that would unblock you
#       --rev SHA             tested revision (default: HEAD of the current worktree)
#   herdr-tui-inbox.sh reopen <state-dir> <worker> [reason] [--agent NAME]
#   herdr-tui-inbox.sh recover <state-dir> <task> <observed-claim> <replacement-agent>
#   herdr-tui-inbox.sh arm <state-dir> <task> <claim> <worktree> <parent-workspace> <kind> -- [harness flags ...]
#   herdr-tui-inbox.sh step <state-dir> <task> <claim> <begin|done|clear> <step-id> [evidence]
#   herdr-tui-inbox.sh read   <state-dir> [--all]
#   herdr-tui-inbox.sh tail   <state-dir> [worker ...] [-n LINES]
#   herdr-tui-inbox.sh watch  <state-dir> [--detach] [--interval SEC] [--stall-min MIN] [--each] [--max-hours H]
#   herdr-tui-inbox.sh stop   <state-dir>
#   herdr-tui-inbox.sh gate   <state-dir> [worker ...]
#
# Files (under <state-dir>/status/): roster.json, <worker>.json (current state),
# <worker>.log (append-only "<state> [at=<epoch>]: <summary>" lines), .cursor.json,
# .watch.pid, .watch.delivered. Watcher log: <state-dir>/logs/inbox-watch.log.
# Requires bash, jq, git and Python 3.
set -euo pipefail

die() { echo "herdr-tui-inbox: $*" >&2; exit 1; }
usage() { sed -n '2,/^# Requires/p' "$0" | sed 's/^# \{0,1\}//' >&2; exit 2; }

valid_name() {
  [[ $1 =~ ^[a-z0-9][a-z0-9._-]{0,31}$ ]] || die "invalid worker name: $1"
}

atomic_write() {
  local dest=$1 tmp
  tmp=$(mktemp "${dest}.XXXXXX")
  cat >"$tmp"
  mv -f "$tmp" "$dest"
}

mtime() { stat -c %Y "$1" 2>/dev/null || stat -f %m "$1"; }

report_digest() {
  python3 -c 'import hashlib, pathlib, sys; print(hashlib.sha256(pathlib.Path(sys.argv[1]).read_bytes()).hexdigest())' "$1"
}

roster_workers() {
  local r="$1/status/roster.json"
  [ -f "$r" ] || die "no roster at $r (run init first)"
  jq -r '.workers[]' "$r"
}

roster_orchestrator() { jq -r '.orchestrator' "$1/status/roster.json"; }

# Prints the agent's herdr agent_status, or "missing" if herdr cannot find it.
agent_status() {
  local j
  j=$(herdr agent get "$1" 2>&1) || :
  jq -er 'if .error.code == "agent_not_found" then "missing" else .result.agent.agent_status // "unknown" end' \
    <<<"$j" 2>/dev/null || echo unknown
}

settled() { case $1 in idle|done) return 0 ;; *) return 1 ;; esac; }

# Appends one human-readable line per status change (tail-friendly).
append_log() {
  local dir=$1 json=$2
  jq -r '"\(.state) [at=\(.at)]\(if (.rev // "") != "" then " rev=" + .rev else "" end): \(.summary // "")\(if .needs then " | needs: " + .needs else "" end)\(if (.pending // []) != [] then " | pending: " + (.pending | join("; ")) else "" end)" | gsub("[\r\n]+"; " ")' \
    <<<"$json" >>"$dir/status/$(jq -r .worker <<<"$json").log"
}

# Emits one problem per line for a status JSON; empty output means ready.
# Pane state is checked separately by `gate`.
status_problems() {
  local dir=$1 json=$2 w st rev wt since rf claim
  w=$(jq -r '.worker' <<<"$json")
  st=$(jq -r '.state' <<<"$json")
  [ "$st" = complete ] || echo "state=$st"
  jq -r '(.steps // {}) | to_entries[] | select(.value.state != "done") | "unresolved step: " + .key' <<<"$json"
  jq -r '.pending[]? | "pending: " + .' <<<"$json"
  jq -r '.checks // {} | to_entries[] | select(.value == "pending" or .value == "fail") | "check \(.key)=\(.value)"' <<<"$json"
  jq -r '.needs // empty | "needs: " + .' <<<"$json"
  rev=$(jq -r '.rev // ""' <<<"$json")
  wt=$(jq -r '.worktree // ""' <<<"$json")
  if [ -z "$rev" ]; then
    echo "no tested rev"
  elif [ -z "$wt" ]; then
    echo "no worktree path"
  elif [ ! -d "$wt" ]; then
    echo "worktree unavailable: $wt"
  else
    local root actual head want tracked
    if ! root=$(git -C "$wt" rev-parse --show-toplevel 2>/dev/null) ||
       ! actual=$(cd -- "$wt" && pwd -P) ||
       [ "$root" != "$actual" ] ||
       ! head=$(git -C "$wt" rev-parse --verify HEAD 2>/dev/null); then
      echo "cannot verify worktree HEAD: $wt"
    else
      want=$(git -C "$wt" rev-parse --verify --quiet "$rev^{commit}" 2>/dev/null || true)
      [ -n "$want" ] && [ "$want" = "$head" ] || echo "rev $rev is not worktree HEAD ${head:0:7}"
      if ! tracked=$(git -C "$wt" status --porcelain --untracked-files=no 2>/dev/null); then
        echo "cannot verify tracked changes in $wt"
      elif [ -n "$tracked" ]; then
        echo "uncommitted tracked changes in $wt"
      fi
    fi
  fi
  since=$(jq -r '.working_since // 0' <<<"$json")
  rf="$dir/reports/$w.md"
  claim=$(jq -r '.claim // empty' <<<"$json")
  if [ -n "$claim" ]; then
    rf="$dir/reports/$w/$claim.md"
  fi
  if [ ! -f "$rf" ]; then
    echo "no report at $rf"
  elif [ "$(mtime "$rf")" -lt "$since" ]; then
    echo "report older than the current round"
  elif [ -n "$claim" ] && [ "$st" = complete ]; then
    local digest
    if ! digest=$(report_digest "$rf") || [ "$digest" != "$(jq -r '.report_sha256 // empty' <<<"$json")" ]; then
      echo "report differs from the accepted completion"
    fi
  fi
}

# build_status <dir> <worker> <state> <summary> <needs> <rev> <checks-json> <pending-json|null> [reset]
build_status() {
  local dir=$1 w=$2 state=$3 summary=$4 needs=$5 rev=$6 checks=$7 pending=$8 reset=${9:-0}
  local f="$dir/status/$w.json" prev='{}' top='' now
  [ -f "$f" ] && prev=$(cat "$f")
  top=$(git rev-parse --show-toplevel 2>/dev/null || true)
  if [ -z "$rev" ] && [ -n "$top" ] && [ "$state" != reopened ] && [ "$state" != assigned ]; then
    rev=$(git rev-parse --short HEAD 2>/dev/null || true)
  fi
  now=$(date +%s)
  jq -n --argjson p "$prev" --arg w "$w" --arg s "$state" --arg sum "${summary:0:200}" \
    --arg needs "$needs" --arg rev "$rev" --arg top "$top" --argjson checks "$checks" \
    --argjson pending "$pending" --argjson now "$now" --argjson reset "$reset" '
    ($p.state // "") as $ps
    | {worker: $w, state: $s, claim: $p.claim, agent: ($p.agent // $w),
       rev: (if $rev == "" then ($p.rev // "") else $rev end),
       worktree: (if $top == "" or $s == "reopened" then ($p.worktree // "") else $top end),
       steps: ($p.steps // {}), recovered_from: $p.recovered_from, recovery: $p.recovery,
       checks: ((if $reset == 1 then {} else ($p.checks // {}) end) + $checks),
       pending: (if $pending == null then ($p.pending // []) else $pending end),
       needs: (if $needs == "" then null else $needs end),
       summary: (if $sum == "" then ($p.summary // "") else $sum end),
       seq: (($p.seq // 0) + 1), at: $now,
       working_since: (if $reset == 1 or ($s == "working" and ($ps | IN("working", "blocked") | not))
                       then $now else ($p.working_since // $now) end)}'
}

save_status() {
  local dir=$1 json=$2
  atomic_write "$dir/status/$(jq -r .worker <<<"$json").json" <<<"$json"
  append_log "$dir" "$json"
}

new_claim() {
  local dir=$1 worker=$2 state=$3 reason=$4 agent=$5 claim json
  claim=$(python3 -c 'import uuid; print(uuid.uuid4().hex)')
  mkdir -p "$dir/tasks/$worker" "$dir/reports/$worker"
  json=$(cd / && build_status "$dir" "$worker" "$state" "$reason" "" "" '{}' '[]' 1)
  json=$(jq --arg claim "$claim" --arg agent "$agent" --arg previous "${6:-}" \
    '.claim = $claim | .agent = $agent | .recovered_from = $previous | .rev = "" | .worktree = ""
     | if $previous == "" then .recovery = null elif .recovery then .recovery.count += 1 else . end' <<<"$json")
  save_status "$dir" "$json"
  echo "$claim"
}

cmd_init() {
  [ $# -ge 3 ] || usage
  local dir=$1 orch=$2 existing='[]' w
  shift 2
  for w in "$@"; do valid_name "$w"; done
  mkdir -p "$dir/status" "$dir/logs" "$dir/reports"
  [ -f "$dir/status/roster.json" ] && existing=$(jq -c '.workers' "$dir/status/roster.json")
  jq -n --arg o "$orch" --argjson e "$existing" '{orchestrator: $o, workers: (($e + $ARGS.positional) | unique)}' \
    --args "$@" | atomic_write "$dir/status/roster.json"
  for w in "$@"; do
    [ -f "$dir/status/$w.json" ] && continue
    new_claim "$dir" "$w" assigned assigned "$w" >/dev/null
  done
  echo "roster: $(jq -c . "$dir/status/roster.json")"
}

cmd_write() {
  [ $# -ge 3 ] || usage
  local dir=$1 w=$2 state=$3 summary='' needs='' rev='' checks='{}' pending=null k v claim='' current
  shift 3
  valid_name "$w"
  case $state in working|blocked|complete) ;; *) die "state must be working, blocked or complete";; esac
  [ -f "$dir/status/$w.json" ] || die "no assignment for $w (orchestrator runs init)"
  while [ $# -gt 0 ]; do
    [ $# -ge 2 ] || die "missing value for $1"
    case $1 in
      --claim) claim=$2 ;;
      --summary) summary=$2 ;;
      --needs) needs=$2 ;;
      --rev) rev=$2 ;;
      --check)
        k=${2%%=*}; v=${2#*=}
        [ "$k" != "$2" ] && [ -n "$k" ] || die "--check needs NAME=VALUE"
        case $v in pass|pending|fail|baseline|skipped) ;; *) die "check value must be pass|pending|fail|baseline|skipped";; esac
        checks=$(jq -c --arg k "$k" --arg v "$v" '.[$k] = $v' <<<"$checks") ;;
      --pending)
        [ "$pending" = null ] && pending='[]'
        pending=$(jq -c --arg p "$2" '. + [$p]' <<<"$pending") ;;
      *) die "unknown option: $1" ;;
    esac
    shift 2
  done
  current=$(jq -er '.claim // ""' "$dir/status/$w.json")
  [ "$claim" = "$current" ] || die "claim mismatch for $w; stop and contact the coordinator"
  [ "$state" = complete ] && [ "$pending" = null ] && pending='[]'
  [ "$state" = blocked ] && [ -z "$needs" ] && die "blocked needs --needs \"<what would unblock you>\""
  local json problems
  json=$(build_status "$dir" "$w" "$state" "$summary" "$needs" "$rev" "$checks" "$pending")
  if [ "$state" = complete ]; then
    if [ -n "$current" ]; then
      local report="$dir/reports/$w/$current.md" digest
      [ -f "$report" ] || die "no report at $report"
      digest=$(report_digest "$report")
      json=$(jq --arg digest "$digest" '.report_sha256 = $digest' <<<"$json")
    fi
    problems=$(status_problems "$dir" "$json")
    if [ -n "$problems" ]; then
      echo "refusing complete for $w:" >&2
      sed 's/^/  - /' <<<"$problems" >&2
      die "fix these or write working/blocked instead"
    fi
  fi
  save_status "$dir" "$json"
  jq -r '"\(.worker) \(.state) seq=\(.seq) rev=\(.rev)"' <<<"$json"
}

cmd_reopen() {
  [ $# -ge 2 ] || usage
  local dir=$1 w=$2 reason=${3:-follow-up} agent
  valid_name "$w"
  if [ $# -gt 3 ]; then
    [ $# -eq 5 ] && [ "$4" = --agent ] || usage
    valid_name "$5"
  fi
  if ! jq -e --arg w "$w" '.workers | index($w)' "$dir/status/roster.json" >/dev/null 2>&1; then
    cmd_init "$dir" "$(roster_orchestrator "$dir")" "$w" >/dev/null
  fi
  agent=$(jq -r '.agent // .worker' "$dir/status/$w.json")
  new_claim "$dir" "$w" reopened "$reason" "${5:-$agent}"
}

cmd_recover() {
  [ $# -eq 4 ] || usage
  local dir=$1 task=$2 observed=$3 replacement=$4 json agent
  valid_name "$task"
  valid_name "$replacement"
  [ -n "$observed" ] || die "recovery requires a claim"
  json=$(cat "$dir/status/$task.json")
  agent=$(jq -r '.agent // .worker' <<<"$json")
  if [ "$observed" = "$(jq -r '.recovered_from // ""' <<<"$json")" ] && [ "$replacement" = "$agent" ]; then
    jq -r '.claim' <<<"$json"
    return
  fi
  [ "$observed" = "$(jq -r .claim <<<"$json")" ] || die "assignment changed; read current status"
  [ "$(jq -r .state <<<"$json")" != complete ] || die "task already completed"
  [ "$agent" != "$replacement" ] || die "use a fresh replacement agent"
  [ "$(agent_status "$agent")" = missing ] || die "original agent absence is unconfirmed"
  [ "$(agent_status "$replacement")" = missing ] || die "replacement name is unavailable"
  atomic_write "$dir/tasks/$task/$observed.status.json" <<<"$json"
  new_claim "$dir" "$task" reopened "recover $agent" "$replacement" "$observed"
}

cmd_arm() {
  [ $# -ge 7 ] && [ "$7" = -- ] || usage
  local dir=$1 task=$2 claim=$3 tree parent=$5 kind=$6 revision
  valid_name "$task"
  [ -n "$claim" ] && [ "$claim" = "$(jq -r .claim "$dir/status/$task.json")" ] || die "claim mismatch"
  [ -s "$dir/tasks/$task/$claim.md" ] || die "write the handoff before dispatch"
  tree=$(git -C "$4" rev-parse --show-toplevel)
  revision=$(git -C "$tree" rev-parse HEAD)
  shift 7
  jq --arg tree "$tree" --arg revision "$revision" --arg parent "$parent" --arg kind "$kind" \
    '.recovery = {tree:$tree, revision:$revision, parent:$parent, kind:$kind, flags:$ARGS.positional,
                  original_claim:.claim, original_agent:(.agent // .worker), count:0}' \
    --args -- "$@" <"$dir/status/$task.json" | atomic_write "$dir/status/$task.json"
}

cmd_step() {
  [ $# -ge 5 ] && [ $# -le 6 ] || usage
  local dir=$1 task=$2 claim=$3 action=$4 step=$5 evidence=${6:-} json prev state
  valid_name "$task"
  valid_name "$step"
  json=$(cat "$dir/status/$task.json")
  [ -n "$claim" ] && [ "$claim" = "$(jq -r .claim <<<"$json")" ] || die "claim mismatch for $task"
  [ "$(jq -r .state <<<"$json")" != complete ] || die "assignment is already complete"
  prev=$(jq -r --arg step "$step" '.steps[$step].state // "new"' <<<"$json")
  case "$action" in
    begin)
      case "$prev" in
        done) echo "already done: $step"; return 10 ;;
        started) echo "reconcile before retry: $step"; return 11 ;;
      esac
      state=started ;;
    done|clear)
      [ -n "$evidence" ] || die "supply evidence for $step"
      if [ "$prev" = done ] && [ "$action" = done ]; then return 0; fi
      [ "$prev" = started ] || die "no outstanding operation for $step"
      state=$action ;;
    *) usage ;;
  esac
  jq --arg step "$step" --arg state "$state" --arg evidence "$evidence" --arg claim "$claim" \
    '.steps[$step] = {state:$state, evidence:$evidence, claim:$claim} | .seq += 1' \
    <<<"$json" | atomic_write "$dir/status/$task.json"
  echo "$step $state"
}

format_line() {
  local json=$1 pane=$2 now
  now=$(date +%s)
  jq -r --arg pane "$pane" --argjson now "$now" '
    def age: ($now - .) as $s | if $s < 90 then "\($s)s" elif $s < 5400 then "\($s / 60 | floor)m" else "\($s / 3600 | floor)h" end;
    [ "\(.worker) \(.state | ascii_upcase) rev=\(if (.rev // "") == "" then "-" else .rev end) pane=\($pane)",
      (if (.checks // {}) == {} then empty else "checks=" + ([.checks | to_entries[] | "\(.key):\(.value)"] | join(",")) end),
      (if (.pending // []) == [] then empty else "pending=" + (.pending | join(" | ")) end),
      (if .needs then "needs=" + .needs else empty end),
      "— \(.summary // "") (\(.at | age) ago)" ] | join(" ")' <<<"$json"
}

cmd_read() {
  [ $# -ge 1 ] || usage
  local dir=$1 all=0 cursor='{}' cf w f json seq cur n=0
  [ "${2:-}" = --all ] && all=1
  cf="$dir/status/.cursor.json"
  [ -f "$cf" ] && cursor=$(cat "$cf")
  while IFS= read -r w; do
    [ -n "$w" ] || continue
    f="$dir/status/$w.json"
    [ -f "$f" ] || { echo "$w (no status file)"; continue; }
    json=$(cat "$f")
    seq=$(jq -r '.seq' <<<"$json")
    cur=$(jq -r --arg w "$w" '.[$w] // -1' <<<"$cursor")
    if [ "$all" = 1 ] || [ "$seq" -gt "$cur" ]; then
      format_line "$json" "$(agent_status "$(jq -r '.agent // .worker' <<<"$json")")"
      n=$((n + 1))
    fi
    cursor=$(jq -c --arg w "$w" --argjson s "$seq" '.[$w] = $s' <<<"$cursor")
  done < <(roster_workers "$dir")
  atomic_write "$cf" <<<"$cursor"
  [ "$n" -gt 0 ] || echo "no changes"
}

cmd_tail() {
  [ $# -ge 1 ] || usage
  local dir=$1 lines=3 workers=() w
  shift
  while [ $# -gt 0 ]; do
    case $1 in
      -n) lines=${2:?}; shift 2 ;;
      *) workers+=("$1"); shift ;;
    esac
  done
  if [ "${#workers[@]}" -eq 0 ]; then
    [ -f "$dir/status/roster.json" ] || die "no roster at $dir/status/roster.json (run init first)"
    while IFS= read -r w; do
      [ -n "$w" ] && workers+=("$w")
    done < <(roster_workers "$dir")
  fi
  [ "${#workers[@]}" -gt 0 ] || return 0
  for w in "${workers[@]}"; do
    echo "== $w"
    if [ -f "$dir/status/$w.log" ]; then
      tail -n "$lines" "$dir/status/$w.log" | cut -c1-300
    else
      echo "(no log)"
    fi
  done
}

cmd_stop() {
  [ $# -ge 1 ] || usage
  local pf="$1/status/.watch.pid" pid
  [ -f "$pf" ] || { echo "no watcher"; return; }
  pid=$(cat "$pf")
  if kill "$pid" 2>/dev/null; then echo "stopped watcher $pid"; else echo "watcher $pid not running"; fi
  rm -f "$pf"
}

cmd_watch() {
  [ $# -ge 1 ] || usage
  local dir=$1 interval=15 stall=20 each=0 detach=0 maxh=24
  shift
  while [ $# -gt 0 ]; do
    case $1 in
      --detach) detach=1; shift ;;
      --each) each=1; shift ;;
      --interval) interval=${2:?}; shift 2 ;;
      --stall-min) stall=${2:?}; shift 2 ;;
      --max-hours) maxh=${2:?}; shift 2 ;;
      *) die "unknown option: $1" ;;
    esac
  done
  [ -f "$dir/status/roster.json" ] || die "no roster (run init first)"
  local log="$dir/logs/inbox-watch.log"
  mkdir -p "$dir/logs"
  if [ "$detach" = 1 ]; then
    local args=(watch "$dir" --interval "$interval" --stall-min "$stall" --max-hours "$maxh")
    [ "$each" = 1 ] && args+=(--each)
    # Closed FDs + new session: the caller's turn (omp, codex, claude, pi, agy) returns at once.
    # A user service survives command runners that reap detached descendants.
    if command -v systemd-run >/dev/null && systemctl --user show-environment >/dev/null 2>&1; then
      local env_args=(--setenv="PATH=$PATH")
      if [ -n "${HERDR_SOCKET_PATH:-}" ]; then env_args+=(--setenv="HERDR_SOCKET_PATH=$HERDR_SOCKET_PATH"); fi
      systemd-run --user --collect "${env_args[@]}" --working-directory="$PWD" \
        --property="StandardOutput=append:$log" --property="StandardError=append:$log" \
        bash "$(realpath "$0")" "${args[@]}"
      return
    fi
    local pid=''
    if command -v setsid >/dev/null 2>&1; then
      nohup setsid "${BASH:-bash}" "$0" "${args[@]}" </dev/null >>"$log" 2>&1 &
      pid=$!
    elif command -v python3 >/dev/null 2>&1 && pid=$(python3 -c '
import signal, subprocess, sys
signal.signal(signal.SIGHUP, signal.SIG_IGN)
with open(sys.argv[1], "ab") as logf:
    p = subprocess.Popen(
        sys.argv[2:],
        stdin=subprocess.DEVNULL,
        stdout=logf,
        stderr=subprocess.STDOUT,
        start_new_session=True,
        close_fds=True,
    )
print(p.pid)
' "$log" "${BASH:-bash}" "$0" "${args[@]}" 2>/dev/null); then
      :
    elif command -v perl >/dev/null 2>&1 && pid=$(perl -MPOSIX=setsid -e '
my ($log, @cmd) = @ARGV;
my $pid = fork();
die "fork failed: $!" unless defined $pid;
if ($pid > 0) {
  print "$pid\n";
  exit 0;
}
setsid() or die "setsid failed: $!";
$SIG{HUP} = "IGNORE";
open STDIN, "<", "/dev/null" or die $!;
open STDOUT, ">>", $log or die $!;
open STDERR, ">&STDOUT" or die $!;
POSIX::close($_) for 3..64;
exec @cmd or die "exec failed: $!";
' "$log" "${BASH:-bash}" "$0" "${args[@]}" 2>/dev/null); then
      :
    else
      nohup "${BASH:-bash}" "$0" "${args[@]}" </dev/null >>"$log" 2>&1 &
      pid=$!
    fi
    echo "watcher started (pid $pid, log $log)"
    return
  fi

  local pf="$dir/status/.watch.pid" dl="$dir/status/.watch.delivered" old
  if [ -f "$pf" ]; then
    old=$(cat "$pf")
    if [ "$old" != "$$" ] && kill -0 "$old" 2>/dev/null; then kill "$old" 2>/dev/null || true; fi
  fi
  echo "$$" >"$pf"
  trap '[ "$(cat "'"$pf"'" 2>/dev/null)" = "'"$$"'" ] && rm -f "'"$pf"'"' EXIT
  touch "$dl"
  logp() { printf '%s %s\n' "$(date -Iseconds 2>/dev/null || date)" "$*"; }
  logp "watching $dir (interval ${interval}s, stall ${stall}m, each=$each)"

  # Bash 3.2 lacks associative arrays; keep small per-worker maps and queued items in parallel arrays.
  local idle_keys=() idle_vals=() pane_keys=() pane_vals=()
  local order=() order_msgs=() deadline=$(( $(date +%s) + maxh * 3600 ))
  local orch w f json st st_upper seq needs a now all msg sig nworkers item prev_pane idle_at

  pane_prev_get() {
    local i
    for ((i = 0; i < ${#pane_keys[@]}; i++)); do
      if [ "${pane_keys[$i]}" = "$1" ]; then
        prev_pane=${pane_vals[$i]}
        return 0
      fi
    done
    prev_pane=''
  }

  pane_prev_set() {
    local i
    for ((i = 0; i < ${#pane_keys[@]}; i++)); do
      if [ "${pane_keys[$i]}" = "$1" ]; then
        pane_vals[$i]=$2
        return 0
      fi
    done
    pane_keys+=("$1")
    pane_vals+=("$2")
  }

  idle_since_get() {
    local i
    for ((i = 0; i < ${#idle_keys[@]}; i++)); do
      if [ "${idle_keys[$i]}" = "$1" ]; then
        idle_at=${idle_vals[$i]}
        [ -n "$idle_at" ] && return 0
        return 1
      fi
    done
    idle_at=''
    return 1
  }

  idle_since_set() {
    local i
    for ((i = 0; i < ${#idle_keys[@]}; i++)); do
      if [ "${idle_keys[$i]}" = "$1" ]; then
        idle_vals[$i]=$2
        return 0
      fi
    done
    idle_keys+=("$1")
    idle_vals+=("$2")
  }

  idle_since_unset() {
    local i
    for ((i = 0; i < ${#idle_keys[@]}; i++)); do
      if [ "${idle_keys[$i]}" = "$1" ]; then
        idle_vals[$i]=''
        return 0
      fi
    done
  }

  enqueue() {
    local k=$1 m=$2 existing
    grep -qxF "$k" "$dl" && return 0
    if [ "${#order[@]}" -gt 0 ]; then
      for existing in "${order[@]}"; do
        [ "$existing" = "$k" ] && return 0
      done
    fi
    order+=("$k")
    order_msgs+=("$m")
    logp "queued: $m"
  }

  while :; do
    now=$(date +%s)
    [ "$now" -lt "$deadline" ] || { logp "max lifetime reached; exiting"; exit 0; }
    orch=$(roster_orchestrator "$dir")
    all=1; sig=''; nworkers=0
    while IFS= read -r w; do
      [ -n "$w" ] || continue
      nworkers=$((nworkers + 1))
      f="$dir/status/$w.json"
      [ -f "$f" ] || { all=0; continue; }
      json=$(cat "$f")
      st=$(jq -r '.state' <<<"$json")
      seq=$(jq -r '.seq' <<<"$json")
      needs=$(jq -r '.needs // ""' <<<"$json")
      a=$(agent_status "$(jq -r '.agent // .worker' <<<"$json")")
      sig+="$w:$seq;"
      local claim attempt_dir
      claim=$(jq -r '.claim // empty' <<<"$json")
      attempt_dir="$dir/tasks/$w"
      if [ "$st" = reopened ] && jq -e '.recovered_from and (.recovered_from != "") and .recovery.tree' \
          <<<"$json" >/dev/null && [ ! -f "$attempt_dir/$claim.sent" ]; then
        all=0
        if ! python3 "$(dirname "$0")/herdr-tui-recover.py" "$dir" "$w" "$claim"; then
          enqueue "launch:$w:$claim" "$w replacement startup pending; watcher will retry"
        fi
        continue
      fi
      # A pane held on a permission or trust prompt for two ticks.
      pane_prev_get "$w"
      if [ "$a" = blocked ] && [ "$prev_pane" = blocked ]; then
        enqueue "pane-blocked:$w:$seq" "$w pane is waiting for input (permission prompt?)"
      fi
      pane_prev_set "$w" "$a"
      if [ -n "$needs" ]; then
        st_upper=$(printf '%s' "$st" | LC_ALL=C tr 'a-z' 'A-Z')
        enqueue "needs:$w:$seq" "$w $st_upper needs: $needs"
      fi
      # A missing agent is not settled, even if it last reported complete.
      # Let it use the same delayed missing-pane wake as unfinished agents.
      if [ "$st" = complete ] && [ "$a" != missing ]; then
        if settled "$a"; then
          [ "$each" = 1 ] && enqueue "complete:$w:$seq" "$w COMPLETE rev=$(jq -r '.rev' <<<"$json")"
        else
          all=0  # The live agent is not settled yet.
        fi
        idle_since_unset "$w"
        continue
      fi
      all=0
      if settled "$a" || [ "$a" = missing ]; then
        if ! idle_since_get "$w"; then
          idle_at=$now
          idle_since_set "$w" "$now"
        fi
        if [ $(( now - idle_at )) -ge $(( stall * 60 )) ]; then
          if [ "$a" = missing ]; then
            if [ "$st" != complete ] && jq -e '.recovery.tree and (.recovery.count < 3)' <<<"$json" >/dev/null; then
              local replacement="${w:0:18}-r-${claim:0:10}"
              if "$0" recover "$dir" "$w" "$claim" "$replacement" >/dev/null; then
                logp "automatically reassigned $w to $replacement"
                idle_since_unset "$w"
                continue
              fi
            fi
            enqueue "missing:$w:$seq" "$w agent not found but status=$st; inspect handoff and recovery budget"
          else
            enqueue "stall:$w:$seq" "$w idle ${stall}m+ but status=$st (stalled, interrupted, or forgot to write status)"
          fi
        fi
      else
        idle_since_unset "$w"
      fi
    done < <(roster_workers "$dir")

    if [ "$all" = 1 ] && [ "$nworkers" -gt 0 ]; then
      enqueue "all:$sig" "all $nworkers worker(s) COMPLETE and idle; run gate"
    fi

    if [ "${#order[@]}" -gt 0 ]; then
      a=$(agent_status "$orch")
      if settled "$a"; then
        msg=''
        for item in "${order_msgs[@]}"; do msg+="${msg:+; }$item"; done
        msg="[herdr-inbox] ${#order[@]} update(s): ${msg:0:600}. Run: $0 read $dir"
        if herdr agent prompt "$orch" "$msg" >/dev/null 2>&1; then
          printf '%s\n' "${order[@]}" >>"$dl"
          logp "woke $orch: $msg"
          order=(); order_msgs=()
        else
          logp "prompt to $orch failed; will retry"
        fi
      fi
    fi

    if [ "$all" = 1 ] && grep -qxF "all:$sig" "$dl"; then
      logp "all workers settled and delivered; exiting"
      exit 0
    fi
    sleep "$interval"
  done
}

cmd_gate() {
  [ $# -ge 1 ] || usage
  local dir=$1 rc=0 w f json problems a
  shift
  local workers=("$@")
  if [ "${#workers[@]}" -eq 0 ]; then
    [ -f "$dir/status/roster.json" ] || die "no roster at $dir/status/roster.json (run init first)"
    while IFS= read -r w; do
      [ -n "$w" ] && workers+=("$w")
    done < <(roster_workers "$dir")
  fi
  [ "${#workers[@]}" -gt 0 ] || die "no workers to gate"
  for w in "${workers[@]}"; do
    f="$dir/status/$w.json"
    if [ ! -f "$f" ]; then echo "FAIL $w: no status file"; rc=1; continue; fi
    json=$(cat "$f")
    problems=$(status_problems "$dir" "$json")
    a=$(agent_status "$(jq -r '.agent // .worker' <<<"$json")")
    settled "$a" || problems+="${problems:+$'\n'}agent is $a (still running or unreachable)"
    if [ -z "$problems" ]; then
      echo "OK   $w rev=$(jq -r '.rev' <<<"$json")"
    else
      echo "FAIL $w: $(paste -sd ';' - <<<"$problems" | sed 's/;/; /g')"
      rc=1
    fi
  done
  if [ "$rc" = 0 ]; then
    echo "gate: ready (${#workers[@]} worker(s))"
  else
    echo "gate: NOT ready — ask the failing workers what remains"
  fi
  return "$rc"
}

main() {
  [ $# -ge 1 ] || usage
  local cmd=$1
  shift
  case $cmd in
    init|write|reopen|recover|arm|step|gate)
      [ $# -ge 1 ] || usage
      if [ "$cmd" = init ]; then mkdir -p "$1/status"; fi
      [ -d "$1/status" ] || die "no status dir under $1 (orchestrator runs init)"
      set -- "$(cd -- "$1" && pwd -P)" "${@:2}"
      exec 9>>"$1/status/.claims.lock"
      python3 -c 'import fcntl; fcntl.flock(9, fcntl.LOCK_EX)'
      ;;
  esac
  case $cmd in
    init) cmd_init "$@" ;;
    write) cmd_write "$@" ;;
    reopen) cmd_reopen "$@" ;;
    recover) cmd_recover "$@" ;;
    arm) cmd_arm "$@" ;;
    step) cmd_step "$@" ;;
    read) cmd_read "$@" ;;
    tail) cmd_tail "$@" ;;
    watch) cmd_watch "$@" ;;
    stop) cmd_stop "$@" ;;
    gate) cmd_gate "$@" ;;
    -h|--help|help) usage ;;
    *) die "unknown command: $cmd" ;;
  esac
}

main "$@"
