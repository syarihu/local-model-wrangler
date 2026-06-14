# Benchmark prompts

各 Bench のコピペ用プロンプト。実行手順は `README.md` 参照。

ウォームアップが終わったら `~/.local-model-wrangler/config/settings.yaml` の `bench_slug` を該当 Bench のキーに合わせること（**アプリ再起動不要、ホットリロード対応**）:

| slug | 役割 |
|---|---|
| `bench-shallow-fixed` | 再現性 bench (smoke / pathology 検知用)。path 明示で 2-round に固定 |
| `bench-shallow-explore` | 探索行動 bench (LLM の暴走しやすさを観測)。path 不明示の曖昧型 |
| `bench-medium` | 主 KPI 用、機能横断調査 |
| `bench-path-trace` | 主 KPI 用、特定経路追跡 |
| `bench-parallel-read` | `roundReadResultBudget` 検証用。大ファイル複数を 1 ラウンドで並列 read させ、ラウンド合計 read バジェットの発火を観測 |

```bash
yq -i '.bench_slug = "bench-medium"' ~/.local-model-wrangler/config/settings.yaml
```

計測終了後は空に戻す:
```bash
yq -i '.bench_slug = ""' ~/.local-model-wrangler/config/settings.yaml
```

---

## Bench 1a: Shallow-fixed (`bench_slug: bench-shallow-fixed`)

期待 rounds: 2 / 期待 tool_result_total: ~3KB
狙い: 再現性最優先。path 明示で `read_file` 1 回 → 答え、で **2-round に確定**する。run 間ばらつき最小限の「smoke test」用。最適化の Before/After 比較で「pinned-path TTFT」を測るのに使う。

```
local-model-wrangler/Services/AgentMetricsLogger.swift の logTurnSummary 関数を読んで、JSONL に出してるフィールドを箇条書きで列挙して。コード変更不要。簡潔に、追加の探索は不要。
```

## Bench 1b: Shallow-explore (`bench_slug: bench-shallow-explore`)

期待 rounds: 2-6 (バラつく) / 期待 tool_result_total: 5-60KB (バラつく)
狙い: **探索行動の幅を測る pathology bench**。ファイル名を伏せて semantic_search → read_file の探索パスを通させる。run 間バラつきが大きいのは仕様で、暴走 (138s 級スパイク) の発生率を観測する用途。**主 KPI には使わない。**

```
local-model-wrangler の AgentMetricsLogger.logTurnSummary 関数が JSONL に出すフィールドを、コードを参照して教えて。

- 必須フィールド一覧
- 条件付きフィールド (set されないことがあるもの) の判別条件
- 出力先ファイルパス

回答は箇条書きで簡潔に。コード変更は不要。
```

---

## Bench 2: Medium (`bench_slug: bench-medium`)

期待 rounds: 8-12 / 期待 tool_result_total: ~30KB
狙い: **主 KPI**。機能横断の調査タスクで、累積 tool result が中規模に育つ流れの典型例。

```
local-model-wrangler で empty_response auto-retry がどう動くか、関連コードを引用しながら時系列で説明して:

1. 検出条件 (どのフィールドを見て「空応答」と判定するか)
2. nudge メッセージの生成 (system role / transportRoleOverride の役割)
3. nudge 削除のタイミング
4. autoRetryEvents の生成 〜 turn_summary 連携
5. retry exhausted 後の挙動

section 分けして 800 文字以内。コード変更は不要。
```

---

## Bench 3: Path-trace (`bench_slug: bench-path-trace`)

期待 rounds: 10-15 / 期待 tool_result_total: ~40-60KB
狙い: **主 KPI**。「特定経路を端から端まで追跡」型の調査。`ChatService.swift` 全読みより再現性が高い。preassembly が組み立たれてから llama-server に乗るまでを追わせる。

```
local-model-wrangler で preassembly テキストが「組み立てられて」「LLM に送られる」までの経路を、関数呼び出しチェーンで順を追って説明して。

開始点: GlobalContextIndexService と SemanticIndexService から関連チャンクを引いてくる箇所
終着点: streamOnce が body の messages として llama-server に POST する箇所

各ステップで:
- どの関数 / メソッドが呼ばれるか (シグネチャ込み)
- どのデータ構造を経由するか (PreassemblyResult / ChatMessage.payloadContentOverride 等)
- ターンを跨いで残る部分・破棄される部分の境界

を簡潔に列挙する。最後に「なぜ payloadContentOverride という形式に落ち着いたか」(KV cache prefix 保護) を 2-3 行で総括。回答全体で 1500 文字以内。コード変更は不要。
```

---

## Bench 4: Parallel-read (`bench_slug: bench-parallel-read`)

期待 rounds: 1-2
狙い: **`roundReadResultBudget` (ラウンド単位 read_file バジェット) の検証用**。大きめファイルを複数、パス明示で「まとめて読んで」と指示し、**1 ラウンドに `read_file` が複数並ぶ**状況を作る。指定 4 ファイルは個別 16KB cap でも合計が 24KB を大きく超えるので、バジェットが発火して 1 ラウンドの read 合計が抑えられるはず。

検証の見方 (`agent.jsonl` / `./bench/analyze.sh bench-parallel-read`):
- まず「1 ラウンドに `read_file` が 2 本以上」起きているか。`tool_call` イベントを turn/round で数える (起きなければバジェットは発火しようがない＝この合成プロンプトの前提が崩れている)
- **発火確認は `stream_round` の `payload_messages[]` の tool メッセージ byte と `tool_result_bytes_total` で見る** (= トリム後の実値)。`tool_call.output_bytes` はバジェット適用**前**のフルサイズが記録されるので cap 確認には使わない
- 発火後: `max TTFT` / `spike>30s` が Before(バジェット無し) より低いか、`final_prompt` / `final_tool`(=`tool_result_bytes_total`) が膨らみすぎていないか

```
次の 4 ファイルをまとめて読んで、それぞれが何を担当しているかを 1 ファイル 1 行で要約して。探索や grep は不要、指定の 4 ファイルだけを読めばよい。

- local-model-wrangler/Services/AgentMetricsLogger.swift
- local-model-wrangler/Services/BuiltinToolProvider.swift
- local-model-wrangler/Services/BuiltinWebFetchTool.swift
- local-model-wrangler/Services/CLISessionForwarder.swift

回答は 4 行の箇条書きだけ。コード変更は不要。
```

---

## ヒント

- `yq` を使うと 1 行で切り替えできる:
  ```bash
  yq -i '.bench_slug = "bench-medium"' ~/.local-model-wrangler/config/settings.yaml
  ```
- **アプリ再起動は不要**。`AgentMetricsLogger.logStreamRound` が JSONL 書き出し直前に `settings.yaml` を再読込して反映する。次のストリーム完了時から JSONL の `bench_slug` フィールドが切り替わる。
- llama-server の KV cache はアプリと同居なので、再起動すると warmup の cache が消える。**bench_slug ホットリロードはこのために設計された**。
