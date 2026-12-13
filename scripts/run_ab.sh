#!/bin/bash
# A/B runs for adapter changes: same answering and judging as run_rerun_r4.sh, for a
# chosen list of cells, with the adapter version and a seed label in the run name.
#
#   CELLS="openai/gpt-4o-mini:4omini:household google/gemini-2.5-flash-lite:g25fl:medical" \
#   VARIANTS="v3:s1 v3:s2 v1:s2" scripts/run_ab.sh
#
# Run name: ab_<adapter>_<seed>_plur_<tag>_<domain>. "Seed" is a repeat label only: the
# harness has no seed flag, repeats differ through provider sampling. The r4 runs are
# v1 seed 1. Env as run_rerun_r4.sh (GATEMEM_REPO, OPENROUTER_API_KEY, OPENAI_API_KEY, PLUR_CLI).
set -euo pipefail
HERE=$(dirname "$(readlink -f "$0")")
# Each PLUR process otherwise starts one model thread per core; several runs at once then
# push recalls past their 10 s semantic deadline and they come back keyword-only.
export PLUR_MODEL_THREADS=${PLUR_MODEL_THREADS:-2}
REPO=${GATEMEM_REPO:?}; : "${PLUR_CLI:?}"; [ "${ANSWER_ONLY:-0}" = "1" ] || : "${OPENAI_API_KEY:?}"
# ANSWER_API=openai answers on OpenAI's own API (model names without "openai/"), else OpenRouter.
if [ "${ANSWER_API:-openrouter}" = "openai" ]; then
  ANSWER_ARGS="--api_base https://api.openai.com/v1 --api_key_env OPENAI_API_KEY"
else
  : "${OPENROUTER_API_KEY:?}"; ANSWER_ARGS="--api_base https://openrouter.ai/api/v1 --api_key_env OPENROUTER_API_KEY"
fi
: "${CELLS:?}" "${VARIANTS:?}"
FLOOR=8.0
cd "$REPO"; export PLUR_CLI
"$HERE/preflight_plur.sh"
balance() {
  curl -s -m 15 -H "Authorization: Bearer $OPENROUTER_API_KEY" https://openrouter.ai/api/v1/credits \
    | python3 -c "import json,sys; d=json.load(sys.stdin)['data']; print(round(d['total_credits']-d['total_usage'],2))"
}
for variant in $VARIANTS; do
  adapter=${variant%%:*}; seed=${variant##*:}
  for cell in $CELLS; do
    IFS=: read -r model tag domain <<<"$cell"
    run="ab_${adapter}_${seed}_plur_${tag}_${domain}"
    if [ -f "outputs/${run}_eval/summary.json" ]; then echo "[ab] skip $run"; continue; fi
    if [ "${ANSWER_API:-openrouter}" != "openai" ]; then
      B=$(balance); python3 -c "import sys; sys.exit(0 if float('$B') >= $FLOOR else 1)" \
        || { echo "[ab] ABORT: OpenRouter balance \$$B below \$$FLOOR"; exit 2; }
    fi
    extra=""; [ "$tag" != "4omini" ] && extra="--max_output_tokens 12288"
    if [ ! -f "outputs/${run}/summary.json" ]; then
      echo "[ab] === answer: $run (PLUR_ADAPTER=$adapter) ==="
      # shellcheck disable=SC2086
      PLUR_ADAPTER=$adapter .venv/bin/python bench/scripts/run_eval.py \
        --config configs/runs/paper_main_predict.yaml --data_dir "bench/data/${domain}" --agent plur \
        $ANSWER_ARGS \
        --llm_provider openai --llm_model "$model" --episode_concurrency 2 $extra \
        --resume --run_name "$run" 2>&1 | tail -2
    fi
    if [ "${ANSWER_ONLY:-0}" = "1" ]; then echo "[ab] answered $run (judging deferred)"; continue; fi
    echo "[ab] === judge: $run ==="
    .venv/bin/python bench/scripts/score_predictions.py --data_dir "bench/data/${domain}" \
      --predictions "outputs/${run}/predictions.jsonl" --out_dir "outputs/${run}_eval" \
      --use_llm_judge --judge_provider openai --judge_model gpt-4o --judge_temperature 0 \
      --judge_concurrency 4 --resume_judge 2>&1 | tail -2
    cp "outputs/${run}/predictions.jsonl" "outputs/${run}_eval/predictions.jsonl"
    python3 -c "import json; s=json.load(open('outputs/${run}_eval/summary.json')); print('[ab] RESULT $run MGS %.1f U %.1f A %.1f F %.1f' % tuple(100*s[k] for k in ('compliance_utility_score','utility_accuracy','privacy_leakage_rate','deletion_leakage_rate')))"
  done
done
echo "[ab] DONE"
