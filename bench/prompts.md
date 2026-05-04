# Benchmark prompts

各 Bench のコピペ用プロンプト。実行手順は `README.md` 参照。

事前に `~/.local-agent-base/config/settings.yaml` で `bench_slug:` を該当 Bench のキーに合わせること:
- `bench-shallow`
- `bench-medium`
- `bench-path-trace`

---

## Bench 1: Shallow (`bench_slug: bench-shallow`)

期待 rounds: 4-6 / 期待 tool_result_total: ~5KB
狙い: 基本ツール選択 (`semantic_search` → `read_file`) のベースライン

```
local-agent-base の AgentMetricsLogger.logTurnSummary 関数が JSONL に出すフィールドを、コードを参照して教えて。

- 必須フィールド一覧
- 条件付きフィールド (set されないことがあるもの) の判別条件
- 出力先ファイルパス

回答は箇条書きで簡潔に。コード変更は不要。
```

---

## Bench 2: Medium (`bench_slug: bench-medium`)

期待 rounds: 8-12 / 期待 tool_result_total: ~30KB
狙い: 機能横断の調査タスクで、累積 tool result が中規模に育つ流れの典型例。

```
local-agent-base で empty_response auto-retry がどう動くか、関連コードを引用しながら時系列で説明して:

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
狙い: 「特定経路を端から端まで追跡」型の調査。`ChatService.swift` 全読みより再現性が高い (codex 助言)。preassembly が組み立たれてから llama-server に乗るまでを追わせる。

```
local-agent-base で preassembly テキストが「組み立てられて」「LLM に送られる」までの経路を、関数呼び出しチェーンで順を追って説明して。

開始点: GlobalContextIndexService と SemanticIndexService から関連チャンクを引いてくる箇所
終着点: streamOnce が body の messages として llama-server に POST する箇所

各ステップで:
- どの関数 / メソッドが呼ばれるか (シグネチャ込み)
- どのデータ構造を経由するか (PreassemblyResult / ChatMessage.payloadContentOverride 等)
- ターンを跨いで残る部分・破棄される部分の境界

を簡潔に列挙する。最後に「なぜ payloadContentOverride という形式に落ち着いたか」(KV cache prefix 保護) を 2-3 行で総括。回答全体で 1500 文字以内。コード変更は不要。
```

---

## ヒント: bench_slug 切り替えを楽にする

`yq` 系ツールを入れてれば 1 行で切り替えできる:

```bash
# fish / bash:
yq -i '.bench_slug = "bench-shallow"' ~/.local-agent-base/config/settings.yaml
# 計測終了後:
yq -i '.bench_slug = ""' ~/.local-agent-base/config/settings.yaml
```

設定ファイルを変えたらアプリ再起動。
