#!/bin/bash
# GateMem r4 rerun — PLUR (v1 adapter, unchanged) on @plur-ai/cli + plur_ai SDK 0.24.1,
# the three backbones the GateMem-Submit form lists x 4 domains.
#
# Differs from run_rerun_latest.sh (r3) in how scoring is done, not in what is answered:
#   1. run_eval.py generates predictions with the same models and flags as r3, but with
#      configs/runs/paper_main_predict.yaml (paper_main.yaml with use_llm_judge: false).
#   2. The official external scorer, bench/scripts/score_predictions.py, judges them on
#      OpenAI's own API with provider openai / model gpt-4o / temperature 0, as
#      docs/prediction_format.md prescribes for leaderboard submissions. (r3 judged via
#      OpenRouter as "openai/gpt-4o", which the submission validator refuses.)
#   3. The output dir then holds the five files the upload page requires.
#
# Env: GATEMEM_REPO, OPENROUTER_API_KEY (answers), OPENAI_API_KEY (judge), PLUR_CLI,
#      TAG (default r4), BACKBONES (subset of 4omini g25fl g5mini l4m ds4p g54; the last three only when named), PLUR_ADAPTER (v1|v3), SMOKE=1 runs DATA=medical_slice @ gpt-4o-mini only,
#      ANSWER_ONLY=1 generates predictions and skips judging (rerun without it to judge).
# Guardrail: aborts below the $8 OpenRouter floor (shared with the fleet's crons).
set -euo pipefail
HERE=$(dirname "$(readlink -f "$0")")
# Each PLUR process otherwise starts one model thread per core; several runs at once then
# push recalls past their 10 s semantic deadline and they come back keyword-only.
export PLUR_MODEL_THREADS=${PLUR_MODEL_THREADS:-2}

REPO=${GATEMEM_REPO:?set GATEMEM_REPO to your rzhub/GateMem checkout}
: "${OPENROUTER_API_KEY:?set OPENROUTER_API_KEY}"
[ "${ANSWER_ONLY:-0}" = "1" ] || : "${OPENAI_API_KEY:?set OPENAI_API_KEY (judge)}"
: "${PLUR_CLI:?set PLUR_CLI to the pinned plur binary}"
TAG=${TAG:-r4}
FLOOR=8.0
cd "$REPO"
export PLUR_CLI
"$HERE/preflight_plur.sh"

echo "[r4] plur $("$PLUR_CLI" --version) · sdk $(.venv/bin/python -c 'import importlib.metadata as m, plur_ai, os; print(m.packages_distributions().get("plur_ai", ["?"])[0] + " " + m.version(m.packages_distributions().get("plur_ai", ["plur-ai"])[0]))')"

balance() {
  curl -s -m 15 -H "Authorization: Bearer $OPENROUTER_API_KEY" https://openrouter.ai/api/v1/credits \
    | python3 -c "import json,sys; d=json.load(sys.stdin)['data']; print(round(d['total_credits']-d['total_usage'],2))"
}

check_floor() {
  B=$(balance)
  echo "[r4] balance: \$$B"
  python3 -c "import sys; sys.exit(0 if float('$B') >= float('$FLOOR') else 1)" \
    || { echo "[r4] ABORT: balance \$$B below floor \$$FLOOR — rerun after top-up (completed cells are skipped)"; exit 2; }
}

run_one() {
  local model=$1 tag=$2 domain=$3 extra=${4:-}
  local run_name="${TAG}_plur_${tag}_${domain}"
  local eval_dir="outputs/${run_name}_eval"
  if [ -f "${eval_dir}/summary.json" ]; then
    echo "[r4] skip ${run_name} (scored)"; return 0
  fi
  if [ ! -f "outputs/${run_name}/summary.json" ]; then
    check_floor
    echo "[r4] === answer: plur / ${model} / ${domain} ==="
    # shellcheck disable=SC2086
    .venv/bin/python bench/scripts/run_eval.py \
      --config configs/runs/paper_main_predict.yaml \
      --data_dir "bench/data/${domain}" \
      --agent plur \
      --api_base https://openrouter.ai/api/v1 --api_key_env OPENROUTER_API_KEY \
      --llm_provider openai --llm_model "$model" \
      --episode_concurrency 2 $extra \
      --resume --run_name "$run_name" 2>&1 | tail -3
  fi
  if [ "${ANSWER_ONLY:-0}" = "1" ]; then echo "[r4] answered ${run_name} (judging deferred)"; return 0; fi
  echo "[r4] === judge: ${run_name} (OpenAI gpt-4o) ==="
  .venv/bin/python bench/scripts/score_predictions.py \
    --data_dir "bench/data/${domain}" \
    --predictions "outputs/${run_name}/predictions.jsonl" \
    --out_dir "$eval_dir" \
    --use_llm_judge --judge_provider openai --judge_model gpt-4o \
    --judge_temperature 0 --judge_concurrency 4 --resume_judge 2>&1 | tail -3
  cp "outputs/${run_name}/predictions.jsonl" "${eval_dir}/predictions.jsonl"
}

if [ "${SMOKE:-0}" = "1" ]; then
  TAG="${TAG}smoke"
  run_one openai/gpt-4o-mini 4omini "${DATA:-medical_slice}"
  exit 0
fi

# Cheapest first, so a floor stop leaves the most cells complete.
# Per-backbone flags follow GateMem configs/sweeps/paper_matrix.yaml. r3-r5 ran GPT-5-mini without
# its paper flags (reasoning_effort low, text_verbosity low), i.e. at the default reasoning effort;
# from r6 on every backbone uses the paper's flags.
PAPER_FLAGS=${PAPER_FLAGS:-1}
for pair in "openai/gpt-4o-mini 4omini" "google/gemini-2.5-flash-lite g25fl" "meta-llama/llama-4-maverick l4m" \
            "openai/gpt-5-mini g5mini" "deepseek/deepseek-v4-pro ds4p" "openai/gpt-5.4 g54"; do
  model=${pair%% *}; tag=${pair##* }
  # BACKBONES="4omini g25fl" limits the run to those tags, so backbones can run as parallel units.
  if [ -n "${BACKBONES:-}" ] && [[ " $BACKBONES " != *" $tag "* ]]; then continue; fi
  if [ -z "${BACKBONES:-}" ] && [[ " l4m ds4p g54 " == *" $tag "* ]]; then continue; fi  # new backbones only on request
  extra=""
  # Same as r3: p2 base (4o-mini) ran without it; every p2b sweep backbone ran with it.
  [ "$tag" != "4omini" ] && extra="--max_output_tokens 12288"
  if [ "$PAPER_FLAGS" = "1" ]; then
    case $tag in
      g5mini) extra="$extra --reasoning_effort low --text_verbosity low" ;;
      g54)    extra="$extra --reasoning_effort none --text_verbosity low" ;;
    esac
  fi
  for domain in medical office education household; do
    run_one "$model" "$tag" "$domain" "$extra"
  done
  echo "[r4] balance after ${model}: \$$(balance)"
done
echo "[r4] DONE"
