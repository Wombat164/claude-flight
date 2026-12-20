#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# flight-doctor -- one-shot "fix my flight session". Run with NO args.
# Does, in order: ensure alive -> accept trust prompt -> heal harmless gates ->
# report a waiting MUTATION gate -> recover a WEDGED "Waiting..." tool call
# (kill+resume) -> bust a STALLED spinner (Escape, then kill+resume if needed)
# -> detect a silently-DROPPED Remote Control channel (process alive but the
# websocket died on idle) via the socket table and kill+resume it
# -> print status + app URL. All recovery is lossless (resume-pin).
#
# Usage:
#   flight-doctor                 # diagnose + auto-fix everything safe, then report
#   flight-doctor --status        # read-only: report state, change nothing
#   flight-doctor --selftest      # read-only drift canary: health + TUI-drift checks
# Configuration -- all site-specific values come from env vars or an optional
# config file (see flight-doctor.conf.example); the defaults below are generic
# so this script is publishable as-is. Tunables (env or config file):
#   FLIGHT_SESSION (default flight)          tmux session name (local target)
#   FLIGHT_RC_LABEL / FLIGHT_HOST            remote-control name in the Claude Code
#                                            web/desktop UI (default <session>-<host>-<user>)
#   FLIGHT_LAUNCHER                          respawn launcher
#   FLIGHT_NTFY_URL                          ntfy topic for alerts (empty = off)
#   FLIGHT_CONF                              config path override (/dev/null = none)
#   FLIGHT_STALL_SECS      (default 180)     spinner age before it counts stalled
#   FLIGHT_LOG / _MAX_BYTES / _KEEP_LINES    event log path + rotation bounds
#   FLIGHT_HEARTBEAT_SECS  (default 3600)    min gap between "all healthy" lines
#   FLIGHT_ALERT_COOLDOWN_SECS (default 1800) per-key alert rate limit
#   FLIGHT_FLAP_MAX / _WINDOW  (3 / 1800)    restart-loop circuit breaker
#                                            (also caps RELAUNCHES of a dying session)
#   FLIGHT_ESCALATION_COOLDOWN_SECS (21600)  alert cooldown for breaker escalations
#   FLIGHT_SCOPE_LAUNCH  (auto|1|0)          relaunch via systemd-run --scope so the
#                                            tmux server survives this service run
#                                            (auto = only when run by systemd)
#   FLIGHT_RESUME_FILE                       resume-pin path (shared with the launcher)
#   FLIGHT_APPROVE  (off|pane, default off)  who answers a routine permission gate
#   FLIGHT_WORKDIR                           folder the session runs in (launcher)
#   FLIGHT_HEARTBEAT_URL                     dead man's switch: a GET per completed run
#   FLIGHT_LOCK_STALE_SECS / FLIGHT_PASS_STALE_SECS (600 / 600)  watchdog-stuck limits
#   FLIGHT_MENU_MAX_MOVES / FLIGHT_MENU_TAIL_LINES (4 / 2)       menu reading limits
#   FLIGHT_RULE_RE / FLIGHT_WAITING_RE       the rule line that opens a dialog; the
#                                            wedged status line
set -uo pipefail
export XDG_RUNTIME_DIR="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}"
# The native installer puts `claude` in ~/.local/bin, which the systemd --user
# manager does NOT have on PATH. Without this, every `command -v claude` here
# misses under the timer -- and auth_ok() fails OPEN, so the auth-hold and the
# auth-aware crash-loop branch silently never fire. That is precisely the failure
# that masked an expired credential for days. Same hardening as the launcher.
case ":$PATH:" in *":$HOME/.local/bin:"*) : ;; *) export PATH="$HOME/.local/bin:$PATH" ;; esac
# Source an optional site config before applying defaults (first readable wins).
# Set FLIGHT_CONF=/dev/null to skip it (the test harness does this).
for _c in "${FLIGHT_CONF:-}" "$HOME/.config/flight-doctor.conf" "/etc/flight-doctor.conf"; do
  # shellcheck source=/dev/null
  [ -n "$_c" ] && [ -r "$_c" ] && { . "$_c"; break; }
done
SESSION="${FLIGHT_SESSION:-${RC_NAME:-flight}}"   # tmux session name (local target); RC_NAME honored for back-compat
# tmux target GOTCHA (learned the hard way): use the PLAIN session name for pane
# ops (capture-pane / send-keys / display-message). The exact-match form "=NAME"
# is valid for `has-session` but resolves to NOTHING as a pane target, so
# capture-pane silently returns an empty pane -> the watchdog goes BLIND (can't
# see or accept the trust prompt / gates, so the session sticks unprimed and never
# registers as an available RC session). Never prefix a pane target with "=".
FLIGHT_HOST="${FLIGHT_HOST:-$(hostname -s 2>/dev/null || hostname)}"
# The `claude --remote-control` name shown in the Claude Code web/desktop session
# list -- host/user-aware so deployments on different boxes are distinguishable.
# Defaults to <session>-<host>-<user>; override the whole label with
# FLIGHT_RC_LABEL, or just the host component with FLIGHT_HOST.
RC_LABEL="${FLIGHT_RC_LABEL:-${SESSION}-${FLIGHT_HOST}-$(id -un)}"
FLIGHT_ID="$RC_LABEL"   # alerts/status identity == the RC name (host+user aware)
LAUNCHER="${FLIGHT_LAUNCHER:-$HOME/.local/bin/flight-claude.sh}"
STALL_SECS="${FLIGHT_STALL_SECS:-180}"
STATE_DIR="${FLIGHT_STATE_DIR:-$HOME/.local/state/flight}"
HOOK_DIR="$STATE_DIR/hooks"   # where the hook receiver (flight-notify.sh) writes sentinels
LOG="${FLIGHT_LOG:-$STATE_DIR/flight-doctor.log}"
HB_FILE="$STATE_DIR/doctor.heartbeat"
LOG_MAX_BYTES="${FLIGHT_LOG_MAX_BYTES:-262144}"
LOG_KEEP_LINES="${FLIGHT_LOG_KEEP_LINES:-2000}"
HEARTBEAT_SECS="${FLIGHT_HEARTBEAT_SECS:-3600}"
# ntfy alerting for CRITICAL events only. Empty by default -> alerts disabled
# until a topic is set via FLIGHT_NTFY_URL (env or config file).
ALERT_URL="${FLIGHT_NTFY_URL:-${NTFY_URL:-}}"
ALERT_COOLDOWN_SECS="${FLIGHT_ALERT_COOLDOWN_SECS:-1800}"
FLAP_MAX="${FLIGHT_FLAP_MAX:-3}"          # max kill+resumes within the window...
FLAP_WINDOW="${FLIGHT_FLAP_WINDOW:-1800}" # ...before the circuit breaker trips
# Breaker-escalation alerts repeat far less often than routine alerts: once the
# breaker holds, every subsequent run hits it, and a 30-min cooldown would still
# drip ~48 alerts/day for days (lived experience). Default 6h.
ESCALATION_COOLDOWN_SECS="${FLIGHT_ESCALATION_COOLDOWN_SECS:-21600}"
# Who answers a routine permission gate: off (default) = nobody but you; pane =
# the watchdog, by reading the screen (rules M1-M7 below). Off by default since
# 0.3.0: Claude Code's own auto mode and permission rules decide from the command
# itself, which a screen reader cannot do. Anything but "pane" means off.
APPROVE="${FLIGHT_APPROVE:-off}"
# Crash-loop corroboration: how young the inner claude must be for a pane full of
# wrapper exit banners to count as a live loop rather than text on screen.
CRASHLOOP_YOUNG_SECS="${FLIGHT_CRASHLOOP_YOUNG_SECS:-90}"
# Resume-pin path -- shared contract with flight-claude.sh (launcher reads it).
RESUME_FILE="${FLIGHT_RESUME_FILE:-$HOME/.local/state/flight-resume}"
# Claude Code CLI version this was last validated against. Detection keys off the
# CLI's behavior + (undocumented) TUI strings, so a release can change them --
# bump this after re-validating on upgrade. The MODEL is irrelevant: the watchdog
# operates below the model layer and never inspects which model the session runs.
# shellcheck disable=SC2034  # consumed by the planned --selftest drift canary
TESTED_CC_VERSION="2.1.220"   # re-validated 2026-07-28: trust prompt + RC registration observed live; gate/spinner fixtures unchanged
# --- portability shims: Linux/GNU is the primary target; these keep macOS working
# WITHOUT changing the Linux path (the GNU/ss/flock branch is identical to before,
# so Linux behaviour cannot regress). ---
# IS_MAC: 1 on macOS. Env-overridable so the test harness can force the Linux
# (ss/flock) path deterministically even when running on a macOS CI runner.
if [ -z "${IS_MAC:-}" ]; then
  case "$(uname -s 2>/dev/null)" in Darwin) IS_MAC=1 ;; *) IS_MAC=0 ;; esac
fi
# file mtime as epoch seconds: GNU `stat -c %Y`, BSD (macOS) `stat -f %m` fallback.
_mtime(){ stat -c %Y "$1" 2>/dev/null || stat -f %m "$1" 2>/dev/null || echo 0; }
# CATASTROPHIC-ONLY hold-list (user policy: routine yes, catastrophic no).
# Everything NOT matching here is auto-approved (builds, render, podman run,
# sudo rm of /tmp, kubectl get/delete pod, file writes, etc). Only the
# irreversible/system-or-cluster-destroying ops below are held for a human.
# Built in classes so it stays readable; matched against a WRAP-JOINED pane
# (pane_j) so a long command cannot evade a token by splitting across rows.
# General rm -rf under /home/* is still auto-approved EXCEPT the load-bearing
# dirs below (repos / .ssh / .claude / .config / .local). Writes to any
# protected paths are additionally subject to whatever write-guard hooks you add.
# Regex-escape the running user's $HOME so the load-bearing-home rule works
# wherever home actually lives (Linux /home, macOS /Users, or a non-standard
# path), not just /home. Generic /home/<any> and /Users/<any> are kept as
# fallbacks to also guard OTHER users' homes.
HOME_RE="$(printf '%s' "$HOME" | sed 's/[^a-zA-Z0-9_/-]/\\&/g')"
MUTATION_RE=''
MUTATION_RE+='rm([[:space:]]+-[^[:space:]]+)*[[:space:]]+(-[a-zA-Z]*r[a-zA-Z]*|--recursive)([[:space:]]+-[^[:space:]]+)*[[:space:]]+(/([[:space:])*]|$)|/(etc|var|usr|bin|sbin|lib|lib64|boot|root|opt|srv|dev|proc|sys|run)([/[:space:])*]|$))'  # recursive rm of a system root (flag-order/EOL tolerant; quotes stripped at match)
MUTATION_RE+="|rm([[:space:]]+-[^[:space:]]+)*[[:space:]]+(-[a-zA-Z]*r[a-zA-Z]*|--recursive)([[:space:]]+-[^[:space:]]+)*[[:space:]]+(${HOME_RE}|~|/home/[^/ ]+|/Users/[^/ ]+)/(repos|\\.ssh|\\.claude|\\.config|\\.local)"  # recursive rm of load-bearing home dirs (real HOME + /home,/Users fallbacks)
MUTATION_RE+="|rm([[:space:]]+-[^[:space:]]+)*[[:space:]]+(-[a-zA-Z]*r[a-zA-Z]*|--recursive)([[:space:]]+-[^[:space:]]+)*[[:space:]]+(~|\\\$HOME|\\\$\\{HOME\\}|${HOME_RE})/?([[:space:])*]|\$)"  # rm -rf of the WHOLE home (~, \$HOME, \${HOME}, or real HOME) -- Auto Mode hard-deny
MUTATION_RE+='|k3s[ -](uninstall|killall)|kubeadm[[:space:]]+reset|cilium[[:space:]]+uninstall'                            # cluster teardown
MUTATION_RE+='|kubectl[[:space:]]+delete[[:space:]]+(namespace|ns|node|pv|pvc|persistentvolume)|helm[[:space:]]+(uninstall|delete)'  # k8s object destruction
MUTATION_RE+='|\breboot\b|\bshutdown\b|\bpoweroff\b|\bhalt\b'                                                              # host power
MUTATION_RE+='|\bmkfs|\bwipefs|\bsgdisk|\bparted\b|\bfdisk\b|\bshred\b|\bdd[[:space:]]+(if=|[^|]*of=/dev/)'                 # disk / filesystem
MUTATION_RE+='|ufw[[:space:]]+(reset|disable)|iptables[[:space:]]+-F|nft[[:space:]]+flush|ip[[:space:]]+link[[:space:]]+set[^|]*down'  # network lockout
MUTATION_RE+='|(hcloud|aws|gcloud|doctl|az|hetzner)[^|]*(delete|destroy|terminate|rebuild)'                                # cloud infra destruction
MUTATION_RE+='|(podman|docker)[[:space:]]+(system|volume)[[:space:]]+prune'                                                # mass container/volume prune
MUTATION_RE+='|chmod[[:space:]]+-[a-zA-Z]*R[^|]*[[:space:]]/|chown[[:space:]]+-[a-zA-Z]*R[^|]*[[:space:]]/'                 # recursive perms from root
MUTATION_RE+='|git[[:space:]]+reset[[:space:]]+--hard|git[[:space:]]+clean[[:space:]]+-[a-zA-Z]*f|\bgit[[:space:]]+push|\bbw[[:space:]]+delete'  # data-loss git / secrets
MUTATION_RE+='|git[[:space:]]+checkout[[:space:]]+(--[[:space:]]+)?\.|git[[:space:]]+restore[[:space:]]+\.|git[[:space:]]+stash[[:space:]]+(drop|clear)|git[[:space:]]+commit[[:space:]]+[^|]*--amend'  # more data-loss git (Auto Mode block list)
MUTATION_RE+='|(curl|wget)[^|]*\|[[:space:]]*(sudo[[:space:]]+)?(ba)?sh'                                                    # pipe-to-shell remote exec
MUTATION_RE+='|(tofu|terraform)[[:space:]]+destroy|ansible[^|]*(destroy|reset|wipe)'                                       # IaC destroy
MUTATION_RE+='|apt[a-z-]*[[:space:]]+purge|snap[[:space:]]+remove'                                                         # package purge
MUTATION_RE+='|\bgit([[:space:]]+(-[Cc][[:space:]]*[^[:space:]]+|--[a-z-]+(=[^[:space:]]+)?))+[[:space:]]+(push|reset[[:space:]]+--hard|clean[[:space:]]+-[a-zA-Z]*f)'  # git with options before the verb (git -C dir push)
MUTATION_RE+='|kubectl[^|;&]*[[:space:]]delete[[:space:]]+(-|[^p[:space:]-]|p[^o])|kubectl[^|;&]*[[:space:]]delete[^|;&]*[[:space:]](--all|-A)([[:space:]]|$)'  # any delete but a named pod; anything with --all
MUTATION_RE+='|(tofu|terraform)[[:space:]]+(apply|plan)[^|;&]*-destroy'                                                    # destroy by flag
MUTATION_RE+='|rm([[:space:]]+-[^[:space:]]+)*[[:space:]]+(-[a-zA-Z]*r[a-zA-Z]*|--recursive)([[:space:]]+-[^[:space:]]+)*[[:space:]]+/[^/[:space:]]*/?([[:space:])*;&|]|$)'  # rm -r of ANY top-level path, globs included (/home, /mnt, /e*)
MUTATION_RE+='|\bfind[[:space:]]+/([^/[:space:]]*/?)?[[:space:]][^|;&]*-(delete|exec[[:space:]]+rm)([[:space:]]|$)'                           # find / ... -delete
MUTATION_RE+='|rm([[:space:]]+-[^[:space:]]+)*[[:space:]]+(-[a-zA-Z]*r[a-zA-Z]*|--recursive)([[:space:]]+-[^[:space:]]+)*[[:space:]]+/(mnt|media|srv|data|backups?)/[^/[:space:]]*/?([[:space:])*;&|]|$)'  # a whole mount or service tree
# Extend the catastrophic denylist WITHOUT editing this script -- the built-ins
# above are curated defaults; yours will differ. Both sources are OR'd in:
#   FLIGHT_MUTATION_EXTRA  -- a single ERE of |-separated alternatives (env/config)
#   FLIGHT_DENYLIST_FILE   -- a file (default ~/.config/flight-denylist), one ERE
#                             per line; blank lines and # comments ignored.
[ -n "${FLIGHT_MUTATION_EXTRA:-}" ] && MUTATION_RE+="|${FLIGHT_MUTATION_EXTRA}"
_dl="${FLIGHT_DENYLIST_FILE:-$HOME/.config/flight-denylist}"
if [ -r "$_dl" ]; then
  while IFS= read -r _line || [ -n "$_line" ]; do
    case "$_line" in ''|'#'*|[[:space:]]*'#'*) continue;; esac
    _line="${_line#"${_line%%[![:space:]]*}"}"   # strip leading whitespace
    MUTATION_RE+="|$_line"
  done < "$_dl"
fi
# spinner time annotation, e.g.  "...… (9m 15s · ↓ 15.9k tokens)"
SPIN_RE='…[[:space:]]*\(([0-9]+m[[:space:]]*)?[0-9]+s'
# ANY approval gate (Bash "Do you want to proceed?", Edit/Write "create X?",
# "make this edit?", etc) shows the highlighted "1. Yes" menu cursor. Match that
# rather than the per-tool question text, so all gate types are handled.
GATE_RE='(❯|>)[[:space:]]*1\.[[:space:]]+Yes'
# Two-signal corroboration for AUTO-APPROVE (claude-yolo lesson): a real,
# approve-able gate has the cursor AND a "2. No" option or a permission/tool
# keyword. Requiring a second signal stops a stray "1. Yes" in tool output or a
# document from triggering a false approval. (The catastrophic HOLD path stays
# broad -- it fires on the gate sentinel OR GATE_RE, since holding is always safe.)
GATE_NO_RE='(❯|>|[[:space:]])[[:space:]]*2\.[[:space:]]+No'
GATE_KW_RE='want to proceed|wants to (run|execute|create|edit|make)|permission|allow once|Do you want|make this edit'
# Claude Code collapses long content behind "(ctrl+o to expand)". NEVER auto-approve
# while a gate's content is collapsed -- the denylist would be blind to a command
# hidden in the collapsed region. Expand (Ctrl+O) and re-read before deciding.
COLLAPSE_RE='ctrl\+o to expand'
WAITING_RE='^[[:space:]]*[^[:alnum:][:space:]]?[[:space:]]*Waiting(…|\.\.\.)?[[:space:]]*$'; [ -n "${FLIGHT_WAITING_RE:-}" ] && WAITING_RE="$FLIGHT_WAITING_RE"
# Login / auth / billing failures that a RESTART CANNOT FIX -- hold for a human
# instead of kill+resume thrash. Kept tight to Claude Code's own UI strings so a
# session legitimately working on auth-related code does not trip it.
AUTH_RE='Please run /login|/login to (continue|authenticate)|Invalid API key[^|]*/login|OAuth token (has )?expired|Credit balance is too low|authentication (token|credentials)[^.]*expired'
RO="${1:-}"
HEALED=0

say(){ printf '%s\n' "$*"; }
pane(){ tmux capture-pane -t "$SESSION" -p 2>/dev/null; }
# Pane capture with wrapped lines JOINED (-J). A command wider than the pane
# otherwise splits across rows and a dangerous token can straddle the wrap,
# evading MUTATION_RE/AUTH_RE. Use this -- NOT pane() -- for any SECURITY match.
# (Kept separate from pane() so the stall "frozen frame" diff is unaffected.)
pane_j(){ tmux capture-pane -t "$SESSION" -p -J 2>/dev/null; }
# Wrap-joined pane with quotes stripped -- for the catastrophic match, so a
# quoted target (rm -rf "/etc") cannot evade the denylist.
pane_cmd(){ pane_j | tr -d "\"'"; }
# Does the denylist match this text, read as ONE command? tmux joins only the rows
# it wrapped itself (-J); a TUI that wraps its own text writes real line breaks, so
# a command can sit on two rows ("... rm -rf" / "/etc ...") and no single row
# matches. So match three readings: row by row, rows joined by a space (wrapped at
# a word), and each pair of rows glued together (a token cut in two). More holds,
# never fewer.
deny_hit(){ # deny_hit TEXT
  local t j line i n=0
  local -a R=()
  t="$(tr -d "\"'" <<<"$1")"
  grep -qiE "$MUTATION_RE" <<<"$t" && return 0
  while IFS= read -r line; do
    line="$(sed -e 's/^[[:space:]│|]*//' -e 's/[[:space:]│|]*$//' -e 's/[[:space:]]*\\$//' <<<"$line")"   # also a trailing \ (line continuation)
    [ -n "$line" ] && { R[n]="$line"; n=$((n+1)); }
  done <<<"$t"
  [ "$n" -gt 1 ] || return 1
  j="${R[*]}"
  grep -qiE "$MUTATION_RE" <<<"$j" && return 0
  # one junction at a time glued without a space; the others keep theirs, so the
  # word boundaries elsewhere in the command stay intact
  for ((i=1; i<n; i++)); do
    j="${R[*]:0:i}${R[*]:i}"
    grep -qiE "$MUTATION_RE" <<<"$j" && return 0
  done
  return 1
}
# Resolve the flight claude pid. Anchored to the FULL invocation AND filtered by
# comm=claude, so a stray process whose cmdline merely contains the pattern (an
# editor, a grep, this very script) can never be selected and killed.
# Resolve OUR claude pid by the remote-control label, then confirm comm==claude.
# The comm filter is load-bearing: NEVER kill by `pkill -f "<label>"` -- that
# pattern also matches the watchdog's (or any shell's) OWN command line containing
# the label, so a pattern-kill can take out the killer itself. Always kill by the
# pid this returns (lesson learned: a self-matching pkill killed the operator's shell).
flightpid(){
  local pid args
  for pid in $(pgrep -f "claude --remote-control $RC_LABEL" 2>/dev/null); do
    # comm is "claude" on Linux, "node" / a full path on macOS -- accept either, reject shells.
    case "$(basename "$(ps -o comm= -p "$pid" 2>/dev/null)" 2>/dev/null)" in claude|node) : ;; *) continue ;; esac
    # pgrep -f is a SUBSTRING match, so RC_LABEL=flight also matches a
    # flight-web01-deploy cmdline. Anchor to a COMPLETE token: the label must be
    # followed by a space (the next arg) or be the exact end of the command line.
    args="$(ps -o args= -p "$pid" 2>/dev/null)"
    case "$args" in
      *"--remote-control $RC_LABEL "*|*"--remote-control $RC_LABEL") echo "$pid"; return ;;
    esac
  done
}
# spinner elapsed in seconds, or nothing if no spinner is running
spinner_elapsed(){
  local t mins secs
  t="$(pane | grep -oE "$SPIN_RE" | head -1)" || true
  [ -z "$t" ] && return 0
  mins="$(grep -oE '[0-9]+m' <<<"$t" | head -1 | tr -d 'm')"; mins="${mins:-0}"
  secs="$(grep -oE '[0-9]+s' <<<"$t" | head -1 | tr -d 's')"; secs="${secs:-0}"
  echo $((mins*60+secs))
}
# pane with the animated spinner line + bottom hint stripped -> the real content
content_sig(){ pane | grep -vE "$SPIN_RE|esc to interrupt"; }
kids_of(){ ps --ppid "$1" -o pid= 2>/dev/null | grep -c .; }
# Second signal for the crash-loop detector. The wrapper's exit banner is plain
# pane text, so ANY view of the launcher source (this repo gets developed inside
# a flight session) puts it on screen and would false-fire a "/login needed"
# alert. A real loop also shows structurally: claude is either gone or was just
# (re)started. Fail open when the age is unavailable (BSD ps has no `etimes`) so
# a platform without it behaves as before.
claude_young_or_absent(){
  local P age
  P="$(flightpid)"; [ -n "$P" ] || return 0
  age="$(ps -o etimes= -p "$P" 2>/dev/null | tr -cd '0-9')"
  [ -n "$age" ] || return 0
  [ "$age" -lt "$CRASHLOOP_YOUNG_SECS" ]
}

# Is the Anthropic API reachable at all? Any HTTP status (even 401/405) proves
# reachability; only a timeout / connection failure (code 000) means an outage
# or lost egress. Lets the healers avoid futile kill+resume thrash when the
# fault is upstream rather than in the session. No curl -> assume reachable.
# ---- hook sentinels (optional, sentinel-first detection) --------------------
# The hook receiver (hooks/flight-notify.sh, wired via FLIGHT_SETTINGS) writes
# atomic sentinel files from Claude Code's lifecycle events -- STRUCTURED truth,
# immune to TUI restyling and pane-content injection. Consumers degrade
# gracefully: with the hook layer off the files are absent and flight-doctor
# falls back to pane-scraping, so this is purely ADDITIVE.
sentinel_fresh(){ # sentinel_fresh NAME MAXAGE_SECS  -> true if file exists & newer
  local f="$HOOK_DIR/$1"; [ -f "$f" ] || return 1
  local now mt; now="$(date +%s)"; mt="$(_mtime "$f")"
  [ $(( now - ${mt:-0} )) -le "$2" ]
}
# Classify a fresh StopFailure sentinel: auth | outage | "" (none/stale). The
# receiver records `error` + `last_assistant_message`; auth/billing failures need
# a human (hold), server/overload errors are an outage (hold, do not restart).
apifail_kind(){
  sentinel_fresh apifail "${FLIGHT_APIFAIL_TTL:-120}" || { echo ""; return; }
  if grep -qiE 'auth|login|credential|api[_ -]?key|oauth|forbidden|401|403|credit|billing|balance' "$HOOK_DIR/apifail" 2>/dev/null
  then echo auth; else echo outage; fi
}
# A permission gate is waiting -- by the Notification(permission_prompt) hook
# sentinel (deterministic) OR the pane GATE_RE glyph (fallback). Sentinel-first
# makes gate detection robust to a TUI restyle of the menu cursor.
gate_pending(){ sentinel_fresh gate.pending "${FLIGHT_GATE_TTL:-120}"; }
# A CONFIRMED, approve-able gate: the cursor AND a second signal (a No option or a
# permission/tool keyword), OR the deterministic hook sentinel. Used for the
# auto-APPROVE decision so a bare "1. Yes" in content can't trigger one.
gate_confirmed(){ # gate_confirmed "$pane"
  gate_pending && return 0
  grep -qE "$GATE_RE" <<<"$1" && { grep -qE "$GATE_NO_RE" <<<"$1" || grep -qiE "$GATE_KW_RE" <<<"$1"; }
}
# ---- menus: the model ---------------------------------------------------------
# A menu is answered by what is HIGHLIGHTED, never by position. Its layout is the
# TUI's to change: a trust prompt whose first option was "Yes" became an arrow
# list opening on "No, exit", and a blind `1` + Enter then told the session to
# exit while the log said "accepted". The rules (docs: explanation/menu-model.md;
# bin/flight-doctor.fuzz.test.sh holds them against a simulated menu):
#   M1  one capture decides: the highlight, the wanted option and the denylist
#       are all read from the SAME capture, the last one before a key.
#   M2  the menu is the unbroken block of lines around the wanted option. It must
#       be at least two lines, hold exactly one highlighted line and the wanted
#       option exactly once;
#       anything else is unreadable and gets NO key.
#       The menu is the last thing on screen: nothing menu-like below it.
#   M3  the only keys are Down, Up and one Enter. Never a digit, never text.
#   M4  every move is checked: the highlight must come exactly one line closer.
#       A key that did something else ends the attempt, without an Enter.
#   M5  Enter is sent only while the highlight is on the wanted option.
#   M7  a permission gate is confirmed only when its whole request is on screen:
#       the rule line that opens the dialog is visible above the menu, nothing in
#       it is folded away, and the denylist clears it read as one command.
#   M6  success is logged by the caller only after this returns 0; for a prompt
#       that must disappear (STILL_RE) that means it was seen gone.
# Option lines are anchored at the line start (after an optional box edge and the
# selector), so the same words inside a command or a document are not an option.
MENU_PFX='^[[:space:]│|]*'
SEL_RE="${MENU_PFX}(❯|>)[[:space:]]+[^[:space:]]"
BLANK_RE="${MENU_PFX}\$"
OPT_TRUST_RE="${MENU_PFX}((❯|>)[[:space:]]+)?([0-9]+\\.[[:space:]]+)?Yes, I trust"
OPT_YES_RE="${MENU_PFX}((❯|>)[[:space:]]+)?1\\.[[:space:]]+Yes"
MENU_MAX_MOVES="${FLIGHT_MENU_MAX_MOVES:-4}"
MENU_TAIL_LINES="${FLIGHT_MENU_TAIL_LINES:-2}"
OPTLIKE_RE="${MENU_PFX}[0-9]+\.[[:space:]]"
# The rule line that opens a dialog (a run of line-drawing characters).
RULE_RE='^[[:space:]]*[─━═╭┌╌-]{8,}'; [ -n "${FLIGHT_RULE_RE:-}" ] && RULE_RE="$FLIGHT_RULE_RE"
# menu_read CAPTURE WANT_RE -> 0 and M_HL / M_WL (line numbers) when the menu is
# readable per M2; 1 and M_WHY otherwise.
menu_read(){
  local want="$2" line i=0 n b0 b1 hc=0 wc=0 tail_n=0
  local -a L=()
  M_HL=""; M_WL=""; M_WHY=""; M_CLASS=absent; M_TOP=""; M_FRAME=""
  while IFS= read -r line || [ -n "$line" ]; do i=$((i+1)); L[i]="$line"; done <<<"$1"
  n=$i
  for ((i=n; i>=1; i--)); do [[ ${L[i]} =~ $want ]] && { M_WL=$i; break; }; done
  [ -n "$M_WL" ] || { M_WHY="the wanted option is not on screen"; return 1; }
  b0=$M_WL; while [ "$b0" -gt 1 ] && ! [[ ${L[b0-1]} =~ $BLANK_RE ]]; do b0=$((b0-1)); done
  b1=$M_WL; while [ "$b1" -lt "$n" ] && ! [[ ${L[b1+1]} =~ $BLANK_RE ]]; do b1=$((b1+1)); done
  # M2b: the menu is the LAST thing on screen. Below it: at most MENU_TAIL_LINES
  # lines (a key hint), none of them option-like. Otherwise text that merely looks
  # like a menu (printed by a command, quoted in a document) could be read as the
  # menu while the real one, below it, takes the Enter.
  for ((i=b1+1; i<=n; i++)); do
    [[ ${L[i]} =~ $BLANK_RE ]] && continue
    tail_n=$((tail_n+1))
    if [[ ${L[i]} =~ $SEL_RE ]] || [[ ${L[i]} =~ $OPTLIKE_RE ]]; then M_WHY="another menu-like line below the menu"; return 1; fi
  done
  [ "$tail_n" -le "$MENU_TAIL_LINES" ] || { M_WHY="$tail_n lines below the menu (limit $MENU_TAIL_LINES): it is not the last thing on screen"; return 1; }
  [ "$b1" -gt "$b0" ] || { M_WHY="the wanted option stands alone (a menu has at least two lines)"; return 1; }
  for ((i=b0; i<=b1; i++)); do
    [[ ${L[i]} =~ $SEL_RE ]] && { hc=$((hc+1)); M_HL=$i; }
    [[ ${L[i]} =~ $want ]] && wc=$((wc+1))
  done
  # From here on a menu IS there, as the last thing on screen; what remains can
  # only make it unclear. (absent = no such prompt here; unclear = a person looks.)
  M_CLASS=unclear
  # The request the menu asks about: from the rule line that opens the dialog down
  # to the menu. No rule line above the menu = its top is not on screen.
  for ((i=b0; i>=1; i--)); do [[ ${L[i]} =~ $RULE_RE ]] && { M_TOP=$i; break; }; done
  for ((i=${M_TOP:-1}; i<=b1; i++)); do M_FRAME+="${L[i]}"$'\n'; done
  [ "$wc" -eq 1 ] || { M_WHY="the wanted option appears $wc times in the menu"; return 1; }
  [ "$hc" -eq 1 ] || { M_WHY="$hc highlighted lines in the menu (need exactly 1)"; return 1; }
  i=$(( M_WL - M_HL )); [ "$i" -lt 0 ] && i=$(( -i ))
  [ "$i" -le "$MENU_MAX_MOVES" ] || { M_WHY="the highlight is $i lines from the wanted option (limit $MENU_MAX_MOVES)"; return 1; }
  M_CLASS=ok
  return 0
}
# The trust prompt is on screen (readable or not). Words alone do not count: the
# phrase appears whenever someone reads this script or its docs in the session.
trust_prompt(){ menu_read "$1" "$OPT_TRUST_RE" || [ "$M_CLASS" = unclear ]; }
# What kind of permission gate is on screen, from ONE capture. Sets G_STATE:
#   none          no gate menu here
#   routine       readable, whole, and clear of the denylist -> may be confirmed
#   catastrophic  the request matches the denylist -> held, alerted
#   partial       the top of the request is not on screen: the watchdog cannot see
#                 what it would approve -> held
#   collapsed     part of the request is folded away -> expand once, else held
#   unclear       a gate, but its menu cannot be read by the rules -> held
gate_assess(){
  G_STATE=none; G_WHY=""
  if ! menu_read "$1" "$OPT_YES_RE"; then
    [ "$M_CLASS" = unclear ] && gate_confirmed "$1" && { G_STATE=unclear; G_WHY="$M_WHY"; }
    return 0
  fi
  gate_confirmed "$1" || return 0
  # The denylist reads the whole screen, not only the rows under the nearest
  # rule-like line: a line of dashes INSIDE the request (a heredoc, a YAML
  # separator) would otherwise hide the command above it.
  if deny_hit "$1"; then G_STATE=catastrophic; G_WHY="the screen shows a command on the denylist"; return 0; fi
  if [ -z "$M_TOP" ]; then G_STATE=partial; G_WHY="the top of the request is not on screen"; return 0; fi
  if grep -qiE "$COLLAPSE_RE" <<<"$M_FRAME"; then G_STATE=collapsed; G_WHY="part of the request is folded away"; return 0; fi
  G_STATE=routine
}
#   confirm_option NAME WANT_RE [STILL_RE] [deny]
#     STILL_RE  the prompt must be gone afterwards, or it is not a success
#     deny      the deciding capture must also clear the denylist (permission gates)
#   returns 0 = confirmed; 1 = nothing confirmed (reason logged as NAME_unread,
#   NAME_drift or NAME_stuck); 2 = the deciding capture hit the denylist.
confirm_option(){
  local name="$1" want="$2" still="${3:-}" deny="${4:-}" p d="" expect="" moves=0
  while :; do
    p="$(pane_j)"
    if ! menu_read "$p" "$want"; then
      logev WARN "${name}_unread" "menu not readable ($M_WHY) -> no key sent"; return 1
    fi
    if [ "$deny" = deny ]; then
      if deny_hit "$p"; then
        logev WARN "${name}_changed" "the screen now shows a catastrophic-looking command -> not confirming"; return 2
      fi
      if [ -z "$M_TOP" ] || grep -qiE "$COLLAPSE_RE" <<<"$M_FRAME"; then
        logev WARN "${name}_partial" "the request is not on screen in full -> not confirming"; return 1
      fi
    fi
    d=$(( M_WL - M_HL ))
    if [ -n "$expect" ] && [ "$d" != "$expect" ]; then
      logev WARN "${name}_drift" "a move key did not move the highlight as predicted (offset $d, expected $expect) -> no confirm sent"
      return 1
    fi
    if [ "$d" -eq 0 ]; then
      tmux send-keys -t "$SESSION" Enter; sleep "${FLIGHT_CONFIRM_WAIT:-3}"
      if [ -n "$still" ] && grep -qE "$still" <<<"$(pane_j)"; then
        logev WARN "${name}_stuck" "confirmed the highlighted option but the prompt is still there"; return 1
      fi
      return 0
    fi
    if [ "$moves" -ge "$MENU_MAX_MOVES" ]; then
      logev WARN "${name}_unread" "highlight not on the wanted option after $moves moves -> no confirm sent"; return 1
    fi
    if [ "$d" -gt 0 ]; then tmux send-keys -t "$SESSION" Down; expect=$(( d - 1 ))
    else tmux send-keys -t "$SESSION" Up; expect=$(( d + 1 )); fi
    moves=$(( moves + 1 )); sleep 1
  done
}
# The spinner's token-count annotation as a plain integer ("... 15.9k tokens" ->
# 15900). A climbing count means the turn is PROGRESSING even when the visible
# content is frozen (a long in-process API generation) -- used to avoid busting a
# healthy long turn as if it were stalled.
spinner_tokens(){
  local t; t="$(pane | grep -oiE '[0-9]+(\.[0-9]+)?[[:space:]]*[km]?[[:space:]]*tokens' | head -1)" || true
  [ -z "$t" ] && { echo 0; return; }
  local nu num unit
  nu="$(grep -oiE '[0-9]+(\.[0-9]+)?[km]?' <<<"$t" | head -1)"   # number + its OWN suffix (not the k in "tokens")
  num="$(grep -oE '[0-9]+(\.[0-9]+)?' <<<"$nu" | head -1)"
  unit="$(grep -oiE '[km]$' <<<"$nu")"
  awk -v n="${num:-0}" -v u="$unit" 'BEGIN{m=1; if(tolower(u)=="k")m=1000; if(tolower(u)=="m")m=1000000; printf "%d", n*m}'
}
anthropic_up(){
  [ "$(apifail_kind)" = outage ] && return 1   # authoritative StopFailure sentinel: API is failing
  command -v curl >/dev/null 2>&1 || return 0
  local code
  code="$(curl -sS -o /dev/null -m 8 -w '%{http_code}' https://api.anthropic.com/v1/messages 2>/dev/null)" || true
  [ -n "$code" ] && [ "$code" != "000" ]
}
# Authoritative auth check: `claude auth status --json` -> exit 0 + loggedIn:true.
# Used to CORROBORATE the AUTH_RE pane match so injected terminal content that
# merely contains "/login" cannot trigger a false auth-hold (a watchdog DoS). No
# claude binary -> assume ok (don't block); timeout guarded for portability.
auth_ok(){
  command -v claude >/dev/null 2>&1 || return 0
  local to=(); command -v timeout >/dev/null 2>&1 && to=(timeout 15)
  local out rc
  out="$(${to[@]+"${to[@]}"} claude auth status --json 2>/dev/null)"; rc=$?
  [ "$rc" -eq 0 ] && grep -q '"loggedIn"[[:space:]]*:[[:space:]]*true' <<<"$out"
}
# Count of live outbound TLS (:443) connections the flight process holds. A
# healthy Remote Control session keeps a persistent websocket to Anthropic; when
# the channel silently drops after long idle (process still alive) this falls to
# 0. More reliable than grepping the "/rc active" footer, which is hidden during
# generation/gates. Non-sudo ss sees our own (same-user) sockets.
rc_conns(){
  local P="${1:-$(flightpid)}"
  [ -z "$P" ] && { echo 0; return; }
  if [ "$IS_MAC" = 1 ]; then
    # macOS has no `ss`; lsof lists ESTABLISHED TCP conns for the pid -> count dest :443.
    lsof -nP -p "$P" -iTCP -sTCP:ESTABLISHED 2>/dev/null \
      | grep -E '\->.*:443([^0-9]|\)|$)' | grep -vc '127\.0\.0\.1'
  else
    ss -tnHp state established 2>/dev/null | grep -F "pid=$P," \
      | grep -E ':443([^0-9]|$)' | grep -vc '127\.0\.0\.1'
  fi
}
# Lossless restart: re-exec claude via the resume-pin (same conversation, fresh
# RC channel + URL). Guarded by an outage probe so we never thrash when Anthropic
# itself is down. Sets HEALED so later sections skip a just-restarted process.
kill_resume(){ # kill_resume [reason]
  local reason="${1:-unspecified}"
  if ! anthropic_up; then
    logev ERROR outage_hold "restart skipped (reason=$reason): Anthropic API unreachable"
    alert outage high "flight: Anthropic unreachable" "Anthropic API is unreachable from this host; flight auto-restart is paused until it recovers."
    say ">>> Anthropic API UNREACHABLE (outage or lost egress) -> NOT restarting"
    say ">>> (kill+resume would just thrash). Will recheck next ~60s cycle."
    return 1
  fi
  # Circuit breaker: if we have already restarted FLAP_MAX times within
  # FLAP_WINDOW, the channel is flapping (or claude is crash-looping). Stop
  # thrashing -- escalate to a human instead of restarting forever.
  local ff="$STATE_DIR/restarts" now cutoff n
  now="$(date +%s)"; cutoff=$(( now - FLAP_WINDOW ))
  mkdir -p "$STATE_DIR" 2>/dev/null || true
  [ -f "$ff" ] && { awk -v c="$cutoff" '$1>=c' "$ff" > "$ff.tmp" 2>/dev/null && mv "$ff.tmp" "$ff"; }
  n=0; [ -f "$ff" ] && n="$(wc -l < "$ff" 2>/dev/null)"; n="${n//[^0-9]/}"; n="${n:-0}"
  if [ "$n" -ge "$FLAP_MAX" ]; then
    logev ERROR flap "restart suppressed: $n restarts within ${FLAP_WINDOW}s (flapping)"
    alert flap high "flight: restart loop" "flight restarted $n times in $((FLAP_WINDOW/60))min (flapping). Auto-restart paused; needs a human." "$ESCALATION_COOLDOWN_SECS"
    say ">>> FLAPPING: $n restarts in ${FLAP_WINDOW}s -> auto-restart paused, escalating."
    return 1
  fi
  echo "$now" >> "$ff" 2>/dev/null || true
  # A restart that cannot be recorded cannot be counted: on a full disk the file
  # stays empty and the breaker above never trips. No record, no restart.
  if [ "$(tail -n 1 "$ff" 2>/dev/null)" != "$now" ]; then
    logev ERROR state_write "cannot record the restart in $ff (disk full? not writable?) -> not restarting"
    alert state high "flight: watchdog cannot write its state" "The watchdog cannot write its state directory (disk full?), so it will not restart the session blind. Check the host."
    say ">>> cannot record the restart (state directory not writable, disk full?) -> not restarting blind."
    return 1
  fi
  local P; P="$(flightpid)"
  logev WARN kill_resume "restarting (reason=$reason, oldpid=${P:-none})"
  [ -n "$P" ] && kill -TERM "$P"
  sleep 12
  # Only answer the trust-folder prompt that --resume shows. Do NOT blind-press a
  # gate: a resumed frame can re-render a (possibly catastrophic) permission menu,
  # and pressing 1 would auto-approve it WITHOUT consulting the denylist. Anything
  # else is left for the next cycle's settle/hold logic (which runs MUTATION_RE).
  if trust_prompt "$(pane_j)"; then
    confirm_option trust "$OPT_TRUST_RE" 'trust this folder' \
      && logev INFO trust "accepted trust-folder prompt after resume (verified: prompt gone)"
  fi
  sleep 8; HEALED=1
  logev INFO kill_resume "restart complete (newpid=$(flightpid))"
}

# Launch the tmux session so it OUTLIVES this run. Under a systemd service (the
# ~60s timer) a tmux SERVER born here is a child of the service's cgroup: with
# the default KillMode=control-group, systemd reaps it the moment the run
# finishes (~12s in) -- the relaunch never survives, and the doctor relaunches
# forever. Seen live 2026-07: a host reboot killed the long-lived server and
# every timer relaunch died young for DAYS (one ntfy per cooldown). The fix:
# detach the server into its own transient scope under the user manager via
# systemd-run, out of this service's cgroup. Interactive/manual runs are safe
# either way (the server joins the login-session scope, which persists), so
# `auto` only engages the scope launch when systemd invoked us (INVOCATION_ID).
launch_detached(){
  local mode="${FLIGHT_SCOPE_LAUNCH:-auto}" use=0
  case "$mode" in
    1) use=1 ;;
    0) use=0 ;;
    *) [ -n "${INVOCATION_ID:-}" ] && use=1 ;;
  esac
  # 9>&- on both: the tmux SERVER born here outlives this run, and a child inherits
  # every open handle. With the single-instance lock (fd 9) open in it, the lock is
  # held for as long as the session lives, and every later run skips itself as
  # "another flight-doctor is running": the watchdog locks itself out by doing its
  # job. Seen live: one relaunch after a reboot, then five weeks of silent skips.
  if [ "$use" = 1 ] && command -v systemd-run >/dev/null 2>&1; then
    if systemd-run --user --scope --collect --quiet -- \
         tmux new-session -d -s "$SESSION" "$LAUNCHER" 2>/dev/null 9>&-; then
      return 0
    fi
    logev WARN launch_scope "systemd-run scope launch failed -> plain tmux fallback (server may not survive this service run)"
  fi
  tmux new-session -d -s "$SESSION" "$LAUNCHER" 9>&-
}

# Self-heal the resume-pin: the hook layer records the live session id in the
# session.alive sentinel; if the pin is missing/empty (lost state, fresh deploy)
# adopt the live sid so the NEXT respawn/heal is lossless again. Never
# overwrites an existing pin -- an operator-chosen pin always wins.
maybe_repin(){
  [ "${RO:-}" = "--status" ] && return 0
  [ -s "$RESUME_FILE" ] && return 0
  [ -f "$HOOK_DIR/session.alive" ] || return 0
  local sid
  sid="$(grep -oE 'sid=[0-9a-fA-F-]+' "$HOOK_DIR/session.alive" 2>/dev/null | head -1 | cut -d= -f2)"
  [ -n "$sid" ] || return 0
  mkdir -p "$(dirname "$RESUME_FILE")" 2>/dev/null || true
  printf '%s\n' "$sid" > "$RESUME_FILE" 2>/dev/null \
    && logev INFO resume_repin "resume-pin was missing; adopted live session id from hooks (restarts lossless again)"
}

# ---- event log + lifecycle --------------------------------------------------
# One line per noteworthy event, e.g.:
#   2026-06-24T07:40:11Z WARN  rc_drop        0 conns; kill+resume
# Routine healthy runs do NOT spam the log: a heartbeat is written at most once
# per FLIGHT_HEARTBEAT_SECS. journald keeps the raw per-run stdout; THIS file is
# the durable, rotated event trail. All writers no-op under --status (read-only).
ts(){ date -u +%FT%TZ; }
logev(){ # logev LEVEL EVENT [msg...]
  [ "${RO:-}" = "--status" ] && return 0
  local lvl="$1" ev="$2"; shift 2 || true
  mkdir -p "$STATE_DIR" 2>/dev/null || true
  printf '%s %-5s %-14s %s\n' "$(ts)" "$lvl" "$ev" "$*" >> "$LOG" 2>/dev/null || true
}
# Size-based retention -- disk may be tight. Past LOG_MAX_BYTES, keep only
# the last LOG_KEEP_LINES lines (atomic via tmp + mv).
log_rotate(){
  [ "${RO:-}" = "--status" ] && return 0
  [ -f "$LOG" ] || return 0
  local bytes; bytes="$(wc -c <"$LOG" 2>/dev/null || echo 0)"
  if [ "${bytes:-0}" -gt "$LOG_MAX_BYTES" ]; then
    tail -n "$LOG_KEEP_LINES" "$LOG" > "$LOG.tmp" 2>/dev/null \
      && mv "$LOG.tmp" "$LOG" \
      && logev INFO log_rotate "trimmed to last $LOG_KEEP_LINES lines (was ${bytes}B)"
  fi
}
# Rate-limited "still healthy" heartbeat: at most once per HEARTBEAT_SECS, so a
# quiet day leaves a trail without 1440 identical lines.
maybe_heartbeat(){ # maybe_heartbeat "rc=active pid=123"
  [ "${RO:-}" = "--status" ] && return 0
  local now last; now="$(date +%s)"; last="$(cat "$HB_FILE" 2>/dev/null || echo 0)"
  if [ $(( now - ${last:-0} )) -ge "$HEARTBEAT_SECS" ]; then
    logev INFO heartbeat "$*"; echo "$now" > "$HB_FILE" 2>/dev/null || true
  fi
}
# Critical-only phone alert via ntfy. Rate-limited per KEY (cooldown file) so a
# sustained outage or a long-unanswered gate does not spam every 60s. Bodies are
# kept GENERIC -- no session URL / tokens / pane dumps, because the ntfy topic is
# shared and unauthenticated. No-op under --status, without curl, or FLIGHT_ALERT=0.
alert(){ # alert KEY PRIORITY TITLE BODY [COOLDOWN_SECS]
  [ "${RO:-}" = "--status" ] && return 0
  [ "${FLIGHT_ALERT:-1}" = 0 ] && return 0
  [ -z "$ALERT_URL" ] && return 0   # no topic configured -> alerts disabled
  command -v curl >/dev/null 2>&1 || return 0
  local key="$1" prio="$2" title="$3" body="$4" cool="${5:-$ALERT_COOLDOWN_SECS}"
  local cf="$STATE_DIR/alert.$key" now last
  mkdir -p "$STATE_DIR" 2>/dev/null || true
  now="$(date +%s)"; last="$(cat "$cf" 2>/dev/null || echo 0)"; last="${last:-0}"
  [ $(( now - last )) -lt "$cool" ] && return 0
  # Record the send BEFORE sending. If the stamp cannot be written (full disk) try
  # a runtime directory; if that fails too, send nothing: an alert whose cooldown
  # cannot be remembered repeats every run.
  echo "$now" > "$cf" 2>/dev/null
  if [ "$(cat "$cf" 2>/dev/null)" != "$now" ]; then
    cf="${XDG_RUNTIME_DIR:-/tmp}/flight-alert.$(id -u).$FLIGHT_ID.$key"
    last="$(cat "$cf" 2>/dev/null || echo 0)"; last="${last:-0}"
    [ $(( now - last )) -lt "$cool" ] && return 0
    echo "$now" > "$cf" 2>/dev/null
    [ "$(cat "$cf" 2>/dev/null)" = "$now" ] || { say "(alert '$key' not sent: its cooldown cannot be recorded)"; return 0; }
  fi
  # optional one-tap deep-link: FLIGHT_ALERT_CLICK becomes the ntfy Click action.
  # Point it at an AUTH-GATED, OUT-OF-BAND terminal (Teleport / ttyd / Cockpit /
  # SSH-web) -- NOT the claude.ai session URL, for two reasons: (1) alerts often
  # fire BECAUSE Remote Control is the broken thing, so a link to a dead RC session
  # is useless, whereas the out-of-band path still reaches the tmux session;
  # (2) the session URL is a bearer credential and the ntfy topic is shared/unauthed.
  local click=(); [ -n "${FLIGHT_ALERT_CLICK:-}" ] && click=(-H "Click: $FLIGHT_ALERT_CLICK")
  if curl -sf --max-time 10 -H "Title: [$FLIGHT_ID] $title" -H "Priority: $prio" \
       -H "Tags: airplane" ${click[@]+"${click[@]}"} -d "$body" "$ALERT_URL" >/dev/null 2>&1; then
    logev INFO alert "ntfy sent key=$key prio=$prio"
  else
    echo "$last" > "$cf" 2>/dev/null || true     # not sent: give the cooldown back
    logev WARN alert "ntfy POST failed key=$key"
  fi
}

# Drift canary + health check (read-only): `flight-doctor --selftest`. Detects the
# silent-breakage modes a watchdog can't otherwise notice -- a Claude Code upgrade
# that moved the TUI strings (version drift + a regex self-test against known
# fixtures), hooks that stopped firing (stale session.alive), a lost auth, a
# missing resume-pin, runaway state-dir growth. Exit 0 HEALTHY / 1 WARNING / 2 CRITICAL.
selftest(){
  local warn=0 crit=0
  chk(){ case "$1" in WARN) warn=1;; FAIL) crit=1;; esac; printf '  [%-4s] %s\n' "$1" "$2"; }
  say "flight-doctor --selftest [$FLIGHT_ID] (tested against Claude Code $TESTED_CC_VERSION):"
  tmux has-session -t "$SESSION" 2>/dev/null && chk OK "tmux session '$SESSION' present" || chk FAIL "tmux session '$SESSION' MISSING"
  np="$(tmux list-panes -t "$SESSION" 2>/dev/null | wc -l)"
  [ "${np:-1}" -le 1 ] && chk OK "single pane (targeted unambiguously)" \
    || chk WARN "$np panes in '$SESSION' -> ops hit the ACTIVE pane; keep claude's pane active/unsplit"
  local P; P="$(flightpid)"
  [ -n "$P" ] && chk OK "claude pid $P (comm-filtered)" || chk WARN "no 'claude --remote-control $RC_LABEL' pid"
  local wd="${FLIGHT_WORKDIR:-$HOME}"
  if [ "$wd" = "$HOME" ]; then
    chk WARN "the session runs in the home directory: Claude Code asks to trust it at EVERY launch (set FLIGHT_WORKDIR to a folder trusted once)"
  else chk OK "session folder $wd (not the home directory)"; fi
  local lp; lp="$(cat "$STATE_DIR/last_pass" 2>/dev/null || echo 0)"
  if [ "${lp:-0}" -gt 0 ] && [ $(( $(date +%s) - lp )) -gt "${FLIGHT_PASS_STALE_SECS:-600}" ]; then
    chk FAIL "the watchdog's last completed run was $(( ($(date +%s) - lp) / 60 )) min ago: its timer is stopped or its runs are being skipped"
  elif [ "${lp:-0}" -gt 0 ]; then chk OK "the watchdog completed a run $(( $(date +%s) - lp ))s ago"
  else chk WARN "no completed watchdog run recorded yet"; fi
  [ -s "$RESUME_FILE" ] && chk OK "resume-pin present" || chk WARN "resume-pin missing/empty (restarts not lossless)"
  local v; v="$(claude --version 2>/dev/null | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -1)"
  if [ -z "$v" ]; then chk WARN "claude --version unreadable"
  elif [ "$v" = "$TESTED_CC_VERSION" ]; then chk OK "Claude Code $v == tested"
  else chk WARN "Claude Code $v != tested $TESTED_CC_VERSION -> re-validate TUI detection"; fi
  local rf=0
  grep -qE  "$GATE_RE"     <<<"  > 1. Yes"          || { rf=1; chk FAIL "GATE_RE stopped matching a known gate"; }
  grep -qiE "$MUTATION_RE" <<<"rm -rf /"            || { rf=1; chk FAIL "MUTATION_RE stopped holding 'rm -rf /'"; }
  grep -qiE "$AUTH_RE"     <<<"Please run /login"   || { rf=1; chk FAIL "AUTH_RE stopped matching '/login'"; }
  [ "$rf" = 0 ] && chk OK "detector regexes match known fixtures"
  if auth_ok; then chk OK "claude auth status: logged in"; else chk WARN "claude auth status: NOT logged in"; fi
  if [ -r "${FLIGHT_SETTINGS:-$HOME/.config/flight-hooks.json}" ]; then
    [ -f "$HOOK_DIR/session.alive" ] && chk OK "hook layer active (session.alive present)" \
      || chk WARN "hooks configured but no session.alive sentinel -> hooks not firing (DRIFT)"
  else chk OK "hook layer not configured (pane-scrape mode)"; fi
  local kb; kb="$(du -sk "$STATE_DIR" 2>/dev/null | cut -f1)"; kb="${kb:-0}"
  [ "$kb" -gt 5120 ] && chk WARN "state dir ${kb}KB > 5MB" || chk OK "state dir ${kb}KB"
  if [ "$crit" = 1 ]; then say "RESULT: CRITICAL"; return 2
  elif [ "$warn" = 1 ]; then say "RESULT: WARNING"; return 1
  else say "RESULT: HEALTHY"; return 0; fi
}

# Library mode: let the test harness source the helpers/vars above without
# running the doctor.  FLIGHT_DOCTOR_LIB=1 source flight-doctor.sh
[ "${FLIGHT_DOCTOR_LIB:-0}" = 1 ] && return 0 2>/dev/null

# Drift canary dispatch (read-only; before the flock so it never blocks a heal).
if [ "$RO" = "--selftest" ]; then selftest; exit $?; fi

# Single-instance guard (active mode only): a manual run while the 60s timer's
# run is mid-sleep would double-act -- two kill+resumes, or a race on the log
# rotation. Take a non-blocking lock; if another doctor holds it, exit quietly.
# --status is read-only and safe to run concurrently, so it skips the lock.
if [ "$RO" != "--status" ]; then
  mkdir -p "$STATE_DIR" 2>/dev/null || true
  if command -v flock >/dev/null 2>&1; then
    exec 9>"$STATE_DIR/doctor.lock"
    if ! flock -n 9; then
      # Held. By a doctor (a manual run beside the timer's), or by a handle that
      # leaked into something long-lived? Ask the process table, without a
      # subshell (a $(...) fork carries this script's own command line).
      # The owner wrote its pid under the lock. A live owner is a doctor at work,
      # whatever name it was started under; a dead one cannot be holding anything,
      # so the handle leaked. Without a readable pid (an older version, a disk that
      # was full) fall back to the process table: a doctor is a SHELL running this
      # script (`tail -f flight-doctor.log` or an editor only carry the name), and
      # not a child of this run.
      _others=0
      _owner="$(tr -cd '0-9' < "$STATE_DIR/doctor.lock.pid" 2>/dev/null)"
      if [ -n "$_owner" ]; then
        if [ -d /proc ]; then [ -d "/proc/$_owner" ] && _others=1
        else ps -p "$_owner" >/dev/null 2>&1 && _others=1; fi
      else
        for _p in $(pgrep -f 'flight-doctor' 2>/dev/null); do
          [ "$_p" != "$$" ] && [ "$_p" != "$PPID" ] || continue
          [ "$(ps -o ppid= -p "$_p" 2>/dev/null | tr -cd '0-9')" = "$$" ] && continue
          case "$(basename "$(ps -o comm= -p "$_p" 2>/dev/null)" 2>/dev/null)" in
            bash|sh|dash|ksh|zsh|flight-doctor*) _others=1 ;;
          esac
        done
      fi
      if [ "$_others" = 0 ]; then
        # No other doctor exists, so nobody is working under this lock: it is a
        # leaked handle and would never be released. Retire that file (the lock is
        # on its inode) and take a fresh one, so the watchdog heals itself.
        exec 9>&-
        mv -f "$STATE_DIR/doctor.lock" "$STATE_DIR/doctor.lock.leaked" 2>/dev/null || true
        exec 9>"$STATE_DIR/doctor.lock"
        if ! flock -n 9 || ! [ "$STATE_DIR/doctor.lock" -ef "/dev/fd/9" ]; then
          say "lock contended while retiring a leaked one -> skipping this run"; exit 0
        fi
        logev ERROR lock_leaked "the lock was held by a process that is not a flight-doctor (a leaked handle): retired it, took a fresh lock"
        alert lock_leaked default "flight: watchdog had locked itself out" "The watchdog's lock was held by a leaked handle, so its runs were being skipped. It retired the lock and is running again."
      else
        # Another doctor holds it. Fine for a run or two; a doctor that never
        # finishes is itself a failure, and a skipped run must not be a silent one.
        _now="$(date +%s)"; _first="$(cat "$STATE_DIR/lock.skips" 2>/dev/null || echo "$_now")"
        [ -f "$STATE_DIR/lock.skips" ] || echo "$_now" > "$STATE_DIR/lock.skips" 2>/dev/null || true
        if [ $(( _now - ${_first:-$_now} )) -ge "${FLIGHT_LOCK_STALE_SECS:-600}" ]; then
          logev ERROR lock_stale "another flight-doctor has held the lock for $(( _now - _first ))s: runs are being skipped"
          alert lock_stale high "flight: watchdog is stuck" "Another flight-doctor has held the lock for over $(( (_now - _first) / 60 )) minutes, so runs are skipped. Check it on the host." "$ESCALATION_COOLDOWN_SECS"
        fi
        say "another flight-doctor is running -> skipping this run"; exit 0
      fi
    fi
    rm -f "$STATE_DIR/lock.skips" "$STATE_DIR/lock.others" 2>/dev/null || true
    # Name the owner. If that cannot be written (full disk), leave no stale name behind.
    echo "$$" > "$STATE_DIR/doctor.lock.pid" 2>/dev/null
    [ "$(cat "$STATE_DIR/doctor.lock.pid" 2>/dev/null)" = "$$" ] || rm -f "$STATE_DIR/doctor.lock.pid" 2>/dev/null
  else
    # macOS / no flock: atomic mkdir lock with stale-lock reclaim (a crashed run
    # leaves the dir; reclaim it after 5 min so the watchdog never wedges itself).
    _ld="$STATE_DIR/doctor.lock.d"
    if ! mkdir "$_ld" 2>/dev/null; then
      if [ "$(( $(date +%s) - $(_mtime "$_ld") ))" -gt 300 ]; then
        rm -f "$_ld/pid" 2>/dev/null; rmdir "$_ld" 2>/dev/null; mkdir "$_ld" 2>/dev/null || { say "lock contended -> skipping"; exit 0; }
      else say "another flight-doctor is running -> skipping this run"; exit 0; fi
    fi
    echo "$$" > "$_ld/pid" 2>/dev/null || true
    _ld_mine=1
  fi
  # Past the lock == a real pass. Every exit from here on (healthy, healed or held
  # for a human) stamps it and, when configured, checks in with a dead man's
  # switch. A SKIPPED run never gets here, so a watchdog that only skips goes
  # quiet where someone is listening, instead of exiting 0 forever.
  flight_exit(){
    local rc=$?
    # Only its OWNER removes the mkdir lock: a run that was reclaimed as stale and
    # then wakes up must not take the new run's lock with it.
    if [ "${_ld_mine:-0}" = 1 ] && [ "$(cat "$STATE_DIR/doctor.lock.d/pid" 2>/dev/null)" = "$$" ]; then
      rm -f "$STATE_DIR/doctor.lock.d/pid" 2>/dev/null; rmdir "$STATE_DIR/doctor.lock.d" 2>/dev/null
    fi
    # A run that died (an unset variable, a failed builtin) is not a completed run.
    [ "$rc" -eq 0 ] || return 0
    date +%s > "$STATE_DIR/last_pass" 2>/dev/null || true
    if [ -n "${FLIGHT_HEARTBEAT_URL:-}" ] && command -v curl >/dev/null 2>&1; then
      curl -fsS --max-time 10 -o /dev/null "$FLIGHT_HEARTBEAT_URL" 2>/dev/null || true
    fi
  }
  trap flight_exit EXIT
fi

log_rotate

# 0. Host-reboot detection: a reboot kills the long-lived tmux server (that is
#    exactly how the 2026-07 relaunch loop started). Record boot_id, announce
#    the reboot ONCE, and reset the breaker budgets -- a fresh boot deserves a
#    fresh relaunch budget. Silently seeds on first-ever run; skipped where
#    /proc is absent (macOS).
if [ "$RO" != "--status" ] && [ -r /proc/sys/kernel/random/boot_id ]; then
  bid="$(cat /proc/sys/kernel/random/boot_id 2>/dev/null)"
  prev_bid="$(cat "$STATE_DIR/boot_id" 2>/dev/null || true)"
  if [ -n "$bid" ] && [ "$bid" != "$prev_bid" ]; then
    mkdir -p "$STATE_DIR" 2>/dev/null || true
    printf '%s\n' "$bid" > "$STATE_DIR/boot_id" 2>/dev/null || true
    if [ -n "$prev_bid" ]; then
      logev WARN reboot "host rebooted (boot_id changed); flight died with it and will be relaunched"
      alert reboot default "flight: host rebooted" "The host rebooted; the flight tmux session died with it and will be auto-relaunched."
      rm -f "$STATE_DIR/relaunches" "$STATE_DIR/restarts" 2>/dev/null || true
    fi
  fi
fi

# 1. Ensure the session exists.
if ! tmux has-session -t "$SESSION" 2>/dev/null; then
  if [ "$RO" = "--status" ]; then say "flight: DOWN (no tmux session)"; exit 1; fi
  # Relaunch circuit breaker: a session that is down again every run despite
  # being relaunched is a CRASH LOOP (claude dying at boot, server being reaped,
  # broken launcher). Relaunching forever burns cycles and drips alerts for
  # days; after FLAP_MAX relaunches within FLAP_WINDOW, stop and escalate.
  rl_file="$STATE_DIR/relaunches"; rl_now="$(date +%s)"; rl_cut=$((rl_now - FLAP_WINDOW))
  mkdir -p "$STATE_DIR" 2>/dev/null || true
  [ -f "$rl_file" ] && { awk -v c="$rl_cut" '$1>=c' "$rl_file" > "$rl_file.tmp" 2>/dev/null && mv "$rl_file.tmp" "$rl_file"; }
  rl_n=0; [ -f "$rl_file" ] && rl_n="$(wc -l < "$rl_file" 2>/dev/null)"; rl_n="${rl_n//[^0-9]/}"; rl_n="${rl_n:-0}"
  if [ "$rl_n" -ge "$FLAP_MAX" ]; then
    logev ERROR relaunch_flap "relaunch suppressed: $rl_n relaunches within ${FLAP_WINDOW}s and the session keeps dying"
    alert relaunch_flap urgent "flight: relaunch loop" "flight was relaunched $rl_n times in $((FLAP_WINDOW/60))min and keeps dying right after launch. Auto-relaunch is paused; attach to the host and investigate (expired login? claude crashing? tmux server reaped?)." "$ESCALATION_COOLDOWN_SECS"
    say ">>> RELAUNCH LOOP: $rl_n relaunches in ${FLAP_WINDOW}s and the session keeps dying -> auto-relaunch paused, escalating."
    exit 0   # handled condition, not a unit failure -- keep the timer's unit clean
  fi
  echo "$rl_now" >> "$rl_file" 2>/dev/null || true
  if [ "$(tail -n 1 "$rl_file" 2>/dev/null)" != "$rl_now" ]; then
    logev ERROR state_write "cannot record the relaunch in $rl_file (disk full? not writable?) -> not relaunching"
    alert state high "flight: watchdog cannot write its state" "The watchdog cannot write its state directory (disk full?), so it will not relaunch the session blind. Check the host."
    say ">>> cannot record the relaunch (state directory not writable, disk full?) -> not relaunching blind."
    exit 0
  fi
  say "flight DOWN -> launching..."
  logev WARN relaunch "tmux session was down; launched via $LAUNCHER"
  if [ -s "$RESUME_FILE" ]; then
    alert relaunch default "flight: session relaunched" "flight tmux session was down and has been auto-relaunched (conversation resumed via resume-pin)."
  else
    logev WARN resume_missing "resume-pin absent/empty -> relaunch starts a BLANK conversation"
    alert relaunch default "flight: session relaunched" "flight tmux session was down and has been auto-relaunched. NOTE: no resume-pin, so this is a NEW blank conversation."
  fi
  launch_detached; sleep 6
  # Verify the launch actually took: a session already gone again here is the
  # crash-loop signature -- make it visible instead of waiting for next run.
  if ! tmux has-session -t "$SESSION" 2>/dev/null; then
    logev ERROR relaunch_died "session died within seconds of launch (crash loop building)"
    say ">>> relaunched session ALREADY GONE (died within seconds) -- breaker will trip after $FLAP_MAX of these."
    exit 0   # handled condition, not a unit failure
  fi
fi

# 2/3. Settle prompts: the trust prompt, routine gates. (skip in --status)
if [ "$RO" != "--status" ]; then
  _expanded=0
  for _ in 1 2 3 4; do
    p="$(pane_j)"
    if trust_prompt "$p"; then
      say "trust prompt -> answering by its highlighted option"
      if confirm_option trust "$OPT_TRUST_RE" 'trust this folder'; then
        logev INFO trust "accepted trust-folder prompt (verified: prompt gone)"; sleep 2; continue
      fi
      # Held for a human, like a mutation gate: nothing below may act on a session
      # that is sitting on this prompt (a restart would only bring it back).
      say ">>> ACTION NEEDED: the trust-folder prompt could not be answered safely (see the log)."
      say ">>> Answer it yourself:  tmux attach -t $SESSION"
      alert trust high "flight: trust prompt needs you" "The trust-folder prompt is waiting and could not be answered safely. Attach to the tmux session and answer it."
      say "----- pane -----"; pane | tail -18
      exit 0
    fi
    gate_assess "$p"
    if [ "$G_STATE" = collapsed ] && [ "$_expanded" = 0 ]; then
      # expand once so the denylist sees the whole request, then assess again
      logev INFO gate_expand "collapsed content at gate -> Ctrl+O before deciding"
      tmux send-keys -t "$SESSION" C-o; sleep 1; _expanded=1; continue
    fi
    [ "$G_STATE" = routine ] || break
    if [ "$APPROVE" != pane ]; then
      say "a routine permission gate is waiting (FLIGHT_APPROVE=$APPROVE: the watchdog answers none; approve it from the app)"
      break
    fi
    say "routine gate (bash/edit/write) -> approving (this time)"
    if confirm_option gate "$OPT_YES_RE" "" deny; then
      logev INFO gate_approve "routine permission gate approved (whole request on screen, highlight on 1. Yes)"; continue
    fi
    break                                     # unreadable, or it changed under us: no Enter; held below
  done
fi

# 4. A gate the watchdog will not answer -> report, never approve. Decided on one
#    capture, on the gate's own request (not on words elsewhere on screen).
p="$(pane_j)"; gate_assess "$p"
if [ "$G_STATE" = catastrophic ]; then
  logev WARN mutation_hold "catastrophic-looking permission gate held for human"
  alert mutation high "flight: mutation gate needs you" "A catastrophic-looking permission gate is waiting in flight. Approve or deny from claude.ai, or attach to the tmux session."
  say ""
  say ">>> ACTION NEEDED: a permission gate is waiting (looks like an infra MUTATION)."
  say ">>> Approve or deny from the app, or attach and answer it:  tmux attach -t $SESSION"
  say "----- pane -----"; pane | tail -18
  exit 0
fi
if [ "$G_STATE" = partial ] || [ "$G_STATE" = collapsed ] || [ "$G_STATE" = unclear ]; then
  logev WARN gate_hold "permission gate not answered: $G_WHY"
  alert gate default "flight: a permission gate needs you" "A permission gate is waiting that the watchdog could not read in full, so it did not answer it. Approve or deny from claude.ai, or attach to the tmux session."
  say ""
  say ">>> ACTION NEEDED: a permission gate is waiting and was NOT answered ($G_WHY)."
  say ">>> Approve or deny from the app, or attach and answer it:  tmux attach -t $SESSION"
  say "----- pane -----"; pane | tail -18
  exit 0
fi
p="$(pane)"

# 4b. Login / auth / billing failure -> a restart cannot fix an expired
#     credential, and kill+resume would hit the same wall (or clobber the
#     /login prompt). Hold for a human; never auto-restart.
#     CORROBORATION: the login/credential class is confirmed against the
#     authoritative `claude auth status` so that injected pane content merely
#     containing "/login" cannot DoS the watchdog with a false hold. Billing
#     ("credit balance") is not visible to auth status, so that class trusts the
#     string (rarer injection target).
pj="$(pane_j)"
ak="$(apifail_kind)"
if [ "$ak" = auth ] || grep -qiE "$AUTH_RE" <<<"$pj"; then
  # apifail=auth (StopFailure sentinel) is authoritative on its own; a bare pane
  # string is corroborated against `claude auth status` (anti-injection).
  if [ "$ak" != auth ] && auth_ok && ! grep -qiE 'Credit balance is too low' <<<"$pj"; then
    [ "$RO" != "--status" ] && logev INFO auth_skip "AUTH_RE matched but claude auth status=logged-in (likely injected content) -> not holding"
  else
  if [ "$RO" = "--status" ]; then say "flight: NEEDS LOGIN (auth/credential/billing failure)"; exit 3; fi
  logev WARN auth_hold "login/credential/billing failure; held for human (restart cannot fix)"
  alert auth high "flight: re-login needed" "flight hit a login/credential/billing failure. A restart cannot fix it -- attach and run /login in the flight session."
  say ""
  say ">>> ACTION NEEDED: flight needs re-authentication (login/credential/billing)."
  say ">>> A restart will NOT fix this. Attach and run /login:  tmux attach -t $SESSION"
  say "----- pane -----"; pane | tail -18
  exit 0
  fi
fi

# 4c. Inner-claude CRASH LOOP: the tmux session is up but claude keeps exiting
#     and the launcher keeps respawning it (its exit banner piles up in the
#     pane; a healthy claude clears the screen, so >=2 banners means a loop).
#     Neither a relaunch nor kill+resume can fix this -- the wrapper already
#     respawns. Surface it loudly instead of looping silently; an expired
#     interactive login is the common cause (seen live 2026-07), so check auth
#     first and say "/login" when that is what is needed. The banner count alone
#     is not enough -- it is ordinary text, and reading the launcher source in
#     the session would fire it -- so corroborate against the process itself.
crashes="$(grep -c '\[flight-claude\] claude exited rc=' <<<"$pj")" || true; crashes="${crashes:-0}"
if [ "$crashes" -ge 2 ] && claude_young_or_absent; then
  if [ "$RO" = "--status" ]; then say "flight: CLAUDE CRASH-LOOPING (wrapper respawning; investigate)"; exit 5; fi
  if ! auth_ok; then
    logev ERROR crashloop "claude exiting at boot x$crashes and auth status=NOT logged in -> /login needed"
    alert auth urgent "flight: re-login needed (claude crash-looping)" "claude exits right after launch and auth status says NOT logged in. Attach the flight session and run /login." "$ESCALATION_COOLDOWN_SECS"
  else
    logev ERROR crashloop "claude exiting right after launch x$crashes (wrapper respawn loop); needs a human"
    alert crashloop high "flight: claude crash-looping" "claude keeps exiting right after launch inside the flight session (the wrapper keeps respawning it). Auto-heal cannot fix this; attach to the host and read the pane." "$ESCALATION_COOLDOWN_SECS"
  fi
  say ">>> claude is CRASH-LOOPING inside the session (exit banner x$crashes; wrapper respawning)."
  say "----- pane -----"; pane | tail -18
  exit 0
fi

# 5. Wedged TUI: "Waiting..." (no spinner clock) + no child + flat CPU + frozen frame.
# The wedge shows as a STATUS line that is just "Waiting" near the bottom of the
# screen. A sentence that contains or starts with the word ("Waiting for CI; I
# will check back") is ordinary text, and restarting a healthy idle session over
# it repeats: the text comes back. Another wording: FLIGHT_WAITING_RE.
if tail -n 10 <<<"$p" | grep -qE "$WAITING_RE" && [ -z "$(spinner_elapsed)" ] && [ -n "$(flightpid)" ]; then
  P="$(flightpid)"; kids="$(kids_of "$P")"
  # integer-truncate %cpu (locale may use a comma decimal) for a portable compare
  c1="$(ps -o %cpu= -p "$P" 2>/dev/null | tr -d ' ')"; c1="${c1%%[.,]*}"; c1="${c1:-0}"
  f1="$(pane)"; sleep 3; f2="$(pane)"
  c2="$(ps -o %cpu= -p "$P" 2>/dev/null | tr -d ' ')"; c2="${c2%%[.,]*}"; c2="${c2:-0}"
  if [ "$kids" -eq 0 ] && [ "$f1" = "$f2" ] && [ "$c1" -lt 10 ] && [ "$c2" -lt 10 ]; then
    if [ "$RO" = "--status" ]; then say "flight: WEDGED (run flight-doctor to recover)"; exit 2; fi
    logev WARN wedge "Waiting TUI frozen (no child, CPU $c1/$c2)"
    say "WEDGED 'Waiting' TUI (no child, CPU $c1/$c2, frozen) -> kill+resume (lossless)..."
    kill_resume wedge
  else
    say "BUSY (Waiting, children=$kids, CPU $c1/$c2) -> leaving it alone."; exit 0
  fi
fi

# 6. STALLED spinner buster: spinner older than threshold + no child + content frozen.
el="$(spinner_elapsed)"
if [ -n "$el" ] && [ "$el" -ge "$STALL_SECS" ]; then
  P="$(flightpid)"; kids="$(kids_of "$P")"
  # token-delta: a climbing token count means a long in-process turn is still
  # PROGRESSING even when the visible content is frozen -- never bust that.
  s1="$(content_sig)"; tk1="$(spinner_tokens)"; sleep 5; s2="$(content_sig)"; tk2="$(spinner_tokens)"
  if [ "$kids" -eq 0 ] && [ "$s1" = "$s2" ] && [ "${tk2:-0}" -le "${tk1:-0}" ]; then
    if [ "$RO" = "--status" ]; then say "flight: STALLED spinner (${el}s) (run flight-doctor)"; exit 2; fi
    logev INFO stall_escape "spinner stalled ${el}s (tokens $tk1->$tk2) -> Escape"
    say "STALLED spinner (${el}s, no child, content+tokens frozen) -> sending Escape..."
    tmux send-keys -t "$SESSION" Escape; sleep 5
    el2="$(spinner_elapsed)"
    if [ -n "$el2" ] && [ "$el2" -ge "$STALL_SECS" ] && [ "$(content_sig)" = "$s2" ]; then
      say "Escape did not clear it -> kill+resume (lossless)..."
      kill_resume stall
    else
      logev INFO stall_clear "Escape cleared the stalled spinner"
      say "cleared by Escape."
    fi
  else
    say "spinner at ${el}s but PROGRESSING (children=$kids, content/tokens moving $tk1->$tk2) -> leaving it."; exit 0
  fi
fi

# 8. Remote Control channel silently dropped: process alive + idle (no spinner,
#    no gate) but ZERO outbound TLS conns to Anthropic -> the websocket died on
#    idle. Debounced; kill_resume's probe tells an idle drop apart from an outage
#    (and refuses to restart during one).
p="$(pane)"
if [ "$HEALED" = 0 ] && ! grep -qE "$GATE_RE" <<<"$p" && [ -z "$(spinner_elapsed)" ]; then
  P="$(flightpid)"
  if [ -n "$P" ] && [ "$(rc_conns "$P")" -eq 0 ]; then
    sleep 4
    if [ "$(rc_conns "$P")" -eq 0 ]; then
      if [ "$RO" = "--status" ]; then
        if anthropic_up; then say "flight: RC DROPPED (alive, no channel; run flight-doctor)"; exit 2
        else say "flight: Anthropic UNREACHABLE (outage); RC down"; exit 4; fi
      fi
      logev WARN rc_drop "0 outbound :443 conns while idle; RC websocket dropped"
      say "RC channel DOWN (0 conns to Anthropic, process alive, idle) -> kill+resume..."
      kill_resume rc_drop
    fi
  fi
fi

# 9. Status report (remote-control state from socket truth, not a pane grep).
maybe_repin
p="$(pane)"
url="$(grep -oE 'https://claude.ai/code/session_[A-Za-z0-9]+' <<<"$p" | tail -1)"
if [ "$HEALED" = 1 ] && [ "$(rc_conns "$(flightpid)")" -gt 0 ]; then rc="re-established"
elif [ "$HEALED" = 1 ]; then
  # Restarted, but no connection yet. Claude Code may not reconnect Remote Control
  # after a resume; say what is seen, and let the next run look again.
  rc="restarted, NOT connected yet (next run rechecks)"
  logev WARN rc_pending "session restarted but Remote Control shows no connection yet"
elif [ "$(rc_conns "$(flightpid)")" -gt 0 ]; then rc="active"
elif anthropic_up; then rc="DOWN (idle drop -- rerun to heal)"
else rc="DOWN (Anthropic unreachable -- outage)"; fi
maybe_heartbeat "rc=$rc pid=$(flightpid)"
say ""
say "flight: ALIVE | remote-control: $rc | pid: $(flightpid)"
[ -n "$url" ] && say "app URL: $url"
say "----- pane (tail) -----"; pane | tail -12
exit 0   # reaching here == a completed run; don't leak the display pipe's exit status to systemd
