#!/usr/bin/env python3
"""
Apple Silicon GPU 大脑潮汐推理服务 (Tidal MLX Brain Server)
-----------------------------------------------------------
专为 16GB 统一内存 + 无风扇散热的 MacBook Air (M5) 设计：
- 启动时占用极低内存（< 50MB），不预加载大模型
- 收到 /v1/model/load 或 /v1/chat/completions 时，按需加载 4-bit MLX 模型（默认 Qwen2.5-7B-Instruct-4bit）
- 空闲超过 --idle-unload 秒后，自动释放模型并调用 mx.clear_cache() 归还 ~5GB 统一内存
"""

import argparse
import gc
import json
import sys
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from typing import Optional

try:
    import mlx.core as mx
    from mlx_lm import generate, load, stream_generate
    MLX_AVAILABLE = True
except ImportError:
    MLX_AVAILABLE = False


def safe_log(msg: str):
    try:
        sys.stdout.write(msg + "\n")
        sys.stdout.flush()
    except OSError:
        pass


class ReusableThreadingHTTPServer(ThreadingHTTPServer):
    allow_reuse_address = True
    daemon_threads = True


class TidalModelManager:
    def __init__(self, default_model: str, idle_unload_seconds: float = 60.0):
        self.default_model = default_model
        self.idle_unload_seconds = idle_unload_seconds
        self.lock = threading.RLock()
        self.model = None
        self.tokenizer = None
        self.current_model_id: Optional[str] = None
        self.last_used_at: float = 0.0
        self.is_loading: bool = False

        self._watcher = threading.Thread(target=self._idle_watch_loop, daemon=True)
        self._watcher.start()

    def _idle_watch_loop(self):
        while True:
            time.sleep(5.0)
            if self.lock.acquire(blocking=False):
                try:
                    if self.model is not None and (time.time() - self.last_used_at) > self.idle_unload_seconds:
                        safe_log(f"[TidalBrain] 空闲超过 {self.idle_unload_seconds}s，自动卸载模型释放统一内存...")
                        self.unload()
                finally:
                    self.lock.release()

    def status(self) -> dict:
        # 不抢占模型加载/推理锁，确保 /health 永远毫秒级返回
        return {
            "mlx_available": MLX_AVAILABLE,
            "loaded": self.model is not None,
            "loading": self.is_loading,
            "model": self.current_model_id or self.default_model,
            "idle_unload_seconds": self.idle_unload_seconds,
        }

    def load_model(self, model_id: Optional[str] = None):
        target = model_id or self.default_model
        local_candidate = Path(__file__).resolve().parent.parent / "models" / target.split("/")[-1]
        if local_candidate.is_dir():
            target = str(local_candidate)
        with self.lock:
            if not MLX_AVAILABLE:
                raise RuntimeError("未安装 mlx-lm，请先运行 ./scripts/setup_brain.sh")
            if self.model is not None and self.current_model_id == target:
                self.last_used_at = time.time()
                return
            if self.model is not None:
                self.unload()
            self.is_loading = True
            try:
                t0 = time.time()
                safe_log(f"[TidalBrain] 正在按需加载 4-bit 模型到统一内存: {target}")
                self.model, self.tokenizer = load(target)
                self.current_model_id = target
                self.last_used_at = time.time()
                safe_log(f"[TidalBrain] 模型加载完成，耗时 {time.time() - t0:.2f}s")
            finally:
                self.is_loading = False

    def unload(self):
        with self.lock:
            if self.model is None:
                return
            self.model = None
            self.tokenizer = None
            self.current_model_id = None
            gc.collect()
            if MLX_AVAILABLE:
                mx.clear_cache()
            safe_log("[TidalBrain] 模型已卸载，Metal 统一内存缓存已清空。")

    def _format_prompt(self, messages: list) -> str:
        if hasattr(self.tokenizer, "apply_chat_template"):
            return self.tokenizer.apply_chat_template(
                messages, tokenize=False, add_generation_prompt=True
            )
        return "\n".join(f"{m.get('role', 'user')}: {m.get('content', '')}" for m in messages) + "\nassistant:"

    def chat(self, messages: list, model_id: Optional[str] = None, max_tokens: int = 512) -> str:
        with self.lock:
            self.load_model(model_id)
            self.last_used_at = time.time()
            prompt = self._format_prompt(messages)
            output = generate(
                self.model,
                self.tokenizer,
                prompt=prompt,
                max_tokens=max_tokens,
                verbose=False,
            )
            self.last_used_at = time.time()
            return output

    def stream_chat(self, messages: list, model_id: Optional[str] = None, max_tokens: int = 512):
        with self.lock:
            self.load_model(model_id)
            self.last_used_at = time.time()
            prompt = self._format_prompt(messages)
            for response in stream_generate(
                self.model,
                self.tokenizer,
                prompt=prompt,
                max_tokens=max_tokens,
            ):
                piece = getattr(response, "text", str(response))
                if piece:
                    yield piece
            self.last_used_at = time.time()


def make_handler(manager: TidalModelManager):
    class Handler(BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"

        def _send_json(self, code: int, payload: dict):
            data = json.dumps(payload, ensure_ascii=False).encode("utf-8")
            try:
                self.send_response(code)
                self.send_header("Content-Type", "application/json; charset=utf-8")
                self.send_header("Content-Length", str(len(data)))
                self.send_header("Connection", "close")
                self.end_headers()
                self.wfile.write(data)
            except (BrokenPipeError, ConnectionResetError):
                pass

        def _read_json(self) -> dict:
            length = int(self.headers.get("Content-Length", "0"))
            if length <= 0:
                return {}
            raw = self.rfile.read(length)
            return json.loads(raw.decode("utf-8"))

        def do_GET(self):
            if self.path == "/health":
                self._send_json(200, manager.status())
            else:
                self._send_json(404, {"error": "Not Found"})

        def do_POST(self):
            try:
                body = self._read_json()
                if self.path == "/v1/model/load":
                    manager.load_model(body.get("model"))
                    self._send_json(200, manager.status())
                elif self.path == "/v1/model/unload":
                    manager.unload()
                    self._send_json(200, manager.status())
                elif self.path == "/v1/chat/completions":
                    messages = body.get("messages", [])
                    model_id = body.get("model")
                    max_tokens = int(body.get("max_tokens", 512))
                    stream = bool(body.get("stream", False))
                    if stream:
                        self.send_response(200)
                        self.send_header("Content-Type", "text/event-stream; charset=utf-8")
                        self.send_header("Cache-Control", "no-cache")
                        self.send_header("Connection", "close")
                        self.end_headers()
                        try:
                            for piece in manager.stream_chat(messages=messages, model_id=model_id, max_tokens=max_tokens):
                                chunk = {
                                    "id": f"chatcmpl-{int(time.time())}",
                                    "object": "chat.completion.chunk",
                                    "model": manager.current_model_id,
                                    "choices": [{"index": 0, "delta": {"content": piece}, "finish_reason": None}],
                                }
                                line = f"data: {json.dumps(chunk, ensure_ascii=False)}\n\n".encode("utf-8")
                                self.wfile.write(line)
                                self.wfile.flush()
                            self.wfile.write(b"data: [DONE]\n\n")
                            self.wfile.flush()
                        except (BrokenPipeError, ConnectionResetError):
                            pass
                    else:
                        reply = manager.chat(messages=messages, model_id=model_id, max_tokens=max_tokens)
                        self._send_json(200, {
                            "id": f"chatcmpl-{int(time.time())}",
                            "object": "chat.completion",
                            "model": manager.current_model_id,
                            "choices": [
                                {
                                    "index": 0,
                                    "message": {"role": "assistant", "content": reply},
                                    "finish_reason": "stop",
                                }
                            ],
                        })
                else:
                    self._send_json(404, {"error": "Not Found"})
            except Exception as exc:
                import traceback
                safe_log(f"[TidalBrain ERROR] {exc}\n{traceback.format_exc()}")
                self._send_json(500, {"error": str(exc)})

        def log_message(self, format, *args):
            # 跳过高频 /health 日志，避免后台运行时刷屏或阻塞
            if args and "/health" in str(args[0]):
                return
            safe_log(f"[HTTP] {format % args}")

    return Handler


def main():
    parser = argparse.ArgumentParser(description="Apple Silicon Tidal MLX Brain Server")
    parser.add_argument("--host", default="localhost")
    parser.add_argument("--port", type=int, default=11435)
    parser.add_argument("--model", default="mlx-community/Qwen2.5-7B-Instruct-4bit")
    parser.add_argument("--idle-unload", type=float, default=60.0)
    args = parser.parse_args()

    manager = TidalModelManager(default_model=args.model, idle_unload_seconds=args.idle_unload)
    server = ReusableThreadingHTTPServer((args.host, args.port), make_handler(manager))
    safe_log(f"[TidalBrain] 服务已启动: http://{args.host}:{args.port} (MLX={MLX_AVAILABLE}, model={args.model})")
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        manager.unload()
        server.server_close()


if __name__ == "__main__":
    main()
