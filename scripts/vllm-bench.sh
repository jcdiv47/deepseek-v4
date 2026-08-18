#!/usr/bin/env bash
/root/deepseek-v4/.venv/bin/vllm bench serve \
  --model deepseek-ai/DeepSeek-V4-Flash-0731 \
  --host localhost \
  --port 8000 \
  --dataset-name random \
  --random-input-len 256 \
  --random-output-len 256 \
  --num-prompts 10 \
  --max-concurrency 2
