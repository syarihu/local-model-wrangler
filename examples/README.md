# Example model definitions

[English](README.md) | 日本語

Sample definitions for `~/.local-model-wrangler/config/models.yaml` (see "Config files" in [README.md](../README.md)).
The first two entries run the same model (Qwen3.6-27B) on two backends so you can
compare the settings; the last is an MoE model that runs faster.

## Included models

### `qwen3_6_27b_mtp` — llama.cpp backend (GGUF)

Qwen3.6-27B served through llama.cpp, the default backend. A typical GGUF setup:
context size, GPU layers (`ngl`), KV cache type (`ctk` / `ctv`), samplers, and MTP
speculative decoding via `spec_draft_n_max`. `max_tokens` caps the generation
length to prevent runaway output.

### `qwen3_6_27b_mlx` — MLX backend

The same model served through `mlx_lm.server`. The minimal set of fields the MLX
backend needs (`backend: mlx`, `model_path`, samplers), plus `chat_template_args`
to turn Qwen's thinking mode off.

### `qwen3_6_mtp` — llama.cpp backend (GGUF), MoE

Qwen3.6-35B-A3B, a Mixture-of-Experts model (35B total parameters, only 3B active
per token). With far fewer active parameters it generates noticeably faster than
the dense 27B while keeping a large total capacity — about 60 token/s on a Mac
Studio M1 Ultra 128GB. Same llama.cpp settings as the 27B entry, with MoE-tuned
samplers (`min_p` / `repeat_penalty`).
