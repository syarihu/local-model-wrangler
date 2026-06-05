#!/usr/bin/env bash
# Summarize per-run metrics for a given bench_slug from agent.jsonl.
#
# Usage:
#   ./bench/analyze.sh <bench_slug> [path/to/agent.jsonl]
#
# Reads stream_round events tagged with `bench_slug`, groups them by
# `turn_id` (= one run = one user submission of the bench prompt), and
# prints one summary line per run plus aggregate stats across runs.
#
# Default log path: ~/.local-model-wrangler/logs/agent.jsonl
#
# Exit codes:
#   0 — at least one run found
#   1 — no matching runs (or jq missing)

set -euo pipefail

slug="${1:-}"
log_path="${2:-$HOME/.local-model-wrangler/logs/agent.jsonl}"

if [[ -z "$slug" ]]; then
  echo "Usage: $0 <bench_slug> [path/to/agent.jsonl]" >&2
  exit 1
fi

if ! command -v jq >/dev/null 2>&1; then
  echo "jq not found in PATH" >&2
  exit 1
fi

if [[ ! -f "$log_path" ]]; then
  echo "log not found: $log_path" >&2
  exit 1
fi

echo "== bench_slug: $slug =="
echo "log: $log_path"
echo

# Per-run summary: group all stream_round events with matching slug by turn_id.
# For each run we report:
#   round count, max TTFT, p95 TTFT (ceil(0.95 * n) - 1; for n<10 this
#   lands at or near the maximum since there isn't enough data to
#   interpolate a real tail percentile),
#   final prompt_bytes, final tool_result_bytes_total,
#   payload_hash count (= unique cache-prefix shapes within run),
#   nudge_present rounds, first_byte_missing rounds.
per_run_json="$(jq -c -s --arg slug "$slug" '
  map(select(.kind == "stream_round" and .bench_slug == $slug))
  | group_by(.turn_id)
  | map(
      . as $g
      | ($g | map(.first_byte_ms // null)) as $ttfts
      | ($ttfts | map(select(. != null))) as $ttfts_present
      | ($ttfts | map(select(. == null)) | length) as $missing
      | ($ttfts_present | sort) as $sorted
      | ($sorted | length) as $n
      | {
          turn_id: $g[0].turn_id,
          rounds: ($g | length),
          max_ttft_ms: ($sorted | last // 0),
          # p95 = ceil(0.95 * n) - 1 takes "the first value in the top 5%".
          # n=1: index 0 (= the only value). n=2: index 1 (= the larger). n=20: index 18.
          # The old implementation used floor((n-1)*95/100), which had a bug of returning near the minimum for n<10.
          p95_ttft_ms: (if $n >= 1 then $sorted[((($n * 95) + 99) / 100 | floor) - 1] else 0 end),
          median_ttft_ms: (if $n >= 1 then $sorted[($n / 2 | floor)] else 0 end),
          spike_rounds_over_30s: ($ttfts_present | map(select(. > 30000)) | length),
          first_byte_missing_count: $missing,
          final_prompt_bytes: ($g | last | .prompt_bytes),
          final_tool_result_bytes_total: ($g | last | .tool_result_bytes_total),
          payload_hash_count: ($g | map(.payload_hash // empty) | unique | length),
          nudge_rounds: ($g | map(select(.nudge_present == true)) | length)
        }
    )
' "$log_path")"

if [[ "$(echo "$per_run_json" | jq 'length')" == "0" ]]; then
  echo "(no runs found for slug=$slug)" >&2
  exit 1
fi

echo "$per_run_json" | jq -r '
  .[] | [
    .turn_id[0:8] + "…",
    "rounds=" + (.rounds | tostring),
    "median=" + (.median_ttft_ms | tostring) + "ms",
    "p95=" + (.p95_ttft_ms | tostring) + "ms",
    "max=" + (.max_ttft_ms | tostring) + "ms",
    "spikes>30s=" + (.spike_rounds_over_30s | tostring),
    "missing_first_byte=" + (.first_byte_missing_count | tostring),
    "final_prompt=" + (.final_prompt_bytes | tostring) + "B",
    "final_tool=" + (.final_tool_result_bytes_total | tostring) + "B",
    "nudge=" + (.nudge_rounds | tostring)
  ] | join("  ")
'

echo
echo "== aggregate across runs =="
# Print core metrics (central, typical values) and pathology metrics
# (occurrence rates / distributions) separately. The policy is to read
# Before/After comparisons off the core metrics while still tracking pathology
# openly (= don't exclude runaway runs from the aggregate). Weight whether
# `spike rate` and `empty rate` grew across the change as heavily as a median
# improvement.
echo "$per_run_json" | jq -r '
  (length) as $n
  | (map(.rounds) | add) as $total_rounds
  | (map(.median_ttft_ms) | sort) as $medians
  | (map(.max_ttft_ms) | sort) as $maxes
  | (map(.rounds) | sort) as $round_dist
  | (map(.spike_rounds_over_30s) | add) as $total_spikes
  | (map(.first_byte_missing_count) | add) as $total_missing
  | (map(select(.first_byte_missing_count > 0)) | length) as $empty_runs
  | (map(.rounds) | add / $n) as $avg_rounds
  | "runs:                " + ($n | tostring),
    "-- core metrics --",
    "median(median TTFT): " + ($medians[$n / 2 | floor] | tostring) + "ms",
    "median(max TTFT):    " + ($maxes[$n / 2 | floor] | tostring) + "ms",
    "avg rounds/run:      " + ($avg_rounds | tostring),
    "rounds (min..max):   " + ($round_dist[0] | tostring) + ".." + ($round_dist | last | tostring),
    "-- pathology metrics --",
    "spike>30s rate:      " + ($total_spikes | tostring) + "/" + ($total_rounds | tostring) + " rounds (" + ((($total_spikes * 100) / $total_rounds | floor) | tostring) + "%)",
    "empty-response rate: " + ($empty_runs | tostring) + "/" + ($n | tostring) + " runs (" + ((($empty_runs * 100) / $n | floor) | tostring) + "%)",
    "missing first byte:  " + ($total_missing | tostring) + " rounds total"
'
