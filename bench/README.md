# local-agent-base benchmarks

`local-agent-base` 自体に対する固定プロンプトのベンチマーク集。実プロジェクトの実装タスクで計測すると改善が組み込まれた瞬間に再現性を失うので、本リポジトリ自身を対象にした read-only タスクで Before/After 比較するためのもの。

## ファイル構成

| | 中身 |
|---|---|
| `prompts.md` | Bench 1〜3 のコピペ用プロンプト本体 |
| `analyze.sh` | 直近 N run の TTFT 分布 / 累積バイト / スパイク数を出すヘルパー |

## 計測手順

### 1. 事前準備

- llama-server を**新規起動**（KV cache を完全クリア）
- `local-agent-base` を exploration target に追加 / 選択
- `~/.local-agent-base/config/settings.yaml` の `bench_slug` は **空のまま** にしておく（warmup を計測対象から外すため）

```yaml
# bench_slug を書かない、または空文字 ""
tool_benchmark_mode: full   # 通常運用と同じツール構成
```

### 2. ウォームアップ（重要）

**`bench_slug` を未設定の状態で**、適当なプロンプト（`Bench 1` でも別のでも可）を新規セッションで 1 回流す。これは:

- モデルが GPU メモリにロードされ、初回 disk read のキャッシュが温まる
- llama-server の slot に system + tools の prefix が cache される
- このラウンドの TTFT は不安定なので**集計対象に含めない**

→ `bench_slug` 未設定なので、`stream_round` の JSONL に `bench_slug` フィールドは出ない = `analyze.sh` の集計から自動的に除外される。

### 3. bench_slug を設定（アプリ再起動不要）

ウォームアップ完了後、別ターミナルから:

```bash
yq -i '.bench_slug = "bench-shallow"' ~/.local-agent-base/config/settings.yaml
```

`AgentMetricsLogger.logStreamRound` は **JSONL に書き出す直前に `settings.yaml` を再読込**して `bench_slug` を反映する設計なので、**アプリ再起動は不要**。次に走る `logStreamRound` 呼び出し（= 次にストリームが完了するラウンドの末尾）から JSONL に `"bench_slug": "bench-shallow"` が乗る。

> **なぜ再起動しないのか**: アプリを再起動すると `applicationWillTerminate` 経由で llama-server も道連れに死ぬので、せっかく温めた KV cache が消える。`bench_slug` だけは disk からのホットリロード対応にしてある。

### 4. ベンチ実行

- **新規セッション**を開く（過去履歴の汚染を避ける）
- `prompts.md` の対象 Bench をコピペで投入
- 完了まで放置
- これを **n = 5** 回繰り返す（重要比較なら n = 7）
- 各 run でセッションを破棄して新しく作る（履歴混入防止）

### 5. 後始末（運用ログを汚さないため）

```bash
yq -i '.bench_slug = ""' ~/.local-agent-base/config/settings.yaml
```

これも次の `logStreamRound` から反映される、再起動不要。

### 6. 解析

```bash
./bench/analyze.sh bench-shallow
```

`agent.jsonl` から `bench_slug` 一致の `stream_round` を全部拾って:
- 各 run ごとの round 数 / median TTFT / p95 TTFT / max TTFT / 累積 tool_result_bytes / payload_hash 数 / nudge_present 数 / first_byte_ms が null だった round 数
- run 横断の median(median TTFT) / median(max TTFT) / total spikes / total missing first byte / avg rounds per run

を表示する。

### 7. 比較基準

Before/After の採用基準:

| 指標 | 採用条件 |
|---|---|
| **median TTFT (p50)** | 改善 |
| **p95 TTFT** | 悪化なし |
| **完走率** | 全 run が `max_tool_rounds` 未満で終わってる |
| **first_byte_missing_count** | 増えてない |

「平均だけ改善で p95 が悪化」は LLM のブレで見せかけの改善になりうるので採用しない。

## 採用ベンチ一覧

| Bench | 種別 | 期待 rounds | 期待 tool_result_total | 狙い |
|---|---|---|---|---|
| 1: Shallow | Read-only | 4-6 | ~5KB | 基本ツール選択 (`semantic_search` → `read_file`) |
| 2: Medium | Read-only | 8-12 | ~30KB | 機能横断調査 (auto-retry の流れ) |
| 3: Path-trace | Read-only | 10-15 | ~40-60KB | 特定経路追跡 (preassembly 経路の関数連鎖) |

`Bench 3` は「ChatService.swift 全体読み込み」型ではなく、特定経路追跡型に絞ってある (全読みは round 数が run 毎にブレやすく、Before/After 比較に向かないため)。

## どの Bench をやるか

| 状況 | 推奨セット | 所要時間 |
|---|---|---|
| 手早く効果確認 | Bench 2 のみ × 3 回 | 10〜30 分 |
| PR レビュー前 | Bench 1 + 2 × 3 回ずつ | 30〜60 分 |
| 本格 Before/After | Bench 1 + 2 + 3 × 5 回ずつ | 2〜3 時間 |

cold round 1 のスパイクが median を支配するので、warmup を確実にやってから 5 回回すのが基本。サンプルが少ないと p95 がほぼ max と一致する点に注意（n が小さいときの性質）。

## 注意事項

- ベンチ中は他アプリ負荷を下げる（特に GPU を使うもの）
- 異なる PC では絶対値ではなく **改善率（%）で比較** する（モデル / GPU / 量子化の違いで TTFT が線形にスケールする）
- `cat ~/.local-agent-base/logs/agent.jsonl | tail -300 > /tmp/last-bench.jsonl` でスナップショットを残しておくと後で再解析できる

## トラブルシューティング

### `bench_slug` を設定したのに JSONL に乗らない

- `settings.yaml` の **YAML 構文エラー**（インデント / クォート漏れ）の可能性。`yq eval . ~/.local-agent-base/config/settings.yaml` で構文チェックできる
- `AgentMetricsLogger` の reload は parse エラー時に黙って no-op になる仕様なので、不正な YAML だと反映されない（次の正常な書き込みで復活）
- 反映タイミングは「次の `logStreamRound` 実行時」(= ストリーム完了直後の JSONL 書き出し時点)。`settings.yaml` を書き換えた時点でストリーム中のラウンドがあれば、そのラウンド自身の `bench_slug` には反映される (round 開始時ではなく終了時に読まれるため)

### `analyze.sh` が runs=0 で終わる

- `bench_slug` が JSONL に出てない可能性大（上記トラブルシューティング参照）
- `jq -c 'select(.kind == "stream_round" and (.bench_slug // null) != null) | .bench_slug' ~/.local-agent-base/logs/agent.jsonl | sort -u` で実際の slug を確認

### p95 が median より小さい

これは過去のバグだが修正済み（コミット `4052ad3`）。古いビルドで実行してると再発する可能性あり。最新の `analyze.sh` を使うこと。
