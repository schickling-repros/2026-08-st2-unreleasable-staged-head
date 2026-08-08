#!/usr/bin/env bash
# Reproduction: `st2 ding` releases a staged head whose payload is positively proven gone only when
# that head is an ARCHIVED message. Two other head kinds reach the same state and are never released
# and never re-pasted, so they own the FIFO for the life of the sidecar.
#
# Two arms at one pinned revision, same fixture, one variable — the kind of head:
#
#   ARM 1  unread `Message` head   sealed;  CONTROL: archive it  -> RELEASES  (this is #152 working)
#   ARM 2  `Adopted` head          sealed;  CONTROL: archive it  -> STILL SEALED
#
# Arm 1 is the positive control for arm 2: it proves the instrument detects a release when one
# happens, so arm 2's non-release is a property of the head kind rather than of a blind harness.
set -euo pipefail

NBSP=$' '  # Claude renders its composer prompt as U+276F + U+00A0
RULE="$(printf '─%.0s' {1..80})"

monotonic_ms() { awk '{ printf "%.0f\n", $1 * 1000 }' /proc/uptime; }

log_count() {
  awk -v pattern="$1" 'index($0, pattern) { count += 1 } END { print count + 0 }' "$REPRO_PTY_LOG"
}

# Two independent substrings, so "every send of kind=head, in any phase" is expressible.
log_count_both() {
  awk -v a="$1" -v b="$2" 'index($0, a) && index($0, b) { count += 1 } END { print count + 0 }' \
    "$REPRO_PTY_LOG"
}

wait_for_count() {
  local pattern="$1" minimum="$2" timeout_ms="$3" label="$4"
  local deadline count
  deadline=$(( $(monotonic_ms) + timeout_ms ))
  while true; do
    count="$(log_count "$pattern")"
    if (( count >= minimum )); then return 0; fi
    if (( $(monotonic_ms) >= deadline )); then
      printf 'FAIL: collected %s %s; expected at least %s\n' "$count" "$label" "$minimum" >&2
      return 1
    fi
    sleep 0.1
  done
}

# ---------------------------------------------------------------------------
# Synthetic provider fixture: one Claude-shaped pane.
#
# It never reads stdin, so a bracketed paste never appears on screen. That is the point: it models a
# pane whose composer does not hold the notice st2 believes it owns. A positively parseable, empty
# composer is what makes the adapter return `NotRetained` rather than the fail-closed `Unproven`.
#
# `REPRO_FIXTURE_NOTICE` pre-loads the composer with an exact notice, and `REPRO_FIXTURE_BLOCKED`
# puts an interaction-blocking string on screen. Together they let a sidecar ADOPT an on-screen
# payload at startup without immediately submitting it. SIGUSR1 clears both.
# ---------------------------------------------------------------------------
fixture_main() {
  local composer="${REPRO_FIXTURE_NOTICE:-}" blocked="${REPRO_FIXTURE_BLOCKED:-no}" state='READY'

  render() {
    printf '\033[2J\033[H'
    printf 'Synthetic Claude-shaped provider fixture\n'
    printf 'FIXTURE_STATE=%s\n' "$state"
    if [[ "$blocked" == 'yes' ]]; then
      printf '  running a tool (esc to interrupt)\n'
    else
      printf '\n'
    fi
    printf '%s\n' "$RULE"
    printf '❯%s%s\n' "$NBSP" "$composer"
    printf '%s\n' "$RULE"
    printf '  synthetic.seat | model | 20%%\n'
    printf '  ⏵⏵ bypass permissions on (shift+tab to cycle) · ← for agents\n'
  }

  # The payload leaves the composer and the pane goes idle: the exact transition under test.
  strip_payload() { composer=''; blocked='no'; state='STRIPPED'; render; }

  printf '%s\n' "$$" > "$REPRO_FIXTURE_PID"
  stty -echo -icanon 2>/dev/null || true
  trap strip_payload USR1
  render
  while true; do sleep 0.2; done
}

# ---------------------------------------------------------------------------
# `pty` shim: records every send/peek the sidecar makes, then execs the real binary.
# ---------------------------------------------------------------------------
shim_main() {
  local operation="${1:-unknown}" kind='other' has_return='no' argument status
  if [[ "$*" == *"$REPRO_HEAD_NONCE"* ]]; then kind='head'; fi
  if [[ "$*" == *"$REPRO_LATER_NONCE"* ]]; then kind='later'; fi
  # The distinctive middle of st2's RECOVERY_POKE, matched as a substring of the pasted payload.
  if [[ "$*" == *'unread st2 messages remain'* ]]; then kind='recovery'; fi
  for argument in "$@"; do
    if [[ "$argument" == 'key:return' ]]; then has_return='yes'; fi
  done
  case "$operation" in
    send|peek)
      printf '%s op=%s phase=%s kind=%s has_return=%s\n' \
        "$(monotonic_ms)" "$operation" "$(<"$REPRO_PHASE_FILE")" "$kind" "$has_return" \
        >> "$REPRO_PTY_LOG"
      ;;
  esac
  set +e
  "$REPRO_REAL_PTY" "$@"
  status=$?
  set -e
  return "$status"
}

cleanup() {
  local status=$?
  if [[ -n "${REPRO_SIDECAR_PID:-}" ]]; then
    kill "$REPRO_SIDECAR_PID" >/dev/null 2>&1 || true
    wait "$REPRO_SIDECAR_PID" >/dev/null 2>&1 || true
  fi
  if [[ -n "${REPRO_REAL_PTY:-}" && -n "${REPRO_SESSION:-}" ]]; then
    PTY_ROOT="${REPRO_PTY_ROOT:-}" "$REPRO_REAL_PTY" kill "$REPRO_SESSION" >/dev/null 2>&1 || true
    PTY_ROOT="${REPRO_PTY_ROOT:-}" "$REPRO_REAL_PTY" rm "$REPRO_SESSION" >/dev/null 2>&1 || true
  fi
  if [[ -n "${REPRO_ROOT:-}" ]]; then
    case "$REPRO_ROOT" in
      "${TMPDIR:-/tmp}"/st2-unreleasable-head.*) rm -rf -- "${REPRO_ROOT:?}" ;;
      *) printf 'REFUSING cleanup outside reproduction prefix: %s\n' "$REPRO_ROOT" >&2; status=1 ;;
    esac
  fi
  if (( status != 0 )); then printf 'RUN_RESULT=INCONCLUSIVE\n' >&2; fi
  exit "$status"
}

# `poke_text` for one message, reconstructed from its filename. The `[id:…]` is the filename's
# rand6 suffix. Subject and sender here are ASCII with single spaces, so st2's whitespace
# normalization is the identity and the reconstruction is exact.
notice_text_for() {
  local filename="$1" subject="$2" sender="$3" rand6
  rand6="${filename##*-}"
  rand6="${rand6%.md}"
  printf '[DING] new st2 message: [id:%s] %s (from %s); check your inbox' \
    "$rand6" "$subject" "$sender"
}

setup_run() {
  local self
  self="$(readlink -f "$0")"
  REPRO_REAL_PTY="$(command -v pty)"
  REPRO_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/st2-unreleasable-head.XXXXXX")"
  REPRO_PTY_ROOT="$REPRO_ROOT/pty"
  REPRO_SESSION='repro.recipient'
  REPRO_HEAD_NONCE="head$(monotonic_ms)x$$"
  REPRO_LATER_NONCE="later$(monotonic_ms)x$$"
  REPRO_PTY_LOG="$REPRO_ROOT/pty-invocations.log"
  REPRO_PHASE_FILE="$REPRO_ROOT/phase"
  REPRO_FIXTURE_PID="$REPRO_ROOT/fixture.pid"
  export REPRO_REAL_PTY REPRO_ROOT REPRO_PTY_ROOT REPRO_SESSION
  export REPRO_HEAD_NONCE REPRO_LATER_NONCE REPRO_PTY_LOG REPRO_PHASE_FILE REPRO_FIXTURE_PID
  export NBSP RULE
  mkdir -p "$REPRO_PTY_ROOT" "$REPRO_ROOT/bus" "$REPRO_ROOT/state" "$REPRO_ROOT/shim"
  : > "$REPRO_PTY_LOG"
  printf 'boot\n' > "$REPRO_PHASE_FILE"
  ln -s "$self" "$REPRO_ROOT/shim/pty"
  trap cleanup EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM
}

start_fixture() {
  local self
  self="$(readlink -f "$0")"
  PTY_ROOT="$REPRO_PTY_ROOT" "$REPRO_REAL_PTY" run -d \
    --id "$REPRO_SESSION" --name 'Synthetic Claude-shaped pane' --tag keep=true \
    -- bash "$self" --fixture >/dev/null
  PTY_ROOT="$REPRO_PTY_ROOT" "$REPRO_REAL_PTY" peek \
    --wait 'FIXTURE_STATE=READY' -t 10 --plain "$REPRO_SESSION" >/dev/null
}

start_sidecar() {
  local sidecar_log="$1" expect_backlog="$2" deadline
  PATH="$REPRO_ROOT/shim:$PATH" PTY_ROOT="$REPRO_PTY_ROOT" XDG_STATE_HOME="$REPRO_ROOT/state" \
    "$REPRO_ST2" ding "$REPRO_SESSION" --identity "$REPRO_SESSION" \
      --root "$REPRO_ROOT/bus" --host repro --interval 200 > "$sidecar_log" 2>&1 &
  REPRO_SIDECAR_PID=$!
  deadline=$(( $(monotonic_ms) + 15000 ))
  until grep -q 'ready — found' "$sidecar_log" 2>/dev/null; do
    if (( $(monotonic_ms) >= deadline )); then
      printf 'FAIL: sidecar never reported ready\n' >&2
      sed 's/^/  sidecar| /' "$sidecar_log" >&2
      return 1
    fi
    sleep 0.1
  done
  if ! grep -q "found $expect_backlog existing unread" "$sidecar_log"; then
    printf 'FAIL: sidecar did not start with a backlog of %s\n' "$expect_backlog" >&2
    sed 's/^/  sidecar| /' "$sidecar_log" >&2
    return 1
  fi
}

assert_healthy() {
  local sidecar_log="$1" phase="$2" peeks
  peeks="$(log_count "op=peek phase=$phase")"
  if (( peeks < 2 )); then
    printf 'FAIL: sidecar made %s composer observations in phase %s; expected at least 2\n' \
      "$peeks" "$phase" >&2
    return 1
  fi
  if grep -qE 'st2 ding: (timed out|.*failed|.*ambiguous)' "$sidecar_log"; then
    printf 'FAIL: sidecar log contains an error, so this run is not the release-gap path\n' >&2
    sed 's/^/  sidecar| /' "$sidecar_log" >&2
    return 1
  fi
  kill -0 "$REPRO_SIDECAR_PID"
  PTY_ROOT="$REPRO_PTY_ROOT" "$REPRO_REAL_PTY" list --json |
    jq -e --arg id "$REPRO_SESSION" 'any(.name == $id and .status == "running")' >/dev/null
  printf '%s' "$peeks"
}

# ---------------------------------------------------------------------------
# ARM 1 — an unread `Message` head. Archiving releases it: #152 working.
# ---------------------------------------------------------------------------
arm_message() {
  local sidecar_log head_file peeks

  setup_run
  sidecar_log="$REPRO_ROOT/sidecar.log"
  start_fixture
  start_sidecar "$sidecar_log" 0

  printf 'ARM=1-unread-message-head\n'

  printf 'stage-head\n' > "$REPRO_PHASE_FILE"
  head_file="$("$REPRO_ST2" message send "$REPRO_SESSION" --root "$REPRO_ROOT/bus" --host repro \
    --as repro.sender --subject "$REPRO_HEAD_NONCE" <<< 'head payload')"
  wait_for_count 'op=send phase=stage-head kind=head' 1 20000 'head transports'
  if [[ "$(log_count_both 'op=send' 'kind=head')" != 1 ]]; then
    printf 'FAIL: expected exactly one head transport\n' >&2; return 1
  fi
  # A bracketed paste with no Return: the head is owned, not delivered.
  if [[ "$(log_count 'op=send phase=stage-head kind=head has_return=yes')" != 0 ]]; then
    printf 'FAIL: the head transport carried a Return, so it was not merely staged\n' >&2; return 1
  fi
  printf 'ARM1_HEAD_TRANSPORTS=1\n'
  printf 'ARM1_HEAD_TRANSPORT_CARRIED_RETURN=no\n'

  printf 'unread\n' > "$REPRO_PHASE_FILE"
  "$REPRO_ST2" message send "$REPRO_SESSION" --root "$REPRO_ROOT/bus" --host repro \
    --as repro.sender --subject "$REPRO_LATER_NONCE" <<< 'later payload' >/dev/null
  sleep 33  # two delivery-retry cycles at DELIVERY_RETRY_BACKOFF = 15s, plus slack
  peeks="$(assert_healthy "$sidecar_log" unread)"
  if [[ "$(log_count 'op=send phase=unread kind=later')" != 0 ]]; then
    printf 'FAIL: the later message was transported behind the unread staged head\n' >&2; return 1
  fi
  if [[ "$(log_count_both 'op=send' 'kind=head')" != 1 ]]; then
    printf 'FAIL: the head was re-pasted\n' >&2; return 1
  fi
  printf 'ARM1_BASELINE_COMPOSER_OBSERVATIONS=%s\n' "$peeks"
  printf 'ARM1_BASELINE_LATER_TRANSPORTS=0\n'
  printf 'ARM1_BASELINE_HEAD_REPASTES=0\n'
  printf 'ARM1_BASELINE_RESULT=RED\n'

  printf 'archived\n' > "$REPRO_PHASE_FILE"
  "$REPRO_ST2" message archive "$REPRO_SESSION" "$head_file" \
    --root "$REPRO_ROOT/bus" --host repro >/dev/null
  wait_for_count 'op=send phase=archived kind=later' 1 30000 'arm 1 control transports'
  if [[ "$(log_count 'op=send phase=archived kind=later')" != 1 ]]; then
    printf 'FAIL: expected exactly one control transport\n' >&2; return 1
  fi
  if [[ "$(log_count_both 'op=send' 'kind=head')" != 1 ]]; then
    printf 'FAIL: the head was re-pasted after release\n' >&2; return 1
  fi
  printf 'ARM1_CONTROL_ARCHIVED_LATER_TRANSPORTS=1\n'
  printf 'ARM1_CONTROL_ARCHIVED_RESULT=GREEN_RELEASES\n'
}

# ---------------------------------------------------------------------------
# ARM 2 — an `Adopted` head. Archiving cannot reach it.
# ---------------------------------------------------------------------------
arm_adopted() {
  local sidecar_log head_file peeks

  setup_run
  sidecar_log="$REPRO_ROOT/sidecar.log"

  # The message exists before the sidecar, and its exact notice is already on screen — which is what
  # a sidecar restart sees when the previous generation left a payload in the composer.
  head_file="$("$REPRO_ST2" message send "$REPRO_SESSION" --root "$REPRO_ROOT/bus" --host repro \
    --as repro.sender --subject "$REPRO_HEAD_NONCE" <<< 'head payload')"
  REPRO_FIXTURE_NOTICE="$(notice_text_for "$head_file" "$REPRO_HEAD_NONCE" repro.sender)"
  # Blocked so that `adopt_staged` matches `ExactBlocked` without `retry_staged` submitting it.
  REPRO_FIXTURE_BLOCKED='yes'
  export REPRO_FIXTURE_NOTICE REPRO_FIXTURE_BLOCKED
  start_fixture
  start_sidecar "$sidecar_log" 1

  printf 'ARM=2-adopted-head\n'

  # Strip the payload and let the pane go idle: the composer is now positively empty and parseable.
  printf 'adopted\n' > "$REPRO_PHASE_FILE"
  kill -USR1 "$(<"$REPRO_FIXTURE_PID")"
  PTY_ROOT="$REPRO_PTY_ROOT" "$REPRO_REAL_PTY" peek \
    --wait 'FIXTURE_STATE=STRIPPED' -t 10 --plain "$REPRO_SESSION" >/dev/null
  "$REPRO_ST2" message send "$REPRO_SESSION" --root "$REPRO_ROOT/bus" --host repro \
    --as repro.sender --subject "$REPRO_LATER_NONCE" <<< 'later payload' >/dev/null
  sleep 33
  peeks="$(assert_healthy "$sidecar_log" adopted)"

  # SETUP CHECK, before anything downstream is interpreted. If adoption did not happen the head
  # would be the Recovery notice, which is not staged, and against a positively empty idle composer
  # it WOULD be pasted. A recovery transport here means the setup never took — that is
  # INCONCLUSIVE, not a refutation of the claim.
  if [[ "$(log_count_both 'op=send' 'kind=recovery')" != 0 ]]; then
    printf 'SETUP DID NOT TAKE: a recovery notice was transported, so no adopted head was ever\n' >&2
    printf '  created. This run says nothing about whether an adopted head can be released.\n' >&2
    return 1
  fi
  if [[ "$(log_count 'op=send phase=adopted kind=later')" != 0 ]]; then
    printf 'FAIL: the later message was transported behind the adopted head\n' >&2; return 1
  fi
  printf 'ARM2_BASELINE_COMPOSER_OBSERVATIONS=%s\n' "$peeks"
  printf 'ARM2_BASELINE_RECOVERY_TRANSPORTS=0\n'
  printf 'ARM2_BASELINE_LATER_TRANSPORTS=0\n'
  printf 'ARM2_BASELINE_RESULT=RED\n'

  # The same control that released arm 1. It must not release this one.
  printf 'archived\n' > "$REPRO_PHASE_FILE"
  "$REPRO_ST2" message archive "$REPRO_SESSION" "$head_file" \
    --root "$REPRO_ROOT/bus" --host repro >/dev/null
  sleep 33
  peeks="$(assert_healthy "$sidecar_log" archived)"
  if [[ "$(log_count 'op=send phase=archived kind=later')" != 0 ]]; then
    printf 'REFUTED: archiving released the adopted head. The claim does not hold.\n' >&2
    return 1
  fi
  if [[ "$(log_count_both 'op=send' 'kind=recovery')" != 0 ]]; then
    printf 'REFUTED: a recovery notice was transported after archiving, so the queue advanced.\n' >&2
    return 1
  fi
  printf 'ARM2_CONTROL_ARCHIVED_COMPOSER_OBSERVATIONS=%s\n' "$peeks"
  printf 'ARM2_CONTROL_ARCHIVED_LATER_TRANSPORTS=0\n'
  printf 'ARM2_CONTROL_ARCHIVED_SIDECAR_ALIVE=yes\n'
  printf 'ARM2_CONTROL_ARCHIVED_TARGET_ALIVE=yes\n'
  printf 'ARM2_CONTROL_ARCHIVED_RESULT=RED_STILL_SEALED\n'

  # POSITIVE SETUP CONTROL, and the one that makes the two zeros above readable. Drop the head the
  # only way that works — restart the sidecar — against the SAME pane, the SAME screen and the SAME
  # still-undelivered message. If the queue now advances, then the screen was always paste-accepting
  # and the ownership was the whole obstacle. If it does not, this run proves nothing and says so.
  printf 'restarted\n' > "$REPRO_PHASE_FILE"
  kill "$REPRO_SIDECAR_PID" >/dev/null 2>&1 || true
  wait "$REPRO_SIDECAR_PID" >/dev/null 2>&1 || true
  start_sidecar "$REPRO_ROOT/sidecar-restarted.log" 1
  if ! wait_for_count 'op=send phase=restarted' 1 30000 'post-restart transports'; then
    printf 'SETUP DID NOT TAKE: a fresh sidecar could not transport into this pane either, so the\n' >&2
    printf '  zeros above are a property of the fixture, not of the adopted head.\n' >&2
    return 1
  fi
  printf 'ARM2_POSITIVE_CONTROL_RESTARTED_TRANSPORTS=%s\n' "$(log_count 'op=send phase=restarted')"
  printf 'ARM2_POSITIVE_CONTROL_RESULT=GREEN_PANE_ACCEPTS_PASTE\n'
}

run_arm() {
  local st2_version
  st2_version="$("$REPRO_ST2" --version)"
  case "$st2_version" in
    *"+$REPRO_ST2_SHORT_REV"*) ;;
    *) printf 'FAIL: realized st2 is not the pinned revision: %s\n' "$st2_version" >&2; return 1 ;;
  esac
  printf 'ST2_VERSION=%s\n' "$st2_version"
  case "$1" in
    message) arm_message ;;
    adopted) arm_adopted ;;
    *) printf 'unknown arm: %s\n' "$1" >&2; return 1 ;;
  esac
}

repro_main() {
  local self
  self="$(readlink -f "$0")"
  printf 'ST2_PIN=%s\n' "$REPRO_ST2_REV"
  printf 'PTY_PIN=%s\n' "$REPRO_PTY_REV"
  "$self" --arm message
  "$self" --arm adopted
  printf 'RUN_RESULT=REPRODUCED\n'
}

case "${1:-}" in
  --fixture) shift; fixture_main "$@" ;;
  --arm) shift; run_arm "$@" ;;
  *)
    if [[ "$(basename "$0")" == 'pty' ]]; then shim_main "$@"; else repro_main; fi
    ;;
esac
