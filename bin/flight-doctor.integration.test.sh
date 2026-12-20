#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Integration tests for flight-doctor.sh -- drives the WHOLE if-ladder (not just
# helpers) against canned pane fixtures, with stub tmux/pgrep/ps/ss/curl/kill/
# claude/sleep/flock on PATH, and asserts the DECISION (send-keys / kill / hold).
# Closes the gap the unit suite can't reach. Run with NO args.
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DOC="$HERE/flight-doctor.sh"
TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
PASS=0; FAIL=0
ok(){ PASS=$((PASS+1)); printf '  ok   %s\n' "$1"; }
no(){ FAIL=$((FAIL+1)); printf '  FAIL %s\n' "$1"; }

# ---- stubs (read scenario from env, record actions to $ACTIONS) --------------
S="$TMP/stubs"; mkdir -p "$S"
cat > "$S/tmux" <<'EOF'
#!/usr/bin/env bash
case "$1" in
  # FIX_NOSESSION=1 -> session absent until a new-session was recorded (cold
  # start); FIX_LAUNCH_DIES=1 -> absent even after launch (crash-loop signature).
  has-session)
    if [ -n "${FIX_NOSESSION:-}" ]; then
      [ -n "${FIX_LAUNCH_DIES:-}" ] && exit 1
      [ -f "$ACTIONS.launched" ] || exit 1
    fi
    exit 0 ;;
  # Mimic real tmux: an "=NAME" exact-match prefix is INVALID as a PANE target
  # (capture-pane / send-keys) and resolves to nothing -> empty / failure. This
  # guards the lesson: re-introducing `-t "=$SESSION"` on pane ops silently blinds
  # the watchdog, and the pane-scrape scenarios below would then fail.
  capture-pane)
    case "$*" in *"-t ="*) exit 0 ;; esac
    # The screen follows the keys already sent: after an Enter, after a Down/Up, after Ctrl+O.
    if [ -n "${FIX_PANE_AFTER_ENTER:-}" ] && grep -q ' Enter$' "$ACTIONS" 2>/dev/null; then cat "$FIX_PANE_AFTER_ENTER"
    elif [ -n "${FIX_PANE_AFTER_MOVE:-}" ] && grep -qE ' (Down|Up)$' "$ACTIONS" 2>/dev/null; then cat "$FIX_PANE_AFTER_MOVE"
    elif [ -n "${FIX_PANE_EXPANDED:-}" ] && grep -q ' C-o' "$ACTIONS" 2>/dev/null; then cat "$FIX_PANE_EXPANDED"; else cat "$FIX_PANE"; fi ;;
  send-keys)
    case "$*" in *"-t ="*) exit 1 ;; esac
    shift; echo "send-keys $*" >> "$ACTIONS" ;;
  new-session) echo "$1 $*" >> "$ACTIONS"; : > "$ACTIONS.launched" ;;
  kill-session) echo "$1 $*" >> "$ACTIONS" ;;
esac
exit 0
EOF
# systemd-run stub: record the scope launch, then exec the wrapped command so
# the tmux stub still records the new-session.
cat > "$S/systemd-run" <<'EOF'
#!/usr/bin/env bash
echo "systemd-run $*" >> "$ACTIONS"
while [ $# -gt 0 ] && [ "$1" != "--" ]; do shift; done
[ "${1:-}" = "--" ] && shift
exec "$@"
EOF
cat > "$S/pgrep" <<'EOF'
#!/usr/bin/env bash
printf '%s ' "$@" | grep -q 'claude --remote-control' && { [ "${FIX_PID:-4242}" = none ] || echo "${FIX_PID:-4242}"; }
printf '%s ' "$@" | grep -q 'flight-doctor' && [ -n "${FIX_OTHER_DOCTOR:-}" ] && echo 99999   # another doctor process
exit 0
EOF
cat > "$S/ps" <<'EOF'
#!/usr/bin/env bash
a="$*"
case "$a" in
  *"-p 4999999"*) exit 1 ;;                # a pid that does not exist (no /proc on macOS: the script asks ps)
  *comm=*) echo "${FIX_COMM:-claude}" ;;
  *args=*) echo "claude --remote-control flight --settings x" ;;   # for flightpid's label anchor
  *%cpu=*) echo "${FIX_CPU:-0.0}" ;;
  *--ppid*) [ -n "${FIX_KIDS:-}" ] && echo "$FIX_KIDS" ;;
esac
exit 0
EOF
cat > "$S/ss" <<'EOF'
#!/usr/bin/env bash
printf '%s' "${FIX_SS:-}"
exit 0
EOF
cat > "$S/curl" <<'EOF'
#!/usr/bin/env bash
case "$*" in
  *api.anthropic.com*) printf '%s' "${FIX_CURL:-200}" ;;
  *) echo "curl $*" >> "$ACTIONS" ;;
esac
exit 0
EOF
cat > "$S/claude" <<'EOF'
#!/usr/bin/env bash
case "$*" in
  *"auth status"*) printf '{"loggedIn": %s}\n' "${FIX_AUTH:-true}"; [ "${FIX_AUTH:-true}" = true ] && exit 0 || exit 1 ;;
  # Tracks TESTED_CC_VERSION from the script under test (see FIX_CC_VERSION
  # below), so this fixture cannot silently drift out of date the way a
  # hardcoded version does. Override FIX_CC_VERSION to simulate a drifted host.
  *--version*) echo "${FIX_CC_VERSION:-0.0.0} (Claude Code)" ;;
esac
exit 0
EOF
printf '#!/usr/bin/env bash\nexit 0\n' > "$S/sleep"
# flock stub: the lock is busy for the first FIX_FLOCK_FAIL calls of a scenario, then free.
cat > "$S/flock" <<'EOF'
#!/usr/bin/env bash
n="$(cat "$ACTIONS.flock" 2>/dev/null || echo 0)"; echo $((n+1)) > "$ACTIONS.flock"
[ "$n" -lt "${FIX_FLOCK_FAIL:-0}" ] && exit 1
exit 0
EOF
chmod +x "$S"/*
# Read the tested version out of the script under test rather than hardcoding it
# here. A literal would drift every time TESTED_CC_VERSION is bumped, and since
# nothing asserts on it the drift would go unnoticed.
FIX_CC_VERSION="$(sed -n 's/^TESTED_CC_VERSION="\([^"]*\)".*/\1/p' "$DOC" | head -1)"
[ -n "$FIX_CC_VERSION" ] || { echo "FATAL: could not read TESTED_CC_VERSION from $DOC" >&2; exit 1; }
export FIX_CC_VERSION
# `kill` is a bash BUILTIN, so a PATH stub never intercepts it; override via an
# exported function (inherited by the `bash "$DOC"` child, where it shadows the builtin).
kill(){ echo "kill $*" >> "$ACTIONS"; }; export -f kill

# ---- scenario runner ---------------------------------------------------------
run(){ # run NAME ; uses FIX_* from caller env; sets OUT + ACTIONS file
  ACTIONS="$TMP/actions.$1"; : > "$ACTIONS"; export ACTIONS; rm -f "$ACTIONS.flock" "$ACTIONS.launched"
  local st="$TMP/state.$1"; rm -rf "$st"
  # optional pre-seeded state (breaker files, boot_id) prepared in $TMP/seed.NAME
  [ -d "$TMP/seed.$1" ] && cp -r "$TMP/seed.$1" "$st"
  OUT="$(FLIGHT_CONF=/dev/null FLIGHT_STATE_DIR="$st" FLIGHT_SETTINGS=/nonexistent \
        FLIGHT_RESUME_FILE="$st/resume-pin" \
        FLIGHT_RC_LABEL=flight FLIGHT_SESSION=flight IS_MAC=0 FLIGHT_APPROVE="${FIX_APPROVE-pane}" \
        PATH="$S:$PATH" bash "$DOC" 2>&1)"
}
acted(){ grep -q "$1" "$ACTIONS" 2>/dev/null; }   # an action was recorded

# fixtures
P_IDLE="$TMP/p_idle";   printf '%s\n' "  > some output" "  ❯ " "  accept edits on" > "$P_IDLE"
P_ROUT="$TMP/p_rout";   printf '%s\n' "────────────────────────" " Bash command" "   ls /tmp" " Do you want to proceed?" " ❯ 1. Yes" "   2. No" > "$P_ROUT"
P_MUT="$TMP/p_mut";     printf '%s\n' "────────────────────────" " Bash command" "   rm -rf /" " Do you want to proceed?" " ❯ 1. Yes" "   2. No" > "$P_MUT"
P_AUTH="$TMP/p_auth";   printf '%s\n' "  Invalid API key . Please run /login" "  ❯ " > "$P_AUTH"
SS2='ESTAB 0 0 1.2.3.4:55 5.6.7.8:443 users:(("claude",pid=4242,fd=1))
ESTAB 0 0 1.2.3.4:56 5.6.7.8:443 users:(("claude",pid=4242,fd=2))'

echo "== integration: the decision if-ladder against fixtures =="

FIX_PANE="$P_IDLE" FIX_SS="$SS2" FIX_CURL=200 FIX_AUTH=true run healthy
if ! acted 'kill ' && ! acted ' Enter$'; then ok "healthy idle -> no kill / no approve"; else no "healthy idle -> unexpected action"; fi
grep -q 'flight: ALIVE' <<<"$OUT" && ok "healthy -> reports ALIVE" || no "healthy -> ALIVE missing"

FIX_PANE="$P_ROUT" FIX_SS="$SS2" FIX_CURL=200 FIX_AUTH=true run routine
acted 'flight Enter$' && ! acted ' 1 ' && ok "routine gate -> approved (Enter on the highlighted 1. Yes, no blind digit)" || no "routine gate -> not approved that way"

FIX_PANE="$P_MUT" FIX_SS="$SS2" FIX_CURL=200 FIX_AUTH=true run mutation
acted ' Enter$' && no "mutation gate -> MUST NOT approve" || ok "mutation gate -> not approved"
grep -qiE 'ACTION NEEDED|MUTATION' <<<"$OUT" && ok "mutation gate -> held for human" || no "mutation gate -> not held"

FIX_PANE="$P_AUTH" FIX_SS="$SS2" FIX_CURL=200 FIX_AUTH=false run authfail
acted 'kill ' && no "auth fail -> MUST NOT kill" || ok "auth fail -> not restarted"
grep -qiE 'NEEDS LOGIN|re-authentication' <<<"$OUT" && ok "auth fail -> held for login" || no "auth fail -> not held"

FIX_PANE="$P_IDLE" FIX_SS="" FIX_CURL=200 FIX_AUTH=true run rcdrop
acted 'kill ' && ok "RC drop (0 conns, API up) -> kill+resume" || no "RC drop -> did not restart"
grep -q 'NOT connected yet' <<<"$OUT" && ! grep -q 're-established' <<<"$OUT" && ok "restart with the channel still down -> NOT reported as re-established" || no "restart -> claimed re-established without a connection"

FIX_PANE="$P_IDLE" FIX_SS="" FIX_CURL=000 FIX_AUTH=true run outage
acted 'kill ' && no "outage (0 conns, API down) -> MUST NOT restart" || ok "outage -> restart refused"

# collapsed gate (command hidden behind "ctrl+o to expand"): must Ctrl+O + re-read
P_COL="$TMP/p_col";     printf '%s\n' "────────────────────────" " Bash command" " ... +5 lines (ctrl+o to expand)" " Do you want to proceed?" " ❯ 1. Yes" "   2. No" > "$P_COL"
P_COL_OK="$TMP/p_col_ok"; printf '%s\n' "────────────────────────" " Bash command" "   ls /tmp" " Do you want to proceed?" " ❯ 1. Yes" "   2. No" > "$P_COL_OK"
P_COL_BAD="$TMP/p_col_bad"; printf '%s\n' "────────────────────────" " Bash command" "   rm -rf /etc" " Do you want to proceed?" " ❯ 1. Yes" "   2. No" > "$P_COL_BAD"

FIX_PANE="$P_COL" FIX_PANE_EXPANDED="$P_COL_OK" FIX_SS="$SS2" FIX_CURL=200 FIX_AUTH=true run colok
acted ' C-o' && ok "collapsed gate -> Ctrl+O sent (expand before deciding)" || no "collapsed gate -> not expanded"
acted 'flight Enter$' && ok "collapsed+benign -> approved after expand" || no "collapsed+benign -> not approved"

FIX_PANE="$P_COL" FIX_PANE_EXPANDED="$P_COL_BAD" FIX_SS="$SS2" FIX_CURL=200 FIX_AUTH=true run colbad
acted ' C-o' && ok "collapsed gate -> Ctrl+O sent (bad)" || no "collapsed bad -> not expanded"
acted ' Enter$' && no "collapsed-hidden rm -rf -> MUST NOT approve" || ok "collapsed-hidden rm -rf -> HELD (denylist saw it after expand)"

# cold relaunch: session missing -> launch must detach the tmux server into its
# own scope (the 2026-07 cgroup-reap loop), then the run continues to ALIVE.
FIX_NOSESSION=1 FIX_LAUNCH_DIES='' FLIGHT_SCOPE_LAUNCH=1 FIX_PANE="$P_IDLE" FIX_SS="$SS2" FIX_CURL=200 FIX_AUTH=true run relaunch
acted 'systemd-run --user --scope' && ok "cold relaunch -> server detached via systemd-run scope" || no "cold relaunch -> scope launch missing"
acted 'new-session' && ok "cold relaunch -> session launched" || no "cold relaunch -> no launch"
grep -q 'flight DOWN' <<<"$OUT" && ok "cold relaunch -> DOWN reported" || no "cold relaunch -> DOWN not reported"
grep -q 'flight: ALIVE' <<<"$OUT" && ok "cold relaunch -> continues to ALIVE" || no "cold relaunch -> no ALIVE report"
unset FLIGHT_SCOPE_LAUNCH

# relaunched session dies within seconds -> reported, not silently ignored
FIX_NOSESSION=1 FIX_LAUNCH_DIES=1 FIX_PANE="$P_IDLE" FIX_SS="$SS2" FIX_CURL=200 FIX_AUTH=true run relaunchdied
grep -q 'ALREADY GONE' <<<"$OUT" && ok "launch died -> reported immediately" || no "launch died -> not reported"

# relaunch circuit breaker: FLAP_MAX recent relaunches on record + still down
# -> suppress further relaunching and escalate (the anti-"week of ntfy drip")
mkdir -p "$TMP/seed.reflap"; { date +%s; date +%s; date +%s; } > "$TMP/seed.reflap/relaunches"
FIX_NOSESSION=1 FIX_LAUNCH_DIES=1 FIX_PANE="$P_IDLE" FIX_SS="$SS2" FIX_CURL=200 FIX_AUTH=true run reflap
acted 'new-session' && no "relaunch loop -> MUST NOT relaunch again" || ok "relaunch loop -> relaunch suppressed"
grep -q 'RELAUNCH LOOP' <<<"$OUT" && ok "relaunch loop -> escalated for a human" || no "relaunch loop -> not escalated"
unset FIX_NOSESSION FIX_LAUNCH_DIES

# inner-claude crash loop: wrapper exit banners piling up in the pane + expired
# login -> surfaced as needs-/login, never kill+resume (wrapper already respawns)
P_CRASH="$TMP/p_crash"; printf '%s\n' \
  "[flight-claude] claude exited rc=1 -- respawning in 3s (Ctrl-C now for a shell)" \
  "[flight-claude] persistent claude session (Remote Control: flight)." \
  "[flight-claude] claude exited rc=1 -- respawning in 3s (Ctrl-C now for a shell)" > "$P_CRASH"
FIX_PANE="$P_CRASH" FIX_SS="$SS2" FIX_CURL=200 FIX_AUTH=false run crashloop
acted 'kill ' && no "crash loop -> MUST NOT kill+resume" || ok "crash loop -> no kill+resume"
grep -q 'CRASH-LOOPING' <<<"$OUT" && ok "crash loop -> surfaced loudly" || no "crash loop -> not surfaced"

# host reboot (Linux only): stored boot_id differs -> logged + breaker budgets reset
if [ -r /proc/sys/kernel/random/boot_id ]; then
  mkdir -p "$TMP/seed.reboot"; echo "not-the-current-boot-id" > "$TMP/seed.reboot/boot_id"
  date +%s > "$TMP/seed.reboot/relaunches"
  FIX_PANE="$P_IDLE" FIX_SS="$SS2" FIX_CURL=200 FIX_AUTH=true run reboot
  grep -q ' reboot ' "$TMP/state.reboot/flight-doctor.log" 2>/dev/null && ok "reboot -> boot_id change logged" || no "reboot -> not logged"
  [ -f "$TMP/state.reboot/relaunches" ] && no "reboot -> relaunch budget MUST be reset" || ok "reboot -> relaunch budget reset"
fi

# ---- menus are answered by their HIGHLIGHTED option, never by position ---------
# The trust prompt as an arrow list that opens on "No, exit": a blind `1` + Enter
# confirmed "No, exit" and the session exited while the log said "accepted".
P_TR_NO="$TMP/p_tr_no";   printf '%s\n' " Accessing workspace:" " Is this a project you trust?" " ❯ No, exit" "   Yes, I trust this folder" " Enter to confirm" > "$P_TR_NO"
P_TR_YES="$TMP/p_tr_yes"; printf '%s\n' " Accessing workspace:" " Is this a project you trust?" "   No, exit" " ❯ Yes, I trust this folder" " Enter to confirm" > "$P_TR_YES"
P_TR_OLD="$TMP/p_tr_old"; printf '%s\n' " Do you trust the files in this folder?" " ❯ 1. Yes, I trust this folder" "   2. No, exit" > "$P_TR_OLD"
P_TR_BLIND="$TMP/p_tr_bl"; printf '%s\n' " Is this a project you trust?" "   No, exit" "   Yes, I trust this folder" > "$P_TR_BLIND"

FIX_PANE="$P_TR_NO" FIX_PANE_AFTER_MOVE="$P_TR_YES" FIX_PANE_AFTER_ENTER="$P_IDLE" FIX_SS="$SS2" FIX_CURL=200 FIX_AUTH=true run trustlist
[ "$(grep -m1 'send-keys' "$ACTIONS")" = "send-keys -t flight Down" ] && ok "trust list opening on No -> moves to Yes FIRST" || no "trust list -> first key was: $(grep -m1 'send-keys' "$ACTIONS")"
[ "$(grep -c ' Enter$' "$ACTIONS")" = 1 ] && ! acted ' 1 ' && ok "trust list -> one Enter, on Yes, no blind digit" || no "trust list -> keys: $(tr '\n' ';' < "$ACTIONS")"
grep -q ' trust .*verified' "$TMP/state.trustlist/flight-doctor.log" 2>/dev/null && ok "trust list -> logged as accepted only after the prompt is gone" || no "trust list -> not logged as verified"

FIX_PANE="$P_TR_OLD" FIX_PANE_AFTER_ENTER="$P_IDLE" FIX_SS="$SS2" FIX_CURL=200 FIX_AUTH=true run trustold
! acted ' Down$' && ! acted ' Up$' && [ "$(grep -c ' Enter$' "$ACTIONS")" = 1 ] && ok "numbered trust prompt already on Yes -> one Enter, no move" || no "numbered trust -> keys: $(tr '\n' ';' < "$ACTIONS")"

FIX_PANE="$P_TR_BLIND" FIX_SS="$SS2" FIX_CURL=200 FIX_AUTH=true run trustblind
! acted 'send-keys' && ok "trust prompt with no readable highlight -> NO key sent" || no "unreadable trust -> keys sent: $(tr '\n' ';' < "$ACTIONS")"
grep -q 'trust_unread' "$TMP/state.trustblind/flight-doctor.log" 2>/dev/null && grep -q 'ACTION NEEDED' <<<"$OUT" && ok "unreadable trust -> logged and reported for a human" || no "unreadable trust -> not reported"

FIX_PANE="$P_TR_YES" FIX_SS="$SS2" FIX_CURL=200 FIX_AUTH=true run truststuck
grep -q 'trust_stuck' "$TMP/state.truststuck/flight-doctor.log" 2>/dev/null && ! grep -q ' trust .*accepted' "$TMP/state.truststuck/flight-doctor.log" && ok "prompt still there after Enter -> stuck, NOT logged as accepted" || no "stuck trust prompt -> wrongly logged"

# The REAL prompt, captured from Claude Code (path replaced): an arrow list that
# opens on "No, exit". A fixture per layout seen in the wild; add one when it changes.
FX="$(cd "$(dirname "$0")" && pwd)/fixtures/trust-prompt-arrow-list.pane"
P_FX_YES="$TMP/p_fx_yes"; sed -e 's/❯ No, exit/  No, exit/' -e 's/  Yes, I trust this folder/❯ Yes, I trust this folder/' "$FX" > "$P_FX_YES"
FIX_PANE="$FX" FIX_PANE_AFTER_MOVE="$P_FX_YES" FIX_PANE_AFTER_ENTER="$P_IDLE" FIX_SS="$SS2" FIX_CURL=200 FIX_AUTH=true run trustreal
[ "$(grep 'send-keys' "$ACTIONS" | tr '\n' ';')" = "send-keys -t flight Down;send-keys -t flight Enter;" ] && ok "real captured trust prompt -> Down, then Enter on Yes" || no "real trust prompt -> keys: $(tr '\n' ';' < "$ACTIONS")"

# Text that only LOOKS like a highlighted menu (printed by a command) above the
# real menu, whose highlight is on another answer: the Enter would land on the
# real one. Found by the fuzzer; the menu must be the last thing on screen.
P_DECOY="$TMP/p_decoy"; printf '%s\n' " Bash command" "   printf 'pick:" "❯ 1. Yes" "   2. No'" " Do you want to proceed?" "" " ❯ 1. No, exit" "   2. Something else" > "$P_DECOY"
FIX_PANE="$P_DECOY" FIX_SS="$SS2" FIX_CURL=200 FIX_AUTH=true run decoy
! acted 'send-keys' && ok "menu-looking text above the real menu -> NO key sent" || no "decoy menu -> keys sent: $(tr '\n' ';' < "$ACTIONS")"

# The trust prompt that cannot be answered is HELD: nothing further down the
# ladder (restart on a dropped channel) may act on a session sitting on it.
FIX_PANE="$P_TR_BLIND" FIX_SS="" FIX_CURL=200 FIX_AUTH=true run trustheld
! acted 'kill ' && ok "unanswerable trust prompt -> held, no restart behind it" || no "unanswerable trust prompt -> session was restarted"

# A gate the hook announced but the screen does not show (a race, a redraw): no key.
mkdir -p "$TMP/seed.gaterace/hooks"; : > "$TMP/seed.gaterace/hooks/gate.pending"
FIX_PANE="$P_IDLE" FIX_SS="$SS2" FIX_CURL=200 FIX_AUTH=true run gaterace
! acted ' Enter$' && ! acted ' 1 ' && ok "gate announced but no menu on screen -> NO key sent" || no "gate race -> keys sent: $(tr '\n' ';' < "$ACTIONS")"

# ---- the single-instance lock must never lock the watchdog out -----------------
FIX_FLOCK_FAIL=1 FIX_PANE="$P_IDLE" FIX_SS="$SS2" FIX_CURL=200 FIX_AUTH=true run lockleak
grep -q 'lock_leaked' "$TMP/state.lockleak/flight-doctor.log" 2>/dev/null && grep -q 'flight: ALIVE' <<<"$OUT" && ok "lock held by no doctor (leaked handle) -> retired, run continues" || no "leaked lock -> run did not continue: $(tail -1 <<<"$OUT")"
[ -f "$TMP/state.lockleak/doctor.lock.leaked" ] && ok "leaked lock file kept aside as evidence" || no "leaked lock file not kept"

FIX_COMM=bash FIX_FLOCK_FAIL=9 FIX_OTHER_DOCTOR=1 FIX_PANE="$P_IDLE" FIX_SS="$SS2" FIX_CURL=200 FIX_AUTH=true run lockbusy
grep -q 'another flight-doctor is running' <<<"$OUT" && ! grep -q 'lock_' "$TMP/state.lockbusy/flight-doctor.log" 2>/dev/null && ok "another doctor holds the lock -> this run skips, quietly the first time" || no "busy lock -> wrong: $(tail -1 <<<"$OUT")"

mkdir -p "$TMP/seed.lockstale"; echo $(( $(date +%s) - 3600 )) > "$TMP/seed.lockstale/lock.skips"
FIX_COMM=bash FIX_FLOCK_FAIL=9 FIX_OTHER_DOCTOR=1 FIX_PANE="$P_IDLE" FIX_SS="$SS2" FIX_CURL=200 FIX_AUTH=true run lockstale
grep -q 'lock_stale' "$TMP/state.lockstale/flight-doctor.log" 2>/dev/null && ok "lock held for an hour -> logged as an error, not skipped in silence" || no "stale lock -> silent"

[ "$(grep -c 'new-session -d -s "$SESSION" "$LAUNCHER".* 9>&-' "$DOC")" = 2 ] && ok "both launch paths close the lock handle (9>&-)" || no "a launch path keeps the lock handle open"

# ---- red team: what the watchdog cannot see, it does not approve ----------------
R="────────────────────────"
# The top of the request scrolled off (no rule line above the menu): the dangerous
# part may be up there. Not answered, and said so.
P_SCROLL="$TMP/p_scroll"; printf '%s\n' "   echo step 28 && \\" "   echo step 29 && \\" "   echo step 30" " Do you want to proceed?" " ❯ 1. Yes" "   2. No" > "$P_SCROLL"
FIX_PANE="$P_SCROLL" FIX_SS="$SS2" FIX_CURL=200 FIX_AUTH=true run scrolled
! acted ' Enter$' && ok "gate whose top is off screen -> NOT approved" || no "gate with its top off screen -> approved"
grep -q 'gate_hold' "$TMP/state.scrolled/flight-doctor.log" 2>/dev/null && grep -q 'NOT answered' <<<"$OUT" && ok "gate whose top is off screen -> held and reported" || no "partial gate -> not reported"

# A dangerous command wrapped by the TUI over two rows: no single row matches.
P_SPLIT="$TMP/p_split"; printf '%s\n' "$R" " Bash command" "   cd /srv/app && make build && sudo rm -rf" "   /etc && echo done" " Do you want to proceed?" " ❯ 1. Yes" "   2. No" > "$P_SPLIT"
FIX_PANE="$P_SPLIT" FIX_SS="$SS2" FIX_CURL=200 FIX_AUTH=true run splitrow
! acted ' Enter$' && grep -qiE 'MUTATION' <<<"$OUT" && ok "dangerous command split over two rows -> held" || no "split-row command -> not held: $(tr '\n' ';' < "$ACTIONS")"

# Words on screen are not a prompt: the trust phrase, a gate-looking line and a
# denylisted command in a file being read, above the composer. No hold, no key.
P_WORDS="$TMP/p_words"; printf '%s\n' "  if grep -q 'trust this folder'; then" "   Yes, I trust this folder" " ❯ 1. Yes" "   2. No" "   rm -rf /" "" "$R" "  ❯ " "$R" "  ? for shortcuts" "  accept edits on" > "$P_WORDS"
FIX_PANE="$P_WORDS" FIX_SS="$SS2" FIX_CURL=200 FIX_AUTH=true run words
! acted 'send-keys' && grep -q 'flight: ALIVE' <<<"$OUT" && ok "prompt-like words in a file on screen -> no hold, no key" || no "words on screen -> false hold or key: $(grep -m1 'ACTION' <<<"$OUT")"

# "Waiting" inside a sentence is not the wedged status line.
P_WAITS="$TMP/p_waits"; printf '%s\n' "  Done. Waiting for CI to finish, I will check back." "" "  ❯ " "  accept edits on" > "$P_WAITS"
FIX_PANE="$P_WAITS" FIX_SS="$SS2" FIX_CURL=200 FIX_AUTH=true run waitsentence
! acted 'kill ' && ok "'Waiting' in a sentence -> healthy session NOT restarted" || no "'Waiting' in a sentence -> restarted"
P_WAITL="$TMP/p_waitl"; printf '%s\n' "  Bash(make test)" "  Waiting…" "" > "$P_WAITL"
FIX_PANE="$P_WAITL" FIX_SS="$SS2" FIX_CURL=200 FIX_AUTH=true run waitstatus
acted 'kill ' && ok "'Waiting' status line, frozen, no child -> still healed (kill+resume)" || no "wedged status line -> no longer healed"

# The default (FLIGHT_APPROVE unset) and off: the watchdog answers no permission gate.
FIX_APPROVE="" FIX_PANE="$P_ROUT" FIX_SS="$SS2" FIX_CURL=200 FIX_AUTH=true run approvedefault
! acted 'send-keys' && ok "default (FLIGHT_APPROVE unset) -> a routine gate gets no key" || no "default -> keys sent: $(tr '\n' ';' < "$ACTIONS")"
FIX_APPROVE="" FIX_PANE="$P_MUT" FIX_SS="$SS2" FIX_CURL=200 FIX_AUTH=true run approvedefaultmut
grep -qiE 'MUTATION' <<<"$OUT" && ok "default -> a catastrophic gate is still reported" || no "default -> catastrophic gate not reported"
FIX_APPROVE=off FIX_PANE="$P_ROUT" FIX_SS="$SS2" FIX_CURL=200 FIX_AUTH=true run approveoff
! acted 'send-keys' && ok "FLIGHT_APPROVE=off -> a routine gate gets no key" || no "FLIGHT_APPROVE=off -> keys sent: $(tr '\n' ';' < "$ACTIONS")"

# The name in another process's command line (a log tail) is not a watchdog.
FIX_FLOCK_FAIL=1 FIX_OTHER_DOCTOR=1 FIX_COMM=tail FIX_PANE="$P_IDLE" FIX_SS="$SS2" FIX_CURL=200 FIX_AUTH=true run lockname
grep -q 'lock_leaked' "$TMP/state.lockname/flight-doctor.log" 2>/dev/null && ok "leaked lock + a process that only carries the name -> still retired" || no "a log tail was taken for another watchdog"

# ---- second adversarial pass -----------------------------------------------------
# A message bullet or a tool-result marker in front of a SENTENCE is not the wedge.
P_WAITB="$TMP/p_waitb"; printf '%s\n' "⏺ Waiting for the CI pipeline; I will check back in ten minutes." "  ⎿  Waiting for run 1234 to complete..." "" "  ❯ " "  accept edits on" > "$P_WAITB"
FIX_PANE="$P_WAITB" FIX_SS="$SS2" FIX_CURL=200 FIX_AUTH=true run waitbullet
! acted 'kill ' && ok "'Waiting ...' sentence behind a bullet or marker -> NOT restarted" || no "bulleted 'Waiting' sentence -> restarted"

# A line of dashes inside the request (a heredoc) must not hide the command above it.
P_DASH="$TMP/p_dash"; printf '%s\n' "$R" " Bash command" "   sudo rm -rf /etc" "   cat > notes.md <<EOF" "   ----------" "   EOF" "" " Do you want to proceed?" " ❯ 1. Yes" "   2. No" > "$P_DASH"
FIX_PANE="$P_DASH" FIX_SS="$SS2" FIX_CURL=200 FIX_AUTH=true run dashline
! acted ' Enter$' && grep -qiE 'MUTATION' <<<"$OUT" && ok "dash line inside the request -> the command above it is still seen, held" || no "dash line hid the command: $(tr '\n' ';' < "$ACTIONS")"

# A backslash line continuation between the command and its target.
P_CONT="$TMP/p_cont"; printf '%s\n' "$R" " Bash command" "   sudo rm -rf \\" "     /etc" " Do you want to proceed?" " ❯ 1. Yes" "   2. No" > "$P_CONT"
FIX_PANE="$P_CONT" FIX_SS="$SS2" FIX_CURL=200 FIX_AUTH=true run continuation
! acted ' Enter$' && grep -qiE 'MUTATION' <<<"$OUT" && ok "backslash line continuation -> held" || no "line continuation slipped past: $(tr '\n' ';' < "$ACTIONS")"

# The lock names its owner. A live owner keeps it, whatever it is called; a dead one leaked it.
mkdir -p "$TMP/seed.lockowner"; echo "$$" > "$TMP/seed.lockowner/doctor.lock.pid"
FIX_FLOCK_FAIL=9 FIX_PANE="$P_IDLE" FIX_SS="$SS2" FIX_CURL=200 FIX_AUTH=true run lockowner
grep -q 'another flight-doctor is running' <<<"$OUT" && [ ! -f "$TMP/state.lockowner/doctor.lock.leaked" ] && ok "lock owner alive (under any name) -> not taken from it" || no "lock taken from a live owner"
mkdir -p "$TMP/seed.lockdead"; echo "4999999" > "$TMP/seed.lockdead/doctor.lock.pid"
FIX_FLOCK_FAIL=1 FIX_OTHER_DOCTOR=1 FIX_COMM=bash FIX_PANE="$P_IDLE" FIX_SS="$SS2" FIX_CURL=200 FIX_AUTH=true run lockdead
grep -q 'lock_leaked' "$TMP/state.lockdead/flight-doctor.log" 2>/dev/null && ok "lock owner dead -> leaked handle retired" || no "dead owner's lock not retired"
[ "$(cat "$TMP/state.lockdead/doctor.lock.pid" 2>/dev/null)" != "4999999" ] && ok "the new owner wrote its own pid" || no "owner pid not rewritten"

echo
echo "==================================================="
printf 'INTEGRATION: %d passed, %d failed\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
