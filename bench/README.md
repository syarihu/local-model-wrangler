# local-agent-base benchmarks

`local-agent-base` 自体に対する固定プロンプトのベンチマーク集。実プロジェクトの実装タスクで計測すると改善が組み込まれた瞬間に再現性を失うので、本リポジトリ自身を対象にした read-only タスクで Before/After 比較するためのもの。

## ファイル構成

| | 中身 |
|---|---|
| `prompts.md` | Bench 1〜3 のコピペ用プロンプト本体 |
| `analyze.sh` | 直近 1 run の TTFT 分布 / 累積バイト / スパイク数を出すヘルパー |

## 計測手順

### 1. 事前準備

- llama-server を**新規起動**（KV cache を完全クリア）
- `local-agent-base` を exploration target に追加 / 選択
- `~/.local-agent-base/config/settings.yaml` を編集:

```yaml
bench_slug: bench-shallow   # 計測する bench 名
tool_benchmark_mode: full   # 通常運用と同じツール構成
```

設定変更後はアプリ再起動。`bench_slug` が `stream_round` の JSONL に乗るようになる。

### 2. ベンチ実行

- 新規セッションを開く（過去履歴の汚染を避ける）
- `prompts.md` の対象 Bench をコピペで投入
- 完了まで放置

### 3. ウォームアップ

**最初の 1 回は warmup として捨てる**。模型ロードや disk cache の暖まりで TTFT がブレるため。本計測は 2 回目以降。

### 4. 反復回数

- 通常: **n = 5** （median と IQR を出す）
- 重要比較: **n = 7**

各 run でセッションを破棄して新しく作る（履歴混入防止）。

### 5. 解析

```bash
./bench/analyze.sh bench-shallow
```

`agent.jsonl` から `bench_slug` 一致の `stream_round` を全部拾って:
- 各 run ごとの round 数 / 最大 TTFT / 累積 tool_result_bytes / payload_hash 数 / nudge_present 数 / first_byte_ms が null だった round 数
- run 横断の p50 / p95 / max

を表示する。

### 6. 比較基準

Before/After の採用基準:

| 指標 | 採用条件 |
|---|---|
| **median TTFT (p50)** | 改善 |
| **p95 TTFT** | 悪化なし |
| **完走率** | 全 run が `max_tool_rounds` 未満で終わってる |
| **first_byte_missing_count** | 増えてない |

「平均だけ改善で p95 が悪化」は LLM のブレで見せかけの改善になりうるので採用しない（codex 助言）。

## 採用ベンチ一覧

| Bench | 種別 | 期待 rounds | 期待 tool_result_total | 狙い |
|---|---|---|---|---|
| 1: Shallow | Read-only | 4-6 | ~5KB | 基本ツール選択 (`semantic_search` → `read_file`) |
| 2: Medium | Read-only | 8-12 | ~30KB | 機能横断調査 (auto-retry の流れ) |
| 3: Path-trace | Read-only | 10-15 | ~40-60KB | 特定経路追跡 (preassembly 経路の関数連鎖) |

`Bench 3` は当初「ChatService.swift 全体読み込み」だったが、再現性が落ちるとの指摘で**特定経路追跡型**に縮小（codex 助言）。

## 注意事項

- ベンチ中は他アプリ負荷を下げる（特に GPU を使うもの）
- 計測終了後は `settings.yaml` の `bench_slug` を空文字に戻す（運用ログを汚さないため）
- `cat ~/.local-agent-base/logs/agent.jsonl | tail -200 > /tmp/last-bench.jsonl` でスナップショットを残しておくと後で再解析できる
