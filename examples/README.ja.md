# モデル定義のサンプル

English | [日本語](README.ja.md)

`~/.local-model-wrangler/config/models.yaml`（[README.ja.md](../README.ja.md) の「設定ファイル」を参照）用のサンプル定義。
最初の 2 つは同じモデル (Qwen3.6-27B) を 2 つのバックエンドで動かす例で、設定の違いを見比べられる。
最後の 1 つはより高速に動く MoE モデル。

## 含まれているモデル

### `qwen3_6_27b_mtp` — llama.cpp バックエンド (GGUF)

デフォルトバックエンドである llama.cpp で Qwen3.6-27B を動かす例。
コンテキストサイズ・GPU レイヤー数 (`ngl`)・KV キャッシュの型 (`ctk` / `ctv`)・
各 sampler に加えて、`spec_draft_n_max` による MTP speculative decoding を設定した
典型的な GGUF の構成になっている。`max_tokens` は生成長の上限で、出力の暴走を防ぐ。

### `qwen3_6_27b_mlx` — MLX バックエンド

同じモデルを `mlx_lm.server` 経由で動かす例。
MLX バックエンドに必要な最小限のフィールド (`backend: mlx`・`model_path`・各 sampler) に加えて、
Qwen の thinking モードをオフにする `chat_template_args` を指定している。

### `qwen3_6_mtp` — llama.cpp バックエンド (GGUF)、MoE

Qwen3.6-35B-A3B は Mixture-of-Experts モデル（総パラメータ 35B・トークンごとの active は 3B のみ）。
active パラメータが少ないぶん、dense な 27B より体感で速く生成しつつ、総容量は大きく保てる。
Mac Studio M1 Ultra 128GB で 60 token/s くらい出る。
llama.cpp の設定は 27B のエントリとほぼ同じで、MoE 向けに調整した sampler (`min_p` / `repeat_penalty`) を使っている。
