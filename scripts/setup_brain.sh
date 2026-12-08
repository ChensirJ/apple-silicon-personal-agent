#!/usr/bin/env bash
set -euo pipefail

PROJECT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
VENV_DIR="$PROJECT_DIR/.venv"

echo "[Setup] 在 $VENV_DIR 创建 Python 虚拟环境..."
python3 -m venv "$VENV_DIR"
source "$VENV_DIR/bin/activate"

echo "[Setup] 升级 pip 并安装 Apple MLX 大模型推理引擎 (mlx-lm)..."
pip install --upgrade pip
pip install mlx-lm

echo ""
echo "[Setup] 安装完成！启动 GPU 潮汐大脑服务："
echo "  source $VENV_DIR/bin/activate"
echo "  python3 $PROJECT_DIR/brain/mlx_brain_server.py --model mlx-community/Qwen2.5-7B-Instruct-4bit --idle-unload 60"
echo ""
echo "[Optional] 如需转换 BGE-small-zh 至 Core ML (ANE)："
echo "  pip install coremltools torch transformers"
echo "  python3 $PROJECT_DIR/scripts/convert_embedding_coreml.py"
