#!/usr/bin/env bash
# Drive a benchmark end-to-end from the CLI via `lmw -p` (one-shot mode).
#
# `lmw -p "<prompt>"` sends one prompt, waits for the turn to complete, then
# exits — and each invocation opens a FRESH session over the app's Unix socket
# (CLIBridgeConnection.handleStartSession -> ChatService.newSession, empty
# messages), so a loop of N invocations == N independent runs, the same
# "new session per run" discipline the GUI bench workflow uses. Prompts go
# through the exact same ChatService -> streamOnce -> AgentMetricsLogger path,
# so the `stream_round` JSONL that analyze.sh consumes is emitted identically.
#
# Usage:
#   ./bench/run-cli.sh <bench_slug> [n] [--prompt "..."] [--no-warmup]
#
#   <bench_slug>   one of: bench-shallow-fixed | bench-shallow-explore |
#                  bench-medium | bench-path-trace (or any slug if --prompt given)
#   [n]            number of measured runs (default 5)
#   --prompt "…"   override the prompt instead of pulling it from prompts.md
#   --no-warmup    skip the (untagged) warmup run
#
# Env overrides:
#   LMW          lmw binary to use (default: lmw). e.g. LMW=.build/release/lmw
#   LMW_MODE     session mode for the one-shot runs (default: explore)
#   LMW_TIMEOUT  per-run wall-clock cap in seconds (default: 300). A runaway /
#                stuck turn is cancelled past this and counted as a failed run,
#                so one bad run can't hang the whole bench.
#
# Example:
#   ./bench/run-cli.sh bench-medium 5
#   LMW=.build/debug/lmw ./bench/run-cli.sh bench-shallow-fixed 3
#
# Notes:
#   * Requires the macOS app to be RUNNING (socket at ~/.local-model-wrangler/cli.sock)
#     and `${LMW}`, `yq`, `jq` on PATH.
#   * The warmup run is executed with bench_slug="" so it is NOT logged/aggregated.
#   * bench_slug is hot-reloaded from settings.yaml on each logStreamRound, so no
#     app restart is needed (which would kill llama-server and drop the warmed KV cache).
#   * On exit (incl. Ctrl-C / error) bench_slug is always restored to "".

set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
prompts_md="$here/prompts.md"
settings="$HOME/.local-model-wrangler/config/settings.yaml"
socket="$HOME/.local-model-wrangler/cli.sock"
log="$HOME/.local-model-wrangler/logs/agent.jsonl"
LMW="${LMW:-lmw}"
LMW_MODE="${LMW_MODE:-explore}"
LMW_TIMEOUT="${LMW_TIMEOUT:-300}"

# --- args ---------------------------------------------------------------
slug="${1:-}"
shift || true
n=5
prompt=""
do_warmup=1
while [[ $# -gt 0 ]]; do
  case "$1" in
    --prompt)    prompt="${2:-}"; shift 2 ;;
    --no-warmup) do_warmup=0; shift ;;
    [0-9]*)      n="$1"; shift ;;
    *) echo "Unknown arg: $1" >&2; exit 1 ;;
  esac
done

if [[ -z "$slug" ]]; then
  echo "Usage: $0 <bench_slug> [n] [--prompt \"...\"] [--no-warmup]" >&2
  exit 1
fi

# --- preflight ----------------------------------------------------------
command -v "$LMW" >/dev/null 2>&1 || { echo "Error: lmw binary '$LMW' not found" >&2; exit 1; }
for bin in yq jq; do
  command -v "$bin" >/dev/null 2>&1 || { echo "Error: '$bin' not found in PATH" >&2; exit 1; }
done
if [[ ! -S "$socket" ]]; then
  echo "Error: app socket not found at $socket — is the local-model-wrangler app running?" >&2
  exit 1
fi
[[ -f "$settings" ]] || { echo "Error: settings.yaml not found at $settings" >&2; exit 1; }

# --- resolve prompt -----------------------------------------------------
if [[ -z "$prompt" ]]; then
  # Pull the first bare ``` fenced block under the `## ...bench_slug: <slug>` header.
  # Match the slug EXACTLY (it is wrapped in backticks in prompts.md, e.g.
  # `bench_slug: bench-shallow`) so `bench-shallow` can't swallow the
  # `bench-shallow-fixed` section. Every `## ` header re-arms the matcher, so a
  # later section turns extraction back off. `bash`-tagged fences (the yq
  # examples) are skipped — we only open on a bare ```.
  prompt="$(awk -v slug="$slug" '
    /^## / { found = index($0, "bench_slug: " slug "`") > 0; infence = 0; next }
    found && /^```[[:space:]]*$/ { if (!infence) { infence = 1; next } else { exit } }
    found && infence { print }
  ' "$prompts_md")"
  if [[ -z "$prompt" ]]; then
    echo "Error: no prompt found for slug '$slug' in $prompts_md (pass --prompt to override)" >&2
    exit 1
  fi
fi

# Pass the slug through the environment, not interpolated into the yq
# expression — a slug with a quote/newline would otherwise break or inject the
# expression (`--prompt` allows arbitrary slugs).
set_slug() { LMW_BENCH_SLUG="$1" yq -i '.bench_slug = strenv(LMW_BENCH_SLUG)' "$settings"; }
# Always leave the operating log clean, even on interrupt/error. A separate
# INT/TERM handler makes Ctrl-C abort the whole run (exit 130) rather than be
# counted as one failed run and let the loop continue to the next iteration.
tmpdir=""
trap 'set_slug ""; [[ -n "$tmpdir" ]] && rm -rf "$tmpdir"' EXIT
trap 'echo; echo "🫛 中断されたのだ (interrupted)" >&2; exit 130' INT TERM

echo "🫛 bench-cli: slug=$slug  n=$n  warmup=$do_warmup"
echo "🫛 prompt (first line): $(printf '%s' "$prompt" | head -1)"

# --- warmup (untagged: bench_slug="" => not logged) ---------------------
set_slug ""
if [[ "$do_warmup" -eq 1 ]]; then
  echo "🫛 warmup run (not logged)…"
  if ! "$LMW" -p "$prompt" --mode "$LMW_MODE" --timeout "$LMW_TIMEOUT" >/dev/null 2>&1; then
    echo "⚠ warmup run failed (continuing; warmup is not measured)" >&2
  fi
fi

# --- measured runs ------------------------------------------------------
# A single run can fail (the local model occasionally errors). Keep going so the
# surviving runs still produce a median, but COUNT failures and surface them: a
# silently-dropped run would let analyze.sh aggregate fewer samples than asked
# for, or fall back to stale data, and read as a clean result.
set_slug "$slug"
# Remember where the log ends NOW (after warmup), so the analysis below can be
# scoped to only the lines this invocation appends. analyze.sh otherwise
# aggregates every past run sharing this slug, mixing stale samples in.
log_start_lines=0
[[ -f "$log" ]] && log_start_lines=$(wc -l < "$log")
ok=0
failed=0
for i in $(seq 1 "$n"); do
  echo "🫛 run $i/${n}…"
  if "$LMW" -p "$prompt" --mode "$LMW_MODE" --timeout "$LMW_TIMEOUT" >/dev/null 2>&1; then
    ok=$((ok + 1))
  else
    failed=$((failed + 1))
    echo "⚠ run $i failed (lmw exited non-zero)" >&2
  fi
done
echo "🫛 measured runs: $ok ok, $failed failed (of $n)"

# --- restore + analyze --------------------------------------------------
set_slug ""

# No surviving runs: nothing to aggregate, so don't even call analyze — just
# fail loudly.
if [[ "$ok" -eq 0 ]]; then
  echo "❌ all $n measured runs failed — nothing to analyze, results are not trustworthy" >&2
  exit 1
fi

echo "🫛 done. analyzing…"
tmpdir="$(mktemp -d -t lmw-bench)"
raw="$tmpdir/raw.jsonl"
clean="$tmpdir/clean.jsonl"

# 1) Scope to ONLY this invocation's appended lines, so past runs with the same
#    slug can't leak in.
tail -n "+$((log_start_lines + 1))" "$log" > "$raw"

# 2) Keep only turns that completed cleanly. A run's stream_round lines are in
#    the log even if the run later failed, so a plain slice would still feed
#    failed/truncated turns into the aggregate. We mirror `lmw -p`'s exit-code
#    rule via turn_summary.exit_reason: a turn counts as OK iff it ends in
#    final_answer or empty_response (both are `reason=completed`, exit 0;
#    empty_response is a pathology the bench tracks). max_rounds (pendingContinuation),
#    stream_error and cancelled are exit 1 and are dropped. Keeping ONLY turn_ids
#    that have such a turn_summary also drops mid-turn-aborted runs that never
#    logged one. This makes analyze.sh's run count match $ok.
good_ids="$(jq -c -s '
  [ .[]
    | select(.kind == "turn_summary"
             and (.exit_reason == "final_answer" or .exit_reason == "empty_response"))
    | .turn_id ]
' "$raw")"
jq -c --argjson good "$good_ids" '
  select((.turn_id // null) as $t | $t != null and ($good | index($t)))
' "$raw" > "$clean"

# analyze.sh exits non-zero on "no matching runs / no log / jq missing". Capture
# that instead of swallowing it, so an aggregation failure doesn't read as a
# clean bench result.
analyze_status=0
"$here/analyze.sh" "$slug" "$clean" || analyze_status=$?

if [[ "$failed" -gt 0 ]]; then
  echo "⚠ $failed/$n runs failed; the aggregate above is over the $ok surviving runs" >&2
fi
if [[ "$analyze_status" -ne 0 ]]; then
  echo "❌ analyze.sh failed (exit $analyze_status) — could not aggregate results" >&2
  exit "$analyze_status"
fi
