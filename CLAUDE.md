# Performance review guidelines

ローカル LLM (qwen3-27B 等) で動かす都合上、**プロンプトキャッシュを壊さない**ことが体感速度に直結する。コード変更時とレビュー時に必ず以下の観点を確認する。

## KV cache 破壊を避ける

llama.cpp の prompt cache は **送信プロンプトの先頭からの prefix 一致** が継続する限り再利用される。`messages` 配列の **中盤を書き換えるとそれ以降の全 token が再評価**になり、長セッションで秒単位のスパイクを生む（実測 200s 級）。

### 禁止: 中盤メッセージの content / tool_calls を後付けで変える

- 一度ストリームを終えた `ChatMessage.content` や `toolCalls` を後から書き換えない（既に `assistantMessage.toolCalls = calls` のような後付けが必要な場合は、その変更が確定した後で次ラウンドの送信が始まることを保証する）
- `session.messages` の中盤に system message を `insert(at: index)` するパターンは避ける。必要な情報は **直近 user message の `payloadContentOverride` に prepend** する（`applyPreassemblyToLastUser` のパターン）
- 過去ターンの user message の content / override を書き換えない（preassembly は発生 turn にバインドして以後不変）

### 禁止: payload bytes を不安定にする操作

- `JSONSerialization.data(withJSONObject:)` を**素で呼ばない**。必ず `options: [.sortedKeys]` を付ける（dict キー順が実装依存で揺れる）
- 配列の順序を rebuild するソートをかけない（メッセージは時系列で一意）

### 禁止: 空メッセージで token 列を壊す

- `content trimmed が空 + toolCalls 無し` の assistant message は `buildPayloadMessages` で **必ず除外**する（既に実装済み、削るな）
- Qwen3 系チャットテンプレートは空 assistant を `<|im_start|>assistant<|im_end|>` 相当の特殊 token 列にしてしまい、後続 token が全シフトする

## tool result の累積を抑える

長セッションで `tool_result_bytes_total` が 80KB を超えると attention の物理コストで TTFT が 50s を超える。一発の対策はないが、累積を緩める習慣:

- **新しいツールを足すとき**: 出力サイズの上限を必ず付ける。`maxResultChars` (現在 16KB) を超える長さを返さない
- **read_file 系**: `offset` / `limit` で部分読みできるようにする (既に対応)。description で「`offset` / `limit` を使わない全文読みは長セッションで prompt 膨張の最大要因」と明示しておくこと
- **`semantic_search.k` / `grep.max_matches` の default** は控えめ (5 / 25)。ツール側で大きくしたい時は LLM が明示的に呼べるようにし、default は変えない

## 計測してから判断する

「直感で速くなりそう」は当てにならない。**`bench/` で Before/After を取る**:

```bash
# 1. settings.yaml の bench_slug を空にして warmup 実行
# 2. yq -i '.bench_slug = "bench-medium"' でタグ付け (アプリ再起動不要)
# 3. 同一プロンプトを n=3-5 回流す
# 4. ./bench/analyze.sh bench-medium で集計
```

- 採用基準: **median 改善 + p95 悪化なし + 完走率維持**
- 平均だけ改善で p95 悪化は LLM のブレで見せかけの改善になりがち
- 異なる PC では絶対値ではなく**改善率 (%)** で比較

## 観測ハーネス

- **`stream_round` JSONL** (`~/.local-model-wrangler/logs/agent.jsonl`): per-round の `prompt_bytes` / `first_byte_ms` / `tool_result_bytes_total` / `payload_hash` / `payload_messages[]` (per-message hash) / `nudge_present`
- **per-message hash の diff** で「どのメッセージで cache prefix が壊れたか」即座に切り分けできる
- **`llama-server.log`** (`~/.local-model-wrangler/logs/llama-server.log`): server 側 `n_past` / `restored context checkpoint` で cache hit 状況確認

## レビュー時の確認チェックリスト

新しい変更が以下に該当しないか確認:

- [ ] 既存 `ChatMessage` の `content` / `toolCalls` を「ストリーム完了後に」変更してないか
- [ ] `session.messages` の中盤に新しい message を `insert(at:)` してないか (末尾 append は OK)
- [ ] `JSONSerialization.data(...)` で `.sortedKeys` を忘れてないか
- [ ] 新規 tool の出力サイズを `maxResultChars` で抑えてあるか
- [ ] `payloadContentOverride` を `last(where: .user)` 以外の user msg に適用してないか
- [ ] パフォーマンス目的の最適化なら、`bench/` で数値を取って PR コメントに貼ってあるか

迷ったら `git log --grep="cache\|preassembly"` で過去の関連コミット (例: ceca3f4, e503fc9, 92f1f27) を読む。
@.knowledge/lk-instructions.md
