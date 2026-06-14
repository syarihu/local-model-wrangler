# local-model-wrangler benchmarks

`local-model-wrangler` 自体に対する固定プロンプトのベンチマーク集。実プロジェクトの実装タスクで計測すると改善が組み込まれた瞬間に再現性を失うので、本リポジトリ自身を対象にした read-only タスクで Before/After 比較するためのもの。

## ファイル構成

| | 中身 |
|---|---|
| `prompts.md` | Bench 1〜3 のコピペ用プロンプト本体 |
| `analyze.sh` | 直近 N run の TTFT 分布 / 累積バイト / スパイク数を出すヘルパー |
| `baselines/` | 参照用ベースライン (モデル / ハード固定で取った Before 値) |

## ベースラインの参照方法

`baselines/` 配下に「コミット A 時点 / モデル X / ハード Y」で取った既知のレポートを置いてある。最適化前後の比較で使う:

1. 比較したい状態 (= 自分の作業ブランチ) で同じ slug を `n=5` 程度回す
   - アプリ内なら「ベンチ」ボタン → ダイアログ → 開始。結果は `~/.local-model-wrangler/logs/bench-results-<slug>-<timestamp>.txt` に保存される
   - CLI 派は本 README の「計測手順」を踏んで `./bench/analyze.sh <slug>` を叩く
2. baseline ファイルの「aggregate across runs」セクションと、自分の集計の同セクションを並べて見る
3. **絶対値ではなく改善率 (%) で比較する**。baseline と異なるハード / 量子化で取ると `median TTFT` の絶対 ms はほぼ別物になるので、`(baseline - new) / baseline * 100` を採用基準にする
4. baseline ファイル冒頭のヘッダ (モデル名 / ハード / コミット) を必ず確認してから比較する。違うハードなら自分のハードで baseline を取り直すのが本筋

新しい baseline を残すときは `baselines/<slug>-baseline.txt` (or `<slug>-<short-hash>.txt`) という名前で、ヘッダに最低限「コミット short hash / モデル名 / ハード」を 1-3 行付ける。

## 計測手順

### 1. 事前準備

- llama-server を**新規起動**（KV cache を完全クリア）
- `local-model-wrangler` を exploration target に追加 / 選択
- `~/.local-model-wrangler/config/settings.yaml` の `bench_slug` は **空のまま** にしておく（warmup を計測対象から外すため）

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
yq -i '.bench_slug = "bench-shallow"' ~/.local-model-wrangler/config/settings.yaml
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
yq -i '.bench_slug = ""' ~/.local-model-wrangler/config/settings.yaml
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

Before/After の採用基準は **core metrics と pathology metrics を分けて両方とも改善 / 悪化なし** が条件:

#### Core metrics (中央寄りの典型値)

| 指標 | 採用条件 |
|---|---|
| **median TTFT (p50)** | 改善 |
| **p95 TTFT** | 悪化なし |
| **avg rounds/run** | 大きな増加なし (= 探索が肥大化してない) |

#### Pathology metrics (発生率・分布)

| 指標 | 採用条件 |
|---|---|
| **spike>30s rate** (round 単位の発生率) | 増えてない |
| **empty-response rate** (run 単位の発生率) | 増えてない |
| **rounds 分布 (min..max)** | 大幅な広がりなし |

「median 改善で p95 悪化」「median 改善だが暴走 run 出現率増」は LLM のブレで見せかけの改善になりうるので採用しない。**外れ値 (138s スパイク等) は集計から除外せず、発生率で追う**のが原則。これは「pathology こそ最適化対象」だから。

## 採用ベンチ一覧

| Bench | slug | 役割 | 期待 rounds | 主 KPI? |
|---|---|---|---|---|
| 1a: Shallow-fixed | `bench-shallow-fixed` | 再現性 / smoke / pinned-path TTFT | 2 (固定) | ❌ smoke |
| 1b: Shallow-explore | `bench-shallow-explore` | **探索行動の pathology 検知** (暴走発生率) | 2-6 (バラつく前提) | ❌ pathology |
| 2: Medium | `bench-medium` | 機能横断調査・累積中規模 | 8-12 | **✅ 主 KPI** |
| 3: Path-trace | `bench-path-trace` | 特定経路追跡・累積大規模 | 10-15 | **✅ 主 KPI** |
| 4: Parallel-read | `bench-parallel-read` | `roundReadResultBudget` 検証 (1 ラウンド並列 read のスパイク) | 1-2 | ❌ targeted |

### Shallow を 2 種類に分けた理由

実機計測で `bench-shallow` の run 間バラつきが極端 (run 毎の median が 23s〜138s に散らばる) で、性能改善の Before/After 比較には不向きと判明した。原因は LLM の探索方針の揺れ (= ファイル名を伏せると semantic_search を回しすぎたり全文 read_file したりが run 毎に変わる) で、これは「最適化の効果」より「探索の運」を測ってる状態だった。

そこで:
- **`bench-shallow-fixed`**: ファイルパス明示 → 必ず `read_file` 1 回 → 答え、で **2-round に確定**。再現性は最高だが探索行動は測れない。「最適化前後で pinned-path TTFT が改善したか」の smoke test 用
- **`bench-shallow-explore`**: 旧 `bench-shallow` (ファイルパス不明示)。探索の暴走発生率や empty-response 発生率を観測する **pathology 検知用**。median を Before/After で比較するのではなく、`spike rate` と `empty rate` を比較する

主 KPI の数値比較は **medium / path-trace** で取る。

## どの Bench をやるか

| 状況 | 推奨セット | 所要時間 |
|---|---|---|
| 手早く効果確認 | `medium` のみ × 3 回 | 10〜30 分 |
| smoke + 主 KPI | `shallow-fixed` × 3 + `medium` × 5 | 30〜60 分 |
| 本格 Before/After | `shallow-fixed` × 3 + `medium` × 5 + `path-trace` × 5 | 2〜3 時間 |
| pathology 観察 | `shallow-explore` × 5-10 | 30〜60 分 |

cold round 1 のスパイクが median を支配するので、warmup を確実にやってから回すのが基本。サンプルが少ないと p95 がほぼ max と一致する点に注意（n が小さいときの性質）。

## 注意事項

- ベンチ中は他アプリ負荷を下げる（特に GPU を使うもの）
- 異なる PC では絶対値ではなく **改善率（%）で比較** する（モデル / GPU / 量子化の違いで TTFT が線形にスケールする）
- `cat ~/.local-model-wrangler/logs/agent.jsonl | tail -300 > /tmp/last-bench.jsonl` でスナップショットを残しておくと後で再解析できる

## トラブルシューティング

### `bench_slug` を設定したのに JSONL に乗らない

- `settings.yaml` の **YAML 構文エラー**（インデント / クォート漏れ）の可能性。`yq eval . ~/.local-model-wrangler/config/settings.yaml` で構文チェックできる
- `AgentMetricsLogger` の reload は parse エラー時に黙って no-op になる仕様なので、不正な YAML だと反映されない（次の正常な書き込みで復活）
- 反映タイミングは「次の `logStreamRound` 実行時」(= ストリーム完了直後の JSONL 書き出し時点)。`settings.yaml` を書き換えた時点でストリーム中のラウンドがあれば、そのラウンド自身の `bench_slug` には反映される (round 開始時ではなく終了時に読まれるため)

### `analyze.sh` が runs=0 で終わる

- `bench_slug` が JSONL に出てない可能性大（上記トラブルシューティング参照）
- `jq -c 'select(.kind == "stream_round" and (.bench_slug // null) != null) | .bench_slug' ~/.local-model-wrangler/logs/agent.jsonl | sort -u` で実際の slug を確認

### p95 が median より小さい

これは過去のバグだが修正済み（コミット `4052ad3`）。古いビルドで実行してると再発する可能性あり。最新の `analyze.sh` を使うこと。
