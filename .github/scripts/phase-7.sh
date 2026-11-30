#!/usr/bin/env bash
# Phase 7 — Optimization cycles (local runs; run by run-local.sh).
#
#   select     agent picks PHASE7_MAX_OPTIMIZATIONS entries → optimization-plan.md;
#              new benchmarks are written, checked on A and frozen first; the plan is frozen
#   cycle N    branch opt/N-<name> from BASE_SHA → agent change (repair loop) →
#              build B → correctness gates → A/B block(s) → statistics, visual and
#              change checks → verdict → commit + push the branch to the copy
#
# Every step leaves a marker in $CW_MEASURE/cycles/optN/, so an interrupted
# cycle resumes where it stopped (an interrupted measurement block restarts).
set -e
# shellcheck source=lib/common.sh
source "$(dirname "$0")/lib/common.sh"
# shellcheck source=lib/local.sh
source "$(dirname "$0")/lib/local.sh"

PLAN="$HARNESS/optimization-plan.md"
VAL="$HARNESS/OPTIMIZATION-VALIDATION.md"
REPORTS="$HARNESS/reports"
PATTERNS="$CW_PROFILE_DIR/integrity-patterns.tsv"
MAX_OPT="${PHASE7_MAX_OPTIMIZATIONS:-3}"
# Optimizations are numbered across rounds (run-local.sh new-round): this round's are FIRST..LAST.
FIRST="$(state_get PHASE7_FIRST)"; FIRST="${FIRST:-1}"
LAST=$((FIRST + MAX_OPT - 1))

# entry_field N FIELD — "- **FIELD**: value" inside "## Optimization N:".
entry_block() { awk -v n="$1" '/^## Optimization [0-9]+:/{on=($3==n":")} on' "$PLAN"; }
entry_field() { entry_block "$1" | grep -m1 "^- \*\*$2\*\*:" | sed 's/^[^:]*: *//; s/[[:space:]]*$//; s/`//g'; }
entry_name()  { grep -m1 "^## Optimization $1:" "$PLAN" | sed 's/^## Optimization [0-9]*: *//' | tr -cd 'A-Za-z0-9_-' | cut -c1-40; }
# entry_bench N — the benchmark name only ("name" or "new:name"); words after it are description.
entry_bench() { entry_field "$1" Bench | awk '{print $1}'; }
val_field()   { grep -m1 "^- \*\*$1\*\*:" "$VAL" 2> /dev/null | sed 's/^[^:]*: *//; s/[[:space:]]*$//; s/`//g'; }

# judged_metric VIEW METRIC — can METRIC of VIEW decide a verdict? Any metric the baseline
# judged for that view (frame_ms, cpu_ms and the harness's own measures, e.g. a loading
# view's ready_ms; never gpu_ms). Prints why not on stdout and returns 1.
judged_metric() {
  local base="$REPORTS/baseline.json"
  if [ -f "$base" ]; then
    local out
    out=$("$CW_PY" "$CW_TOOLS/ab_frames.py" metrics --baseline "$base" --view "$1" --metric "$2" 2>&1) && return 0
    echo "$out" | tail -1
    return 1
  fi
  case "$2" in
    gpu_ms|pending) echo "Metric $2 is never judged"; return 1 ;;
    [a-z]*) case "$2" in *[!a-z0-9_]*) echo "Metric '$2' is not a metric name"; return 1 ;; esac ;;
    *) echo "Metric '$2' is not a metric name"; return 1 ;;
  esac
}

# path_note — a sentence for the selection pass when the project allows only some measurement paths.
path_note() {
  [ "$MEASURE_PATHS" = "game-frame core-bench" ] && return 0
  echo "Use only these measurement paths: $MEASURE_PATHS (MEASURE_PATHS). "
}

validate_plan() {
  local n path view metric bench why problems=""
  for n in $(seq "$FIRST" "$LAST"); do
    grep -q "^## Optimization $n:" "$PLAN" || { problems="$problems; entry $n missing"; continue; }
    path=$(entry_field "$n" "Measurement path")
    view=$(entry_field "$n" "View"); metric=$(entry_field "$n" "Metric"); bench=$(entry_bench "$n")
    case "$path" in
      game-frame) if [ -z "$view" ] || [ -z "$metric" ]; then
                    problems="$problems; entry $n: game-frame needs View and Metric"
                  elif ! why=$(judged_metric "$view" "$metric"); then
                    problems="$problems; entry $n: $why"
                  fi ;;
      core-bench) case "${bench#new:}" in
                    ''|*[!A-Za-z0-9_-]*) problems="$problems; entry $n: core-bench needs Bench: a benchmark name or new:name (got '$bench')" ;;
                  esac ;;
      *) problems="$problems; entry $n: Measurement path must be game-frame or core-bench (got '$path')" ;;
    esac
    case "$path" in
      game-frame|core-bench) uses_path "$path" \
        || problems="$problems; entry $n: Measurement path $path is not used by this project (MEASURE_PATHS=$MEASURE_PATHS)" ;;
    esac
  done
  [ -z "$problems" ] || { echo "ERROR: optimization-plan.md is not usable:${problems#;}" >&2; return 1; }
}

step_select() {
  mkdir -p proof "$REPORTS"
  if [ -f "$CW_MEASURE/manifests/plan.json" ]; then verify_manifests; echo "plan already selected and frozen"; return; fi
  [ -f "$REPORTS/baseline-complete.md" ] || [ "${DRY_RUN:-false}" = "true" ] \
    || { echo "ERROR: no complete baseline ($REPORTS/baseline-complete.md) — run Phase 6 until it passes" >&2; exit 1; }
  local model n earlier=""
  model=$(agent_model "${PHASE7_SELECTION_MODEL:-claude-opus-4.6}")
  if [ "$FIRST" -gt 1 ]; then
    earlier=" This is a new round on the same base: optimizations 1–$((FIRST - 1)) were planned and measured in earlier rounds (their plans and reports in integration-test/rounds/, their verdicts in integration-test/reports/ab-comparison-optN.md). Do not repeat them; use what they found."
  fi
  if [ -f "$PLAN" ] && validate_plan 2> /dev/null; then
    # A rerun after a stop keeps the plan the selection pass already wrote (delete it for a new selection).
    echo "optimization plan already written (kept: $PLAN)"
  elif [ "${DRY_RUN:-false}" = "true" ]; then
    { echo "# Optimization plan (dry-run stub)"; echo
      for n in $(seq "$FIRST" "$LAST"); do
        if [ $((n % 2)) -eq 1 ]; then
          printf '## Optimization %s: dry-run-%s\n\n- **Measurement path**: game-frame\n- **View**: %s\n- **Metric**: %s\n\n' \
            "$n" "$n" "${DRY_RUN_VIEW:-landing}" "${DRY_RUN_METRIC:-frame_ms}"
        else
          printf '## Optimization %s: dry-run-%s\n\n- **Measurement path**: core-bench\n- **View**: %s\n- **Metric**: frame_ms\n- **Bench**: %s\n\n' \
            "$n" "$n" "${DRY_RUN_VIEW:-landing}" "$(head -1 "$CW_MEASURE/bench/A.list" 2> /dev/null || echo water)"
        fi
      done; } > "$PLAN"
  else
    agent_pass "Work on the task described in work/7-select-hotspots.md and constraints/project.md (this project's goals and rules are at its end, under This project). Plan exactly $MAX_OPT optimizations in integration-test/optimization-plan.md, numbered $FIRST to $LAST ('## Optimization $FIRST: …').$earlier Read integration-test/reports/baseline.md (noise and MDE per view and benchmark), integration-test/reports/profiler-summary.md, integration-test/SOURCE-UNDER-INVESTIGATION.md, book/_generated/performance-map.md and the ADRs. $(path_note)$(visual_note)" \
      "$model" proof/7-select.md proof/7-select-session.md || agent_stop
    guard_target_unchanged proof/7-select.md
    restore_framework
  fi
  validate_plan

  local new_benches=""
  for n in $(seq "$FIRST" "$LAST"); do
    case "$(entry_bench "$n")" in new:*) new_benches="$new_benches $n" ;; esac
  done
  if [ -n "$new_benches" ]; then author_benches $new_benches; fi

  git add -A "$HARNESS" proof && git commit -q -m "Phase 7: optimization plan" || true
  freeze plan "$PLAN"
  echo "plan frozen: $(grep -c '^## Optimization' "$PLAN") entries"
}

# author_benches N... — write new benchmarks before any optimization exists,
# check them on A, then refreeze the harness with them included.
author_benches() {
  local n names="" name out model missing=""
  for n in "$@"; do names="$names $(entry_bench "$n" | sed 's/^new://')"; done
  # A rerun after a stop keeps benchmarks an earlier pass already wrote (they are rebuilt and checked below).
  for name in $names; do grep -qxF "$name" "$CW_MEASURE/bench/A.list" 2> /dev/null || missing="$missing $name"; done
  if [ -z "$missing" ]; then
    echo "benchmarks$names already written (kept)"
  else
    model=$(agent_model "${PHASE7_SELECTION_MODEL:-claude-opus-4.6}")
    agent_pass "Work on the task described in work/7-author-bench.md and constraints/project.md. Add these benchmarks to integration-test/bench/:$missing (see their entries in integration-test/optimization-plan.md). Change nothing else." \
      "$model" proof/7-author-bench.md proof/7-author-bench-session.md || agent_stop
    guard_target_unchanged proof/7-author-bench.md
    git checkout -q HEAD -- .github work constraints 2> /dev/null || true
    local f
    for f in $HARNESS_FILES; do
      [ "$f" = bench ] && continue
      git ls-files --error-unmatch "$HARNESS/$f" > /dev/null 2>&1 && git checkout -q HEAD -- "$HARNESS/$f"
    done
  fi
  rm -rf "$CW_MEASURE/bench/A"
  timebox 900 bash "$HARNESS/bench.sh" --build --src "$PWD/base" --out "$CW_MEASURE/bench/A" \
    > proof/7-bench-A.log 2>&1 || { tail -30 proof/7-bench-A.log; echo "ERROR: new benchmarks do not build" >&2; exit 1; }
  bash "$HARNESS/bench.sh" --list --run "$CW_MEASURE/bench/A" > "$CW_MEASURE/bench/A.list"
  for name in $names; do
    grep -qxF "$name" "$CW_MEASURE/bench/A.list" || { echo "ERROR: benchmark $name was not added" >&2; exit 1; }
    out="$CW_MEASURE/bench/check-$name"; rm -rf "$out"
    timebox 600 bash "$HARNESS/bench.sh" --run "$CW_MEASURE/bench/A" --entry "$name" --out "$out" > /dev/null 2>&1 \
      && grep -q '"fingerprint"' "$out/metrics.json" \
      || { echo "ERROR: benchmark $name does not run on A or reports no fingerprint" >&2; exit 1; }
  done
  # shellcheck disable=SC2046
  freeze harness $(harness_frozen_paths)
  git add -A "$HARNESS" && git commit -q -m "Phase 7: new benchmarks (frozen before any change)" || true
}

append_val() {   # TITLE LOGFILE
  { echo; echo "## $1"; echo; echo '```'; tail -60 "$2" 2> /dev/null; echo '```'; } >> "$VAL"
}

scopes_for_changes() {   # → space-separated scopes from scope-map.tsv for the changed paths
  local changed="$1" glob scopes line out="" p
  while IFS= read -r line; do
    case "$line" in ''|'#'*) continue ;; esac
    glob=$(echo "$line" | cut -f1); scopes=$(echo "$line" | cut -f2)
    for p in $changed; do
      # shellcheck disable=SC2254
      case "$p" in $glob) out="$out $(echo "$scopes" | tr ',' ' ')"; break ;; esac
    done
  done < "$HARNESS/scope-map.tsv"
  echo "$out" | tr ' ' '\n' | grep -v '^$' | sort -u | tr '\n' ' '
}

# A gate that fails on the change is run once on the unchanged base and judged by gate_compare.py:
# tests the base already fails cannot be held against an optimization. The base runs in the same
# ./src (the change set aside, then put back) so the target's build state is reused; its result is
# cached for the whole run (same base commit and frozen harness).
set_aside_change() {   # → ./src at BASE_SHA with the change in a stash
  local before
  before=$(git -C src stash list | wc -l)
  git -C src stash push -q --include-untracked -m "codeweave: change set aside for a base gate" -- . ':(exclude)codeweave-results' \
    && [ "$(git -C src stash list | wc -l)" -gt "$before" ] \
    || { echo "ERROR: could not set the change in ./src aside to run a gate on the base" >&2; exit 1; }
  git -C src checkout -q --detach "$(state_get BASE_SHA)" \
    || { echo "ERROR: could not check out the base in ./src (the change is in 'git -C src stash list')" >&2; exit 1; }
}
put_back_change() {   # BRANCH
  git -C src reset -q --hard
  git -C src clean -fdq -e codeweave-results
  git -C src checkout -q "$1" && git -C src stash pop -q \
    || { echo "ERROR: could not put the change back in ./src (see 'git -C src stash list'); resolve it, then rerun" >&2; exit 1; }
}
gate_vs_base() {   # SCOPE CHANGE_LOG CHANGE_RC BRANCH [BASE_ARTIFACT] → 0 = accepted; one line why on stdout
  local scope="$1" d="$CW_MEASURE/gates-base" key with base_rc=0
  key=$(printf '%s' "$scope" | tr -c 'A-Za-z0-9_,.-' '_')
  with="$(state_get BASE_SHA) $(shasum -a 256 "$CW_MEASURE/manifests/harness.json" 2> /dev/null | cut -c1-16)"
  mkdir -p "$d"
  if [ ! -f "$d/$key.rc" ] || [ "$(cat "$d/$key.with" 2> /dev/null)" != "$with" ]; then
    echo "  $scope failed on the change; running it once on the unchanged base to compare" >&2
    teardown > /dev/null 2>&1 || true
    set_aside_change
    timebox "${TEST_TIMEOUT:-1800}" bash "$HARNESS/test.sh" "$scope" --src "$PWD/src" ${5:+--artifact "$5"} > "$d/$key.log" 2>&1 || base_rc=$?
    teardown > /dev/null 2>&1 || true
    put_back_change "$4"
    rm -f "$d/$key.rc"
    # A base run that timed out is not kept: a rerun with a longer TEST_TIMEOUT measures it again.
    [ "$base_rc" -eq 124 ] || { echo "$base_rc" > "$d/$key.rc"; echo "$with" > "$d/$key.with"; }
    grep -E "^total:" "$d/$key.log" | tail -1 | sed "s/^/  on the base: /" >&2 || true
  fi
  [ -f "$d/$key.rc" ] && base_rc=$(cat "$d/$key.rc")
  "$CW_PY" "$CW_TOOLS/gate_compare.py" --base "$d/$key.log" --base-rc "$base_rc" --change "$2" --change-rc "$3"
}
gate_test() {   # SCOPE LOG [ARTIFACT] — run one gate on the change; its exit code goes to LOG.rc
  local rc=0
  timebox "${TEST_TIMEOUT:-1800}" bash "$HARNESS/test.sh" "$1" --src "$PWD/src" ${3:+--artifact "$3"} > "$2" 2>&1 || rc=$?
  echo "$rc" > "$2.rc"
}
gate_judge() {   # SCOPE LOG NOTES BRANCH [BASE_ARTIFACT] → 0 = passed, or failed only as the base does
  local rc
  rc=$(cat "$2.rc" 2> /dev/null || echo 1)
  [ "$rc" -eq 0 ] && return 0
  [ "${DRY_RUN:-false}" = "true" ] && return 1
  [ "$rc" -eq 124 ] && { echo "$1: timed out after ${TEST_TIMEOUT:-1800} s (TEST_TIMEOUT)" | tee -a "$3"; return 1; }
  if gate_vs_base "$1" "$2" "$rc" "$4" "${5:-}" > "$2.vs-base"; then
    echo "$1: $(cat "$2.vs-base")" | tee -a "$3"; return 0
  fi
  echo "$1: $(cat "$2.vs-base")" | tee -a "$3"; return 1
}

# run_gates WHICH TAG — the correctness gates for the change in ./src (B built as $b_app; uses the
# cycle's $dir, $branch, $base_sha). WHICH is `all` (core, the scope map's and the agent's scopes and
# self-tests) or `quick` (only GATES_QUICK). Sets GATES_FAILED (empty = passed) and GATES_SCOPES /
# GATES_SELFTESTS; logs go to $dir/gate-{core,scopes,selftest}-TAG.log, base notes to
# $dir/gates-vs-base-TAG.txt. The gates run first, then each failure is judged against the base one
# at a time (a base run sets the change in ./src aside, so nothing may be running in it then).
run_gates() {
  local which="$1" tag="$2" words core="" scopes selftests sp="" notes="$dir/gates-vs-base-$2.txt"
  if [ "$which" = quick ]; then
    words="$GATES_QUICK"
  else
    local all_changed
    all_changed=$( { git -C src diff --name-only "$base_sha"; git -C src ls-files --others --exclude-standard; } | sort -u | tr '\n' ' ')
    words="core $(scopes_for_changes "$all_changed") $(val_field 'Test scopes' | tr ',' ' ')"
  fi
  echo "$words" | tr ' ' '\n' | grep -qx core && core=1
  selftests=$(echo "$words" | tr ' ' '\n' | grep '^selftest:' | sed 's/^selftest://' | sort -u | tr '\n' ',' | sed 's/,$//')
  # Scopes come as `test.sh list` prints them (scope:terrain) or bare (terrain); the gate adds the prefix once.
  scopes=$(echo "$words" | tr ' ' '\n' | grep -v '^selftest:' | sed 's/^scope://' | grep -v '^core$' | grep -v '^$' | sort -u | tr '\n' ',' | sed 's/,$//')
  GATES_FAILED=""; GATES_SCOPES="$scopes"; GATES_SELFTESTS="$selftests"
  : > "$notes"
  rm -f "$dir"/gate-*-"$tag".log*
  if [ -z "$core$scopes$selftests" ]; then
    echo "gates ($which): none (GATES_QUICK is empty) — the build is the only check before measuring"
    return 0
  fi
  # GATES_PARALLEL=on: self-tests play the built artefact, not the tree, so they can run beside the unit tests.
  if [ -n "$selftests" ] && [ "$GATES_PARALLEL" = on ]; then
    gate_test "selftest:$selftests" "$dir/gate-selftest-$tag.log" "$b_app" &
    sp=$!
  fi
  [ -n "$core" ] && gate_test core "$dir/gate-core-$tag.log"
  if [ -n "$scopes" ]; then
    # Contract: CW_GATES_DONE names the gates already run on this tree in this attempt, so a
    # harness whose scopes include those tests may skip them.
    if [ -n "$core" ]; then export CW_GATES_DONE=core; fi
    gate_test "scope:$scopes" "$dir/gate-scopes-$tag.log"
    unset CW_GATES_DONE
  fi
  if [ -n "$selftests" ]; then
    if [ -n "$sp" ]; then wait "$sp" || true
    else gate_test "selftest:$selftests" "$dir/gate-selftest-$tag.log" "$b_app"; fi
  fi
  if [ -n "$core" ]; then gate_judge core "$dir/gate-core-$tag.log" "$notes" "$branch" || GATES_FAILED="$GATES_FAILED core"; fi
  if [ -n "$scopes" ]; then
    gate_judge "scope:$scopes" "$dir/gate-scopes-$tag.log" "$notes" "$branch" || GATES_FAILED="$GATES_FAILED scope:$scopes"
  fi
  if [ -n "$selftests" ]; then
    gate_judge "selftest:$selftests" "$dir/gate-selftest-$tag.log" "$notes" "$branch" "$(state_get A_APP)" \
      || GATES_FAILED="$GATES_FAILED selftest:$selftests"
  fi
  teardown
  echo "gates ($which): $(echo "${core:+core} ${scopes:+scope:$scopes} ${selftests:+selftest:$selftests}" | xargs | sed 's/ /, /g') → ${GATES_FAILED:-all passed}"
}

gate_failures_to_val() {   # TAG LABEL — write run_gates' failures into the validation file for the next attempt
  case "$GATES_FAILED" in *" core"*) append_val "Gate failure: core tests ($2)" "$dir/gate-core-$1.log" ;; esac
  case "$GATES_FAILED" in *" scope:"*) append_val "Gate failure: $GATES_SCOPES ($2)" "$dir/gate-scopes-$1.log" ;; esac
  case "$GATES_FAILED" in *" selftest:"*) append_val "Gate failure: self-test $GATES_SELFTESTS ($2)" "$dir/gate-selftest-$1.log" ;; esac
  if [ -s "$dir/gates-vs-base-$1.txt" ]; then
    { echo; echo "Compared with the same gates on the unchanged base (failures the base shares are not yours):"; cat "$dir/gates-vs-base-$1.txt"; } >> "$VAL"
  fi
}

write_failed_verdict() {   # N REASON
  "$CW_PY" - "$REPORTS/ab-comparison-opt$1" "$1" "$2" "$3" <<'EOF'
import json, sys
prefix, opt, reason, path = sys.argv[1:5]
json.dump({"schema": "local-v1", "opt": opt, "decision": "FAILED", "decision_signal": reason,
           "measurement_path": "microbench" if path == "core-bench" else "end-to-end"},
          open(prefix + ".json", "w"), indent=2)
open(prefix + ".md", "w").write(f"# Verdict: optimization {opt}\n\n**FAILED** ({reason})\n")
EOF
}

write_screened_verdict() {   # N VIEW METRIC GAIN — MEASURE_SCREEN stopped the change after its screening block
  "$CW_PY" - "$REPORTS/ab-comparison-opt$1" "$1" "$2" "$3" "$4" "$MEASURE_SCREEN_MIN_GAIN" <<'EOF'
import json, sys
prefix, opt, view, metric, gain, need = sys.argv[1:7]
json.dump({"schema": "local-v1", "opt": opt, "decision": "REVERT", "decision_signal": "screened-out",
           "measurement_path": "end-to-end", "screen_view": view, "screen_metric": metric,
           "screen_delta_pct": float(gain), "screen_min_gain_pct": float(need)},
          open(prefix + ".json", "w"), indent=2)
open(prefix + ".md", "w").write(
    f"# Verdict: optimization {opt}\n\n**REVERT** (screened-out)\n\n"
    f"The screening block (MEASURE_SCREEN) moved {view} {metric} by {float(gain):+.2f}% (positive = faster), "
    f"below the {float(need):g}% a change needs to be measured in full (MEASURE_SCREEN_MIN_GAIN). "
    f"Details: integration-test/reports/ab-screen-opt{opt}.md\n")
EOF
}

fail_after_measuring() {   # N DECISION FAILED_GATES — a measured KEEP/INVESTIGATE that failed the full gates
  "$CW_PY" - "$REPORTS/ab-comparison-opt$1" "$2" "$3" <<'EOF'
import json, sys
prefix, measured, gates = sys.argv[1:4]
d = json.load(open(prefix + ".json"))
d.update(decision="FAILED", decision_signal=f"measured {measured}, then failed the full gates:{gates}",
         measured_decision=measured)
json.dump(d, open(prefix + ".json", "w"), indent=2)
with open(prefix + ".md", "a") as f:
    f.write(f"\n## FAILED after measuring\n\nThe change measured **{measured}**, but failed the full correctness gates "
            f"run after measuring (GATES_BEFORE_MEASURE=quick):{gates}. It is not mergeable as it is.\n")
EOF
  echo "Optimization $1: measured $2, then failed the full gates:$3"
}

step_cycle() {
  local n="$1" dir name mpath view metric bench branch base_sha model iter changed b_app b_code
  [ -n "$n" ] || { echo "usage: phase-7.sh cycle N" >&2; exit 2; }
  dir="$CW_MEASURE/cycles/opt$n"; mkdir -p "$dir" proof "$REPORTS"
  if [ -f "$dir/done" ]; then echo "optimization $n already done: $(cat "$dir/done")"; return; fi
  verify_manifests
  name=$(entry_name "$n"); mpath=$(entry_field "$n" "Measurement path")
  view=$(entry_field "$n" View); metric=$(entry_field "$n" Metric); bench=$(entry_bench "$n" | sed 's/^new://')
  [ -n "$metric" ] || metric=frame_ms
  if [ -z "$view" ]; then view=$("$CW_PY" -c 'import json,sys; v=json.load(open(sys.argv[1])).get("views",{}); print(sorted(v)[0] if v else "")' "$REPORTS/baseline.json" 2> /dev/null || true); fi
  branch="opt/$n-$name"; base_sha=$(state_get BASE_SHA)
  echo "Optimization $n: $name — $mpath${view:+, view $view $metric}${bench:+, bench $bench}"

  if [ ! -f "$dir/gated" ]; then
    git -C src checkout -q -f -B "$branch" "$base_sha"
    git -C src clean -fdq
    rm -f "$VAL"
    local passed=0
    for iter in $(seq 1 "${PHASE7_MAX_ITERATIONS:-3}"); do
      model=$(agent_model "$(resolve_model "${PHASE7_MODEL_SCHEDULE:-claude-opus-4.6:1,claude-sonnet-4.6}" "$iter")")
      group "Optimization $n, attempt $iter — change ($model)"
      local log="proof/7-opt-$n-generation-$iter.md"
      echo "## Optimization $n attempt $iter" > "$log"
      if [ "${DRY_RUN:-false}" = "true" ]; then
        echo "// dry run $n" >> "src/codeweave-dry-run-$n.txt"
        printf -- '- **Test scopes**: \n- **Summary**: dry run\n' > "$VAL"
      else
        agent_pass "Work on optimization $n as described in work/7-generate-optimization.md and constraints/project.md. Its entry is '## Optimization $n' in integration-test/optimization-plan.md. The branch $branch is checked out in ./src; change code there only. Write integration-test/OPTIMIZATION-VALIDATION.md. If that file lists failures from earlier attempts, fix them first. Do not build, run or test anything — the pipeline does that. $(visual_note)" \
          "$model" "$log" "proof/7-opt-$n-generation-session-$iter.md" || agent_stop
      fi
      restore_framework
      [ -f "$PATTERNS" ] && "$CW_PY" "$CW_TOOLS/integrity.py" protect --src src --base "$base_sha" --patterns "$PATTERNS" | tee -a "$log"
      endgroup
      [ -f "$VAL" ] || { echo "- no validation file written" > "$dir/attempt.log"; append_val "Missing validation file (attempt $iter)" "$dir/attempt.log"; continue; }
      changed=$(git -C src status --porcelain | wc -l | tr -d ' ')
      [ "$changed" -gt 0 ] || { echo "no source change" > "$dir/attempt.log"; append_val "No change in ./src (attempt $iter)" "$dir/attempt.log"; continue; }

      group "Optimization $n, attempt $iter — build B"
      if ! harness_build "$PWD/src" "$dir/build-$iter.log"; then
        append_val "Build errors (attempt $iter)" "$dir/build-$iter.log"; teardown; endgroup; continue
      fi
      [ -f "$PATTERNS" ] && "$CW_PY" "$CW_TOOLS/integrity.py" protect --src src --base "$base_sha" --patterns "$PATTERNS" > /dev/null
      b_app="$CW_MEASURE/artefacts/opt$n/$(basename "$BUILT_ARTEFACT")"
      artefact_copy "$BUILT_ARTEFACT" "$b_app"
      b_code=$(artefact_fingerprint "$b_app" | sed -n 's/.*code=\([^ ]*\).*/\1/p')
      endgroup
      if [ "$(state_get REPRODUCIBLE)" = "1" ] && [ "$b_code" = "$(state_get A_CODE)" ] && [ "${DRY_RUN:-false}" != "true" ]; then
        echo "The build's code is identical to A — the change never reached the build." > "$dir/attempt.log"
        append_val "Build unchanged (attempt $iter)" "$dir/attempt.log"; continue
      fi

      group "Optimization $n, attempt $iter — correctness gates ($GATES_BEFORE_MEASURE)"
      run_gates "$GATES_BEFORE_MEASURE" "$iter"
      endgroup
      if [ -n "$GATES_FAILED" ]; then
        gate_failures_to_val "$iter" "attempt $iter"
        continue
      fi
      { echo "B_APP=$b_app"; echo "B_CODE=$b_code"; echo "ITER=$iter"; echo "GATES_RUN=$GATES_BEFORE_MEASURE"; } > "$dir/gated"
      passed=1
      break
    done
    if [ $passed -eq 0 ]; then
      git -C src add -A -- . ':(exclude)codeweave-results' && git -C src commit -q -m "opt/$n: FAILED $name (work in progress, for audit)" || true
      write_failed_verdict "$n" "change did not pass the build and gates" "$mpath"
      finish_cycle "$n" "$name" "$branch" "FAILED (gates not passed)" no
      return
    fi
  fi
  # shellcheck disable=SC1090
  . "$dir/gated"
  # A resumed cycle may find ./src elsewhere (Phase 8 leaves it on the results branch; a finished optimization
  # re-measured after its markers were removed). It inspects and commits its own branch, so check that out again.
  # An uncommitted change that is no longer in ./src cannot be judged: redo the cycle.
  if [ "$(git -C src symbolic-ref -q --short HEAD)" != "$branch" ]; then
    local committed
    committed=$(git -C src rev-parse -q --verify "refs/heads/$branch" || true)
    if [ -n "$committed" ] && [ "$committed" != "$base_sha" ]; then
      git -C src checkout -q -f "$branch"
    else
      echo "ERROR: ./src is not on $branch and that branch has no committed change; remove $dir/gated to redo optimization $n" >&2
      exit 1
    fi
  fi

  if [ "$mpath" = core-bench ] && [ ! -f "$dir/bench-built" ]; then
    timebox 900 bash "$HARNESS/bench.sh" --build --src "$PWD/src" --out "$CW_MEASURE/bench/opt$n" \
      > "$dir/bench-build.log" 2>&1 || { tail -30 "$dir/bench-build.log"; exit 1; }
    touch "$dir/bench-built"
  fi

  local order=ABBA rc base_json="$CW_MEASURE/baseline.json" screened_now=""
  [ $((n % 2)) -eq 0 ] && order=BAAB
  [ -f "$base_json" ] || base_json=""

  # MEASURE_SCREEN=on: a short block on the optimization's own view first (run.sh gets CW_VIEWS).
  # A change that does not move that view by MEASURE_SCREEN_MIN_GAIN % is not measured further.
  if [ "$MEASURE_SCREEN" = on ] && [ "$mpath" = game-frame ] && [ ! -f "$dir/measured" ] && [ ! -f "$dir/screened" ]; then
    machine_ready
    group "Optimization $n — screening block ($order, ${MEASURE_SCREEN_VIEWS:-$view})"
    BLOCK_VIEWS="${MEASURE_SCREEN_VIEWS:-$view}"; BLOCK_PAIRS="$MEASURE_SCREEN_PAIRS"
    set +e; measure_block game "opt$n-screen" "$(state_get A_APP)" "$B_APP" "$order"; rc=$?; set -e
    # BLOCK_* are read by measure_block (lib/local.sh).
    # shellcheck disable=SC2034
    BLOCK_VIEWS="" BLOCK_PAIRS=""
    endgroup
    [ $rc -le 1 ] || { echo "ERROR: the screening block failed (exit $rc)" >&2; exit 1; }
    "$CW_PY" "$CW_TOOLS/ab_frames.py" compare --records "$CW_MEASURE/blocks/opt$n-screen/records.json" \
      --view "$view" --metric "$metric" ${base_json:+--baseline "$base_json"} --out "$dir/screen" || true
    local gain
    gain=$("$CW_PY" -c 'import json,sys; d=json.load(open(sys.argv[1])); p=d.get("primary") or {}
print("" if d.get("decision") == "INCOMPLETE" or p.get("delta_pct") is None else round(p["delta_pct"], 2))' "$dir/screen.json" 2> /dev/null || true)
    [ -f "$dir/screen.md" ] && cp "$dir/screen.md" "$REPORTS/ab-screen-opt$n.md"
    if [ -n "$gain" ] && "$CW_PY" -c 'import sys; sys.exit(0 if float(sys.argv[1]) < float(sys.argv[2]) else 1)' "$gain" "$MEASURE_SCREEN_MIN_GAIN"; then
      echo "screening: $view $metric moved ${gain}% (positive = faster), below MEASURE_SCREEN_MIN_GAIN ${MEASURE_SCREEN_MIN_GAIN}%: not measured further"
      write_screened_verdict "$n" "$view" "$metric" "$gain"
      git -C src add -A -- . ':(exclude)codeweave-results' && git -C src commit -q -m "opt/$n: $name (screened out)" || true
      finish_cycle "$n" "$name" "$branch" "REVERT (screened-out)" yes
      return
    fi
    echo "screening: $view $metric moved ${gain:-?}% (positive = faster): measuring in full"
    touch "$dir/screened"; screened_now=1
  fi

  if [ ! -f "$dir/measured" ]; then
    machine_ready
    # Straight after a screening block the Mac is warm and both builds have run: no heat-soak or warm-ups.
    if [ -n "$screened_now" ]; then BLOCK_HEAT_SOAK=0; BLOCK_WARMUPS=0; fi
    group "Optimization $n — game A/B block ($order)"
    set +e; measure_block game "opt$n-game" "$(state_get A_APP)" "$B_APP" "$order"; rc=$?; set -e
    # shellcheck disable=SC2034
    BLOCK_HEAT_SOAK="" BLOCK_WARMUPS=""
    endgroup
    # 0 = complete, 1 = incomplete (judged as INCOMPLETE); anything else is a crash: resume re-measures
    [ $rc -le 1 ] || { echo "ERROR: the game measurement block failed (exit $rc)" >&2; exit 1; }
    if [ "$mpath" = core-bench ]; then
      group "Optimization $n — benchmark A/B block ($order)"
      set +e; measure_block bench "opt$n-bench" "$CW_MEASURE/bench/A" "$CW_MEASURE/bench/opt$n" "$order" "$bench"; rc=$?; set -e
      endgroup
      [ $rc -le 1 ] || { echo "ERROR: the benchmark block failed (exit $rc)" >&2; exit 1; }
    fi
    touch "$dir/measured"
  fi

  group "Optimization $n — verdict"
  local caps=() primary guard=""
  "$CW_PY" "$CW_TOOLS/ab_frames.py" compare --records "$CW_MEASURE/blocks/opt$n-game/records.json" \
    --view "$view" --metric "$metric" ${base_json:+--baseline "$base_json"} --out "$dir/game"
  primary="$dir/game.json"
  if [ "$mpath" = core-bench ]; then
    "$CW_PY" "$CW_TOOLS/ab_frames.py" bench --records "$CW_MEASURE/blocks/opt$n-bench/records.json" \
      ${base_json:+--baseline "$base_json"} --out "$dir/bench"
    primary="$dir/bench.json"; guard="$dir/game.json"
  fi
  rm -f "$dir/visual.json" "$dir/visual.md" "$REPORTS/visual-opt$n.md"
  if visual_check_on; then
    "$CW_PY" "$CW_TOOLS/image_diff.py" --records "$CW_MEASURE/blocks/opt$n-game/records.json" --out "$dir/visual"
    grep -q '"visible_change": true' "$dir/visual.json" && caps+=(--cap visible-change)
  fi
  if [ -f "$PATTERNS" ]; then
    "$CW_PY" "$CW_TOOLS/integrity.py" inspect --src src --base "$(state_get BASE_SHA)" --patterns "$PATTERNS" --out "$dir/inspect.json"
    "$CW_PY" -c 'import json,sys; d=json.load(open(sys.argv[1])); sys.exit(0 if d["tuning_hits"] else 1)' "$dir/inspect.json" && caps+=(--cap tuning-change)
    "$CW_PY" -c 'import json,sys; d=json.load(open(sys.argv[1])); sys.exit(0 if d["sensitive_patterns"] else 1)' "$dir/inspect.json" && caps+=(--cap measurement-sensitive-change)
  fi
  "$CW_PY" "$CW_TOOLS/ab_frames.py" verdict --primary "$primary" ${guard:+--guard "$guard"} \
    ${caps[@]+"${caps[@]}"} --opt "$n" --out "$REPORTS/ab-comparison-opt$n"
  if [ -s "$dir/gates-vs-base-$ITER.txt" ]; then
    { echo; echo "## Correctness gates that fail on the base too"; echo; sed 's/^/- /' "$dir/gates-vs-base-$ITER.txt"; } \
      >> "$REPORTS/ab-comparison-opt$n.md"
  fi
  cp "$dir/game.md" "$REPORTS/ab-game-opt$n.md"
  [ -f "$dir/bench.md" ] && cp "$dir/bench.md" "$REPORTS/ab-bench-opt$n.md"
  if [ -f "$dir/visual.md" ]; then cp "$dir/visual.md" "$REPORTS/visual-opt$n.md"; fi
  [ -f "$REPORTS/ab-screen-opt$n.md" ] && printf '\n## Screening block\n\nThe change first passed a screening block on %s (MEASURE_SCREEN): %s\n' \
    "${MEASURE_SCREEN_VIEWS:-$view}" "integration-test/reports/ab-screen-opt$n.md" >> "$REPORTS/ab-comparison-opt$n.md"
  endgroup

  # GATES_BEFORE_MEASURE=quick: only a change worth keeping gets the full gates, after measuring.
  local decision gate_ok=yes
  decision=$("$CW_PY" -c 'import json,sys; print(json.load(open(sys.argv[1]))["decision"])' "$REPORTS/ab-comparison-opt$n.json")
  if [ "${GATES_RUN:-all}" = quick ] && { [ "$decision" = KEEP ] || [ "$decision" = INVESTIGATE ]; }; then
    if [ ! -f "$dir/gated-full" ]; then
      group "Optimization $n — full correctness gates (measured $decision)"
      run_gates all full
      endgroup
      echo "${GATES_FAILED:-passed}" > "$dir/gated-full"
    fi
    if [ "$(cat "$dir/gated-full")" != passed ]; then
      gate_ok=no
      fail_after_measuring "$n" "$decision" "$(cat "$dir/gated-full")"
    elif [ -s "$dir/gates-vs-base-full.txt" ]; then
      { echo; echo "## Correctness gates that fail on the base too"; echo; sed 's/^/- /' "$dir/gates-vs-base-full.txt"; } \
        >> "$REPORTS/ab-comparison-opt$n.md"
    fi
  fi

  # Commit only the agent's own changes (protected paths are already restored).
  local paths
  paths=$("$CW_PY" -c 'import json,sys; d=json.load(open(sys.argv[1])); print("\n".join(p for p in d["changed"] if p not in d["protected_hits"]))' "$dir/inspect.json" 2> /dev/null \
          || { git -C src diff --name-only "$(state_get BASE_SHA)"; git -C src ls-files --others --exclude-standard; })
  local p
  while IFS= read -r p; do
    [ -n "$p" ] && git -C src add -- "$p"
  done <<< "$paths"
  git -C src commit -q -m "opt/$n: $name" || true
  local verdict
  verdict=$("$CW_PY" -c 'import json,sys; d=json.load(open(sys.argv[1])); print("%s (%s)" % (d["decision"], d["decision_signal"]))' "$REPORTS/ab-comparison-opt$n.json")
  finish_cycle "$n" "$name" "$branch" "$verdict" "$gate_ok"
}

finish_cycle() {   # N NAME BRANCH VERDICT GATE_OK
  local n="$1" dir="$CW_MEASURE/cycles/opt$1"
  git -C src push -q --no-verify origin "+$3:$3" || echo "WARNING: could not push $3 to the copy"
  [ -f "$VAL" ] && cp "$VAL" "proof/7-opt-$n-validation.md"
  {
    echo "# Optimization $n complete"
    echo
    echo "- Name: $2"
    echo "- Branch: $3 (in the copy)"
    echo "- Gate OK: $5"
    echo "- Verdict: $4"
    echo "- Details: integration-test/reports/ab-comparison-opt$n.md"
  } > "proof/7-opt-$n-complete.md"
  rm -f "$VAL"
  git add -A proof "$HARNESS" && git commit -q -m "Phase 7: optimization $n — $4" || true
  echo "$4" > "$dir/done"
  echo "Optimization $n: $4"
}

case "${1:-}" in
  select) step_select ;;
  cycle)  step_cycle "${2:-}" ;;
  *) echo "usage: $0 select|cycle N" >&2; exit 2 ;;
esac
