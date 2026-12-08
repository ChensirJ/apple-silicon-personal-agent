#!/usr/bin/env python3
"""
将 BGE-small-zh-v1.5 转换为 Apple Neural Engine (ANE) 静态 Shape + FP16/INT8 量化 Core ML 包
输出路径默认直接写入应用数据目录，Swift 端启动时自动识别并优先走 ANE 硬件推理。
"""

import argparse
from pathlib import Path
import torch
import coremltools as ct
from transformers import AutoModel, AutoTokenizer


class MeanPoolingWrapper(torch.nn.Module):
    def __init__(self, encoder):
        super().__init__()
        self.encoder = encoder

    def forward(self, input_ids, attention_mask):
        outputs = self.encoder(input_ids=input_ids, attention_mask=attention_mask)
        token_embeddings = outputs.last_hidden_state
        mask_expanded = attention_mask.unsqueeze(-1).expand(token_embeddings.size()).float()
        sum_embeddings = torch.sum(token_embeddings * mask_expanded, dim=1)
        sum_mask = torch.clamp(mask_expanded.sum(dim=1), min=1e-9)
        pooled = sum_embeddings / sum_mask
        return torch.nn.functional.normalize(pooled, p=2, dim=1)


def main():
    parser = argparse.ArgumentParser(description="Export static-shape ANE CoreML embedding model")
    parser.add_argument("--model", default="BAAI/bge-small-zh-v1.5")
    parser.add_argument("--seq-len", type=int, default=128, help="静态序列长度（16/32 倍数对齐 ANE）")
    parser.add_argument(
        "--output",
        default=str(Path.home() / "Library/Application Support/AppleSiliconPersonalAgent/models/bge_small_zh_ane.mlpackage"),
    )
    args = parser.parse_args()

    print(f"[ANE Export] 加载模型: {args.model}")
    tokenizer = AutoTokenizer.from_pretrained(args.model)
    base_model = AutoModel.from_pretrained(args.model)
    base_model.eval()

    wrapper = MeanPoolingWrapper(base_model).eval()
    dummy_ids = torch.ones((1, args.seq_len), dtype=torch.int32)
    dummy_mask = torch.ones((1, args.seq_len), dtype=torch.int32)

    print("[ANE Export] Tracing 静态计算图...")
    traced = torch.jit.trace(wrapper, (dummy_ids, dummy_mask))

    print("[ANE Export] 转换为 Core ML (MLProgram, FP16, ANE 对齐)...")
    mlmodel = ct.convert(
        traced,
        convert_to="mlprogram",
        compute_precision=ct.precision.FLOAT16,
        compute_units=ct.ComputeUnit.CPU_AND_NE,
        minimum_deployment_target=ct.target.macOS14,
        inputs=[
            ct.TensorType(name="input_ids", shape=(1, args.seq_len), dtype=int),
            ct.TensorType(name="attention_mask", shape=(1, args.seq_len), dtype=int),
        ],
    )

    out_path = Path(args.output)
    out_path.parent.mkdir(parents=True, exist_ok=True)
    mlmodel.save(str(out_path))
    print(f"[ANE Export] 导出成功: {out_path}")


if __name__ == "__main__":
    main()
