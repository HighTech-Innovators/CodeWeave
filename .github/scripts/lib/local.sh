# shellcheck shell=bash
# Helpers for the local Phases 3–8 (run by run-local.sh). Sourced after
# common.sh by phase-3.sh … phase-8.sh. Bash 3.2 compatible.
#
# run-local.sh exports:
#   CW_RUN_DIR   the target's run folder (~/codeweave-runs/<name>)
#   CW_MEASURE   trusted data outside the workspace (<run>/measure.noindex):
#                state.env, manifests/, artefacts/, bench/, blocks/, cycles/
#   CW_PY        the tools venv's python (scipy, numpy, pillow)
# The workspace (current directory) holds src/, base/ (Phase 5+), integration-test/.

CW_TOOLS="$(cd "$CW_LIB_DIR/../tools" && pwd)"
CW_PROFILE_DIR="$(cd "$CW_LIB_DIR/../.." && pwd)/profile"
CW_PY="${CW_PY:-python3}"
HARNESS="integration-test"
# The contract files frozen at Checkpoint 1 (see docs/harness-contract.md).
# lib/ holds the scripts' own helpers (parsers, data writers): they decide what a launch
# reports, so they are frozen with the scripts.
HARNESS_FILES="build.sh test.sh run.sh bench.sh quiet.sh scope-map.tsv bench base-patches lib"

if [ -z "${CW_MEASURE:-}" ]; then
  echo "ERROR: Phases 3–8 run locally only — use run-local.sh" >&2
  exit 2
fi
mkdir -p "$CW_MEASURE"
STATE="$CW_MEASURE/state.env"
touch "$STATE"

# Contract scripts read these. APP_WINDOW is the window size for targets measured in a
# window; GAME_WINDOW is its older name, still set (and still read) for existing harnesses.
export CW_SRC="$PWD/src" CW_BASE="$PWD/base" CW_MEASURE CW_PY
APP_WINDOW="${APP_WINDOW:-${GAME_WINDOW:-}}"
export APP_WINDOW GAME_WINDOW="$APP_WINDOW"

# Rendered-output check (VISUAL_CHECK=on|off; the rendering profile turns it on): compare
# B's screenshots with A's per view; a change beyond the A-vs-A spread caps KEEP at INVESTIGATE.
VISUAL_CHECK="${VISUAL_CHECK:-off}"
case "$VISUAL_CHECK" in
  on|off) ;;
  *) echo "ERROR: VISUAL_CHECK must be on or off (got '$VISUAL_CHECK')" >&2; exit 2 ;;
esac
visual_check_on() { [ "$VISUAL_CHECK" = on ]; }

# Measurement paths this project's optimizations may be judged on (MEASURE_PATHS, words from
# game-frame and core-bench; default both). A project that counts only in-game measurements sets
# MEASURE_PATHS=game-frame: Phase 6 then skips the benchmark A/A blocks, Phase 7 plans none.
MEASURE_PATHS="${MEASURE_PATHS:-game-frame core-bench}"
for _p in $MEASURE_PATHS; do
  case "$_p" in
    game-frame|core-bench) ;;
    *) echo "ERROR: MEASURE_PATHS takes game-frame and/or core-bench (got '$MEASURE_PATHS')" >&2; exit 2 ;;
  esac
done
unset _p
uses_path() { case " $MEASURE_PATHS " in *" $1 "*) return 0 ;; *) return 1 ;; esac; }

# How much Phase 7 spends on each optimization (docs/local-runs.md, "Faster cycles"). The defaults
# keep the full protocol; a profile or target.env trades some of it for time.
#   GATES_BEFORE_MEASURE  all: every gate before measuring | quick: only GATES_QUICK before, the full
#                         gates after measuring, and only for a KEEP or INVESTIGATE
#   GATES_QUICK           gates run before measuring in quick mode (core, scope:<s>, selftest:<s>; empty = build only)
#   GATES_PARALLEL        on: self-test gates (they play the built artefact) run beside the unit-test gates
#   MEASURE_SCREEN        on: a screening block on the optimization's own view first (run.sh gets CW_VIEWS);
#                         a change that moves it less than MEASURE_SCREEN_MIN_GAIN % is not measured in full
#   MEASURE_NOISE         strict: a launch the harness calls not quiet is discarded, an unfit Mac stops the run |
#                         tolerant: such launches count (A and B alternate, so slow background load cancels out),
#                         a display change is only a warning, and an unfit Mac is waited for, then measured anyway
GATES_BEFORE_MEASURE="${GATES_BEFORE_MEASURE:-all}"
GATES_QUICK="${GATES_QUICK:-}"
GATES_PARALLEL="${GATES_PARALLEL:-off}"
MEASURE_SCREEN="${MEASURE_SCREEN:-off}"
MEASURE_SCREEN_MIN_GAIN="${MEASURE_SCREEN_MIN_GAIN:-1}"
MEASURE_SCREEN_PAIRS="${MEASURE_SCREEN_PAIRS:-${MEASURE_PAIRS:-6}}"
MEASURE_SCREEN_VIEWS="${MEASURE_SCREEN_VIEWS:-}"
MEASURE_NOISE="${MEASURE_NOISE:-strict}"
# The harness may read MEASURE_NOISE too (e.g. a quiet.sh that relaxes its own load limit).
export MEASURE_NOISE
_bad_setting() { echo "ERROR: $1 must be $2 (got '$3')" >&2; exit 2; }
case "$GATES_BEFORE_MEASURE" in all|quick) ;; *) _bad_setting GATES_BEFORE_MEASURE "all or quick" "$GATES_BEFORE_MEASURE" ;; esac
case "$GATES_PARALLEL" in on|off) ;; *) _bad_setting GATES_PARALLEL "on or off" "$GATES_PARALLEL" ;; esac
case "$MEASURE_SCREEN" in on|off) ;; *) _bad_setting MEASURE_SCREEN "on or off" "$MEASURE_SCREEN" ;; esac
case "$MEASURE_NOISE" in strict|tolerant) ;; *) _bad_setting MEASURE_NOISE "strict or tolerant" "$MEASURE_NOISE" ;; esac
case "$MEASURE_SCREEN_MIN_GAIN" in ''|*[!0-9.]*|*.*.*) _bad_setting MEASURE_SCREEN_MIN_GAIN "a percentage such as 1 or 2.5" "$MEASURE_SCREEN_MIN_GAIN" ;; esac
case "$MEASURE_SCREEN_PAIRS" in ''|*[!0-9]*) _bad_setting MEASURE_SCREEN_PAIRS "a whole number" "$MEASURE_SCREEN_PAIRS" ;; esac
for _g in $GATES_QUICK; do
  case "$_g" in core|scope:?*|selftest:?*) ;; *) _bad_setting GATES_QUICK "words like core, scope:<s>, selftest:<s>" "$GATES_QUICK" ;; esac
done
unset _g
# Per-block overrides a caller sets around one measure_block call (empty = the settings above).
BLOCK_VIEWS=""; BLOCK_PAIRS=""; BLOCK_HEAT_SOAK=""; BLOCK_WARMUPS=""
# visual_note — one sentence for agent instructions: is the rendered-output check on?
visual_note() {
  if visual_check_on; then
    echo "The rendered-output check is on (VISUAL_CHECK=on): run.sh saves one screenshot per view, and a change to the picture beyond the A-vs-A noise caps a KEEP at INVESTIGATE."
  else
    echo "The rendered-output check is off (VISUAL_CHECK=off): no screenshots are needed or compared."
  fi
}

# Exit codes the runner understands.
EXIT_RESUMABLE=75     # stopped on purpose (agent failure, machine not fit): resume later
EXIT_INTEGRITY=70     # a frozen file changed

timebox() { "$CW_PY" "$CW_TOOLS/timebox.py" "$@"; }

state_get() { grep "^$1=" "$STATE" 2>/dev/null | tail -1 | cut -d= -f2-; }
state_set() { echo "$1=$2" >> "$STATE"; }

# Profile hooks (profiles/<p>/hooks/NAME.sh) with generic fallbacks.
has_hook() { [ -f "$CW_PROFILE_DIR/hooks/$1.sh" ]; }
run_hook() { local name="$1"; shift; bash "$CW_PROFILE_DIR/hooks/$name.sh" "$@"; }

artefact_copy() {   # SRC DEST
  if has_hook artefact-copy; then run_hook artefact-copy "$1" "$2"; return; fi
  rm -rf "$2"; mkdir -p "$(dirname "$2")"
  cp -cR "$1" "$2" 2> /dev/null || cp -R "$1" "$2"
}

artefact_fingerprint() {   # APP → "code=<hash> data=<hash>"
  if has_hook fingerprint; then run_hook fingerprint "$1"; return; fi
  local h
  h=$(cd "$1" && find . -type f | LC_ALL=C sort | xargs shasum -a 256 | shasum -a 256 | cut -c1-16)
  echo "code=$h data=$h"
}

teardown() {
  if has_hook teardown; then run_hook teardown "$CW_RUN_DIR" "$PWD/src" || true; fi
}

# restore_framework — undo agent edits to the pipeline and to frozen files,
# then verify every manifest. Run after each agent pass.
restore_framework() {
  # run-local.sh commits the refreshed framework at the start of every run, so
  # HEAD always holds the current prompts, scripts and constraints.
  git checkout -q HEAD -- .github work constraints 2> /dev/null || true
  local f
  if [ -f "$CW_MEASURE/manifests/harness.json" ]; then
    for f in $HARNESS_FILES; do
      if git ls-files --error-unmatch "$HARNESS/$f" > /dev/null 2>&1; then
        git checkout -q HEAD -- "$HARNESS/$f" 2> /dev/null || true
        # files the agent added under a frozen directory
        if [ -d "$HARNESS/$f" ]; then git clean -fdq -- "$HARNESS/$f"; fi
      fi
    done
  fi
  if [ -f "$CW_MEASURE/manifests/plan.json" ]; then
    git checkout -q HEAD -- "$HARNESS/optimization-plan.md" 2> /dev/null || true
  fi
  verify_manifests
}

verify_manifests() {
  local m
  for m in "$CW_MEASURE"/manifests/*.json; do
    [ -f "$m" ] || continue
    if ! "$CW_PY" "$CW_TOOLS/integrity.py" verify --root . --manifest "$m" > /dev/null; then
      "$CW_PY" "$CW_TOOLS/integrity.py" verify --root . --manifest "$m" || true
      echo "ERROR: frozen files changed ($(basename "$m")) — the results would not be trustworthy." >&2
      exit $EXIT_INTEGRITY
    fi
  done
}

freeze() {   # NAME PATH... (relative to the workspace; missing paths are skipped)
  local name="$1" p paths=""
  shift
  for p in "$@"; do [ -e "$p" ] && paths="$paths $p"; done
  # shellcheck disable=SC2086
  "$CW_PY" "$CW_TOOLS/integrity.py" freeze --root . --out "$CW_MEASURE/manifests/$name.json" $paths
}

harness_frozen_paths() {
  local f out=""
  for f in $HARNESS_FILES; do out="$out $HARNESS/$f"; done
  echo "$out"
}

# guard_target_unchanged LOG — Phases 3, 4, 6, 8 and select may not change src/.
guard_target_unchanged() {
  keep_target_changes_in_results "$1"
}

agent_stop() {   # an agent pass failed (usage limit, network): resumable, not a repair iteration
  echo "Agent pass failed (see the log above; often a usage limit). Stopping — rerun the same phase to resume." >&2
  exit $EXIT_RESUMABLE
}

machine_ready() {   # [--record-display]
  if [ "${DRY_RUN:-false}" = "true" ]; then echo "DRY RUN: machine readiness not checked"; return 0; fi
  # A Mac that is warm or busy right after a build usually settles by itself: wait
  # (MEASURE_READY_WAIT seconds, default 20 min) before stopping the run.
  local out rc waited=0 wait_max="${MEASURE_READY_WAIT:-1200}" poll=60 tolerant=""
  [ "$MEASURE_NOISE" = tolerant ] && tolerant=--tolerant
  while :; do
    rc=0
    out=$("$CW_PY" "$CW_TOOLS/machine.py" check --state "$STATE" --path "$CW_MEASURE" \
          --min-free-gb "${MEASURE_MIN_FREE_GB:-15}" $tolerant \
          --quiet-check "bash $HARNESS/quiet.sh --check" "$@") || rc=$?
    [ $rc -eq 0 ] && break
    if [ $waited -ge "$wait_max" ]; then
      echo "$out" | grep -v '^{' || true
      # Tolerant: only passing reasons are left (heat, load, a backup): measure through them.
      if [ -n "$tolerant" ] && [ $rc -eq 4 ]; then
        echo "WARNING: the Mac is still not quiet after ${waited} s; measuring anyway (MEASURE_NOISE=tolerant: A and B alternate, so steady load hits both)"
        return 0
      fi
      echo "The Mac is still not fit to measure after ${waited} s (see above). Fix it and rerun the same phase to resume." >&2
      exit $EXIT_RESUMABLE
    fi
    [ $waited -eq 0 ] && { echo "$out" | grep -v '^{' || true; echo "Not fit to measure yet — waiting up to ${wait_max} s for the Mac to settle…"; }
    sleep $poll
    waited=$((waited + poll))
  done
  echo "$out" | grep -v '^{' || true
  [ $waited -eq 0 ] || echo "(the Mac settled after ${waited} s)"
}

# measure_block KIND NAME A B ORDER [ENTRY] — one A/B block inside the
# target's machine reservation. Returns measure.py's status (0 complete, 1 incomplete,
# 2 aborted: the base build's launches keep failing).
measure_block() {
  local kind="$1" name="$2" a="$3" b="$4" order="$5" entry="${6:-}" soak gap
  verify_manifests
  if [ "$kind" = "game" ]; then soak="${MEASURE_HEAT_SOAK:-180}"; else soak="${MEASURE_BENCH_HEAT_SOAK:-30}"; fi
  [ -n "$BLOCK_HEAT_SOAK" ] && soak="$BLOCK_HEAT_SOAK"
  gap="${MEASURE_GAP_SECONDS:-10}"
  if [ "${DRY_RUN:-false}" = "true" ]; then soak=0; gap=0; fi
  rm -rf "$CW_MEASURE/blocks/$name"
  # Capture the status with `|| rc=$?`: toggling `set -e` inside a function would
  # also undo a caller's `set +e`.
  local rc=0 dry_flags=""
  [ "${DRY_RUN:-false}" = "true" ] && dry_flags="--ignore-thermal"
  bash "$HARNESS/quiet.sh" "$CW_PY" "$CW_TOOLS/measure.py" "$kind" --name "$name" \
    --out "$CW_MEASURE/blocks/$name" --harness "$PWD/$HARNESS" --a "$a" --b "$b" \
    --pairs "${BLOCK_PAIRS:-${MEASURE_PAIRS:-6}}" --order "$order" --heat-soak "$soak" --gap "$gap" \
    --warmups "${BLOCK_WARMUPS:-${MEASURE_WARMUPS:-1}}" --retries "${MEASURE_RETRIES:-2}" \
    --noise "$MEASURE_NOISE" ${BLOCK_VIEWS:+--views "$BLOCK_VIEWS"} \
    --launch-timeout "${MEASURE_LAUNCH_TIMEOUT:-900}" ${entry:+--entry "$entry"} \
    ${APP_WINDOW:+--window "$APP_WINDOW"} $dry_flags || rc=$?
  if [ $rc -eq 3 ]; then
    echo "The target reports the Mac is not fit to measure. Rerun the same phase to resume." >&2
    exit $EXIT_RESUMABLE
  fi
  return $rc
}

# harness_build TREE LOG — build with the contract's build.sh; prints the artefact path.
harness_build() {
  local tree="$1" log="$2" path rc=0
  timebox "${BUILD_TIMEOUT:-3600}" bash "$HARNESS/build.sh" --src "$tree" > "$log" 2>&1 || rc=$?
  tail -5 "$log"
  [ $rc -eq 0 ] || return $rc
  path=$(grep -v '^[[:space:]]*$' "$log" | tail -1)
  [ -e "$path" ] || { echo "ERROR: build.sh did not print an existing artefact path (got: $path)" >&2; return 1; }
  # The build output, read by phase-5.sh and phase-7.sh.
  # shellcheck disable=SC2034
  BUILT_ARTEFACT="$path"
}

# gen_validate_loop — the generate → validate pattern of Phases 1–4.
# Uses: LOOP_PHASE LOOP_MAX LOOP_SCHEDULE LOOP_MARKER LOOP_REPORT LOOP_LOG
#       LOOP_GEN_PROMPT LOOP_VAL_PROMPT, optional LOOP_HOOK (function: 0 = pass,
#       non-zero = skip the validator; it writes its own report).
gen_validate_loop() {
  mkdir -p proof
  local i=0 model gen val complete=0
  for i in $(seq 1 "$LOOP_MAX"); do
    model=$(agent_model "$(resolve_model "$LOOP_SCHEDULE" "$i")")
    gen="proof/${LOOP_LOG}-generation-$i.md"
    val="proof/${LOOP_LOG}-validation-$i.md"
    rm -f "$LOOP_MARKER"

    group "Phase $LOOP_PHASE iteration $i / $LOOP_MAX — generate"
    echo "## Run $i [generate]" | tee "$gen"
    echo "Agent: $AGENT_CLI · Model: $model" | tee -a "$gen"
    if [ "${DRY_RUN:-false}" = "true" ]; then
      echo "DRY RUN: skipping $AGENT_CLI generate" | tee -a "$gen"
    else
      agent_pass "$LOOP_GEN_PROMPT" "$model" "$gen" "proof/${LOOP_LOG}-generation-session-$i.md" || agent_stop
    fi
    guard_target_unchanged "$gen"
    restore_framework
    rm -f "$LOOP_MARKER"
    git add -A && git commit -q -m "Phase $LOOP_PHASE: generation run $i" || true
    endgroup

    if [ -n "${LOOP_HOOK:-}" ] && [ "${DRY_RUN:-false}" != "true" ]; then
      if ! "$LOOP_HOOK" "$i"; then
        git add -A && git commit -q -m "Phase $LOOP_PHASE: checks failed in run $i" || true
        [ "$i" -lt "$LOOP_MAX" ] && continue
      fi
    fi

    group "Phase $LOOP_PHASE iteration $i / $LOOP_MAX — validate"
    echo "## Run $i [validate]" | tee "$val"
    echo "Agent: $AGENT_CLI · Model: $model" | tee -a "$val"
    if [ "${DRY_RUN:-false}" = "true" ]; then
      echo "DRY RUN: skipping $AGENT_CLI validate" | tee -a "$val"
      [ "$i" -eq 1 ] && { mkdir -p "$(dirname "$LOOP_MARKER")"; touch "$LOOP_MARKER"; }
    else
      agent_pass "$LOOP_VAL_PROMPT" "$model" "$val" "proof/${LOOP_LOG}-validation-session-$i.md" || agent_stop
    fi
    guard_target_unchanged "$val"
    restore_framework
    if [ -f "$LOOP_REPORT" ]; then cp "$LOOP_REPORT" "proof/${LOOP_LOG}-validation-report-$i.md"; fi
    git add -A && git commit -q -m "Phase $LOOP_PHASE: validation run $i" || true
    endgroup

    if [ -f "$LOOP_MARKER" ]; then
      echo "Phase $LOOP_PHASE complete after run $i" | tee -a "$val"
      complete=1
      break
    fi
  done
  set_output complete "$complete"
  set_output iterations_run "$i"
  [ $complete -eq 1 ] || { echo "Phase $LOOP_PHASE: not complete after $LOOP_MAX runs"; return 1; }
}
