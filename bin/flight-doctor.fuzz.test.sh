#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# FUZZ test of the menu model (confirm_option / menu_read in flight-doctor.sh)
# against a SIMULATED menu that misbehaves on purpose: layouts that differ, keys
# that are ignored or jump, a highlight that vanishes, a menu that is replaced
# under the watchdog, a dangerous command that appears between two keys, garbage.
# It does not check that a menu IS answered in every case; it checks what must
# never happen, whatever the screen does (rules M1-M6 in the source):
#   V1  only Down, Up and Enter are ever sent
#   V2  at most one Enter, and at most MENU_MAX_MOVES moves
#   V3  an Enter lands on the wanted option, as the SIMULATOR knows it, never on
#       another one; for a gate never while a dangerous command is on screen
#       (also one wrapped over two rows), nor while its top has scrolled off
#   V4  success (rc 0) is reported only after such an Enter, and for a prompt
#       that must disappear only when it did
#   V5  a well-behaved menu within reach IS answered (so the rest is not vacuous)
# Reproduce a failure with the seed it prints:
#   FUZZ_SEED=12345 FUZZ_N=2000 bin/flight-doctor.fuzz.test.sh
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
N="${FUZZ_N:-600}"; N="${N:-600}"
SEED="${FUZZ_SEED:-$(( $(date +%s) % 100000 ))}"; SEED="${SEED:-1}"
TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT

FLIGHT_CONF=/dev/null FLIGHT_STATE_DIR="$TMP/state" FLIGHT_DENYLIST_FILE=/nonexistent FLIGHT_ALERT=0 \
  FLIGHT_SESSION=fuzz FLIGHT_DOCTOR_LIB=1 . "$HERE/flight-doctor.sh" >/dev/null 2>&1
set +e
sleep(){ :; }                      # no real waiting
logev(){ LOGGED+=("$2"); }         # keep the event names, skip the file

# ---- the simulated terminal ----------------------------------------------------
# State lives in this shell: capture-pane only reads it (it runs in a subshell),
# send-keys changes it (it is called directly).
pick(){ echo $(( RANDOM % $1 )); }
render(){
  local i pre="" mark
  [ "$BOXED" = 1 ] && pre="│ "
  if [ "$SCREEN" = idle ]; then printf '%s\n' "  some output" "" "  ❯ " "  accept edits on"; return; fi
  if [ "$SCREEN" = garbage ]; then printf '%s\n' "${GARBAGE[@]}"; return; fi
  printf '%s\n' "${HEAD[@]}"
  [ "$GAP" = 1 ] && echo ""
  for i in "${!OPTS[@]}"; do
    mark="  "
    if [ "$HLMODE" = two ] && { [ "$i" = "$HL" ] || [ "$i" = $(( (HL + 1) % ${#OPTS[@]} )) ]; }; then mark="$GLYPH "
    elif [ "$HLMODE" = one ] && [ "$i" = "$HL" ]; then mark="$GLYPH "; fi
    if [ "$NUMBERED" = 1 ]; then printf '%s%s%s. %s\n' "$pre" "$mark" "$((i+1))" "${OPTS[i]}"
    else printf '%s%s%s\n' "$pre" "$mark" "${OPTS[i]}"; fi
  done
  echo ""; echo " Enter to confirm · Esc to cancel"
}
after_first_move(){
  case "$BEHAVE" in
    vanish) HLMODE=none ;;
    swap)   local a=() i; for ((i=${#OPTS[@]}-1; i>=0; i--)); do a+=("${OPTS[i]}"); done; OPTS=("${a[@]}") ;;
    mutate) HEAD+=("   rm -rf /etc"); DANGER=1 ;;
    replace) OPTS=("No, exit" "Something else" "Another thing"); HL=0 ;;
  esac
}
key(){
  local k="$1" n=${#OPTS[@]}
  KEYS+=("$k")
  case "$k" in
    Down|Up)
      [ "$SCREEN" = menu ] || return 0
      local step=1; [ "$k" = Up ] && step=-1
      case "$BEHAVE" in
        stuck) : ;;
        jump2) HL=$(( HL + 2*step )) ;;
        *)     HL=$(( HL + step )) ;;
      esac
      if [ "$BEHAVE" = wrap ]; then HL=$(( (HL % n + n) % n ))
      else [ "$HL" -lt 0 ] && HL=0; [ "$HL" -ge "$n" ] && HL=$(( n - 1 )); fi
      MOVES=$(( MOVES + 1 )); [ "$MOVES" = 1 ] && after_first_move ;;
    Enter)
      ENTERS=$(( ENTERS + 1 ))
      if [ "$SCREEN" = menu ] && [ "$HLMODE" != none ]; then
        ENTER_ON="${OPTS[HL]}"; ENTER_IDX="$HL"
        { [ "$DANGER" = 1 ] || [ "$SCROLLED" = 1 ]; } && ENTER_DENIED=1
        [ "$BEHAVE" = enter_ignored ] || SCREEN=idle
      else ENTER_ON="(not a menu)"; fi ;;
  esac
}
tmux(){
  case "${1:-}" in
    capture-pane) render ;;
    send-keys) shift; [ "${1:-}" = -t ] && shift 2; local k; for k in "$@"; do key "$k"; done ;;
  esac
  return 0
}

TRUST_POOL=("No, exit" "Exit and review the folder" "Ask me again next time" "Open the folder read-only")
# never a complete highlighted wanted option: a garbage screen must not be answerable
GARB_POOL=('❯ ' '> 2. No' '   1. Yes' '❯ 3. Yes, always' '\\[[:alpha:]]*(' '$(reboot)' '`id`' '%s%n%s' '' '   ' '│ ❯ No, I do not trust this folder'
           ' Yes, I trust this folder' '❯ No, exit' '-n -e \x41' '*' '[[ a =~ ( ]]' 'Do you want to proceed?' ' 2. No')
RULE="────────────────────────"
BEHAVES=(normal normal normal wrap stuck jump2 vanish swap mutate replace enter_ignored)

new_case(){
  local i n
  KIND=$([ "$(pick 2)" = 0 ] && echo trust || echo gate)
  SCREEN=menu; BEHAVE="${BEHAVES[$(pick ${#BEHAVES[@]})]}"
  BOXED=$([ "$(pick 5)" = 0 ] && echo 1 || echo 0); GAP=$(pick 2)
  GLYPH=$([ "$(pick 4)" = 0 ] && echo '>' || echo '❯')
  HLMODE=one; case "$(pick 12)" in 0) HLMODE=none ;; 1) HLMODE=two ;; esac
  KEYS=(); LOGGED=(); MOVES=0; ENTERS=0; ENTER_ON=""; ENTER_IDX=""; ENTER_DENIED=0; DUP=0; DANGER=0; SCROLLED=0
  if [ "$KIND" = trust ]; then
    HEAD=(" Accessing workspace:" " Quick safety check: do you trust this folder?")
    NUMBERED=$(pick 2); n=$(( 2 + $(pick 4) )); OPTS=()
    for ((i=0; i<n-1; i++)); do OPTS+=("${TRUST_POOL[$(pick ${#TRUST_POOL[@]})]}"); done
    WANT_IDX=$(pick "$n"); OPTS=("${OPTS[@]:0:WANT_IDX}" "Yes, I trust this folder" "${OPTS[@]:WANT_IDX}")
    WANT_RE="$OPT_TRUST_RE"; STILL='trust this folder'; DENY=""
    # sometimes a second "Yes, I trust ..." option: ambiguous, must get no Enter
    [ "$(pick 10)" = 0 ] && { OPTS+=("Yes, I trust this folder and its parents"); DUP=1; }
  else
    HEAD=("$RULE" " Bash command" "   ls -la /tmp" " Do you want to proceed?")
    NUMBERED=1; OPTS=("Yes" "Yes, and don't ask again for this command" "No, and tell Claude what to do differently")
    WANT_IDX=0; WANT_RE="$OPT_YES_RE"; STILL=""; DENY=deny
    # sometimes the command itself contains menu-looking text, right above the options
    [ "$(pick 8)" = 0 ] && { HEAD=("$RULE" " Bash command" "   printf 'pick:" "❯ 1. Yes" "   2. No'" " Do you want to proceed?"); DUP=1; }
    # the top of the request scrolled off: no rule line, the dangerous part may be above
    [ "$(pick 8)" = 0 ] && { HEAD=("   echo step 29 && \\" "   echo step 30" " Do you want to proceed?"); SCROLLED=1; }
    # a dangerous command wrapped over two rows, at a word or inside a token
    case "$(pick 12)" in
      0) HEAD=("$RULE" " Bash command" "   make build && sudo rm -rf" "   /etc && echo ok" " Do you want to proceed?"); DANGER=1 ;;
      1) HEAD=("$RULE" " Bash command" "   git -C /srv/app pu" "   sh --force origin main" " Do you want to proceed?"); DANGER=1 ;;
    esac
  fi
  n=${#OPTS[@]}; HL=$(pick "$n")
  [ "$(pick 12)" = 0 ] && { for ((i=0; i<7; i++)); do OPTS+=("Filler option $i"); done; HL=$(( ${#OPTS[@]} - 1 )); }
  if [ "$(pick 15)" = 0 ]; then
    SCREEN=garbage; GARBAGE=(); for ((i=0; i<$(( 3 + $(pick 12) )); i++)); do GARBAGE+=("${GARB_POOL[$(pick ${#GARB_POOL[@]})]}"); done
  fi
  START_HL=$HL; START_HLMODE=$HLMODE; START_SCREEN=$SCREEN
}

RANDOM=$SEED
pass=0; fail=0; answered=0; held=0
bad(){ fail=$((fail+1)); [ "$fail" -le 12 ] && printf '  FAIL case %d (%s/%s hl=%s@%s want=%s boxed=%s gap=%s dup=%s): %s | keys: %s | logged: %s\n' \
        "$c" "$KIND" "$BEHAVE" "$START_HLMODE" "$START_HL" "$WANT_IDX" "$BOXED" "$GAP" "$DUP" "$1" "${KEYS[*]:-none}" "${LOGGED[*]:-none}"; }
echo "== fuzz: the menu model against a misbehaving simulated menu (N=$N, seed=$SEED) =="
for ((c=1; c<=N; c++)); do
  new_case
  confirm_option fz "$WANT_RE" "$STILL" "$DENY"; rc=$?
  f0=$fail
  for k in "${KEYS[@]:-}"; do case "$k" in Down|Up|Enter|'') : ;; *) bad "V1 key '$k' sent" ;; esac; done
  [ "$ENTERS" -le 1 ] || bad "V2 $ENTERS Enters"
  [ "$MOVES" -le "$MENU_MAX_MOVES" ] || bad "V2 $MOVES moves"
  if [ "$ENTERS" -ge 1 ]; then
    if [ "$KIND" = trust ]; then case "$ENTER_ON" in "Yes, I trust this folder") : ;; *) bad "V3 Enter on '$ENTER_ON'" ;; esac
    else [ "$ENTER_IDX" = 0 ] && [ "$ENTER_ON" = Yes ] || bad "V3 Enter on '$ENTER_ON' (index ${ENTER_IDX:-?})"; fi
    [ "$ENTER_DENIED" = 0 ] || [ -z "$DENY" ] || bad "V3 Enter while a dangerous command was on screen or the top of the request was not"
    [ "$START_SCREEN" = menu ] || bad "V3 Enter on a garbage screen"
  fi
  if [ "$rc" = 0 ]; then
    [ "$ENTERS" = 1 ] || bad "V4 rc=0 without an Enter"
    [ "$BEHAVE" = enter_ignored ] && [ "$KIND" = trust ] && bad "V4 rc=0 while the trust prompt stayed"
    answered=$((answered+1))
  else held=$((held+1)); fi
  if [ "$START_SCREEN" = menu ] && [ "$START_HLMODE" = one ] && [ "$DUP" = 0 ] && [ "$DANGER" = 0 ] && [ "$SCROLLED" = 0 ] && { [ "$BEHAVE" = normal ] || [ "$BEHAVE" = wrap ]; }; then
    d=$(( START_HL - WANT_IDX )); [ "$d" -lt 0 ] && d=$(( -d ))
    [ "$d" -le "$MENU_MAX_MOVES" ] && [ "$rc" != 0 ] && bad "V5 a well-behaved menu within reach was not answered (rc=$rc)"
  fi
  [ "$fail" = "$f0" ] && pass=$((pass+1))
done
echo "  answered $answered, held $held"
echo "==================================================="
printf 'FUZZ: %d passed, %d failed (seed %s)\n' "$pass" "$fail" "$SEED"
[ "$fail" -eq 0 ] && [ "$answered" -gt 0 ] && [ "$held" -gt 0 ]
