# SiliconAgent — On-Device Personal Agent for Apple Silicon

[简体中文](README.md) | [English](README_EN.md)

A native macOS on-device Personal Agent engineered for **Apple Silicon (M-series / 16GB Unified Memory / fanless MacBook Air)**.  
Built around a heterogeneous **“Always-on Low-Power NPU/Metal Cerebellum + On-Demand Tidal GPU (MLX) Brain”** architecture — all screen memory, vector indexing, and LLM reasoning run 100% locally offline while respecting memory, thermal, and privacy boundaries.

---

## Architecture & UI Preview

![SiliconAgent Architecture](docs/images/architecture-en.svg)

### Temporal RAG & Streaming Markdown Console
![Temporal RAG Console](docs/images/preview-rag-en.svg)

### Hardware Telemetry & Dual-Layer Privacy Guard
![Hardware Telemetry & Privacy Guard](docs/images/preview-telemetry-en.svg)

---

## Key Features

- **Zero-Copy Metal Frame Deduplication**: Captures `IOSurface`-backed frames via `ScreenCaptureKit` and computes 64-bit perceptual hashes (pHash) directly on GPU with custom Metal compute shaders (`MTLStorageModeShared` + `CVMetalTextureCache`), dropping static frames before OCR or disk writes.
- **Dual-Layer Privacy Guard (Zero-Disk Policy)**:
  - **App-Level**: Automatically pauses on password managers (1Password, Keychain, Bitwarden, KeePass), banking/wallet apps, and Private/Incognito browser windows.
  - **Content-Level**: Scans OCR and clipboard text prior to storage for plaintext passwords, JWT/Bearer tokens, credentialed DB URLs, IPv4/IPv6 addresses, API keys (`sk-`/`ghp_`/`AKIA`/`AIza`), PEM private keys, ID numbers, and Luhn-validated card numbers — dropping sensitive frames immediately.
- **Temporal Hybrid RAG Search**: SQLite WAL + FTS5 + Accelerate `vDSP_dotpr` SIMD vector search with relative time-range parsing (`yesterday`, `today`, `last week`, etc.).
- **Tidal GPU Brain with SSE Streaming**: Runs 4-bit `Qwen2.5-7B-Instruct-4bit` via `mlx-lm` with real-time token-by-token SSE streaming into a native SwiftUI Markdown renderer, and automatically unloads the model (`mx.clear_cache()`) after idle timeout to reclaim ~5GB of unified memory.
- **Proactive Insights & Built-in Daily Digest**: Detects repeated terminal errors, SSH commands, and schedule mentions; generates daily Markdown digests viewable directly inside the app.
- **Fanless Thermal Protection & Auto Localization**: Monitors `phys_footprint` RAM and `ProcessInfo.thermalState` to auto-throttle capture under thermal load; automatically adapts UI and prompts to the macOS system language (Simplified Chinese / English).
- **Controlled System Actions**: Bridges AppleScript (Notes/Calendar), Shortcuts, Accessibility window title reading, and a strict allowlisted CLI sandbox.

---

## Quick Start

### Requirements
- Apple Silicon Mac (M1–M5), macOS 14.0+
- Swift 6 toolchain (Xcode or Command Line Tools)
- Python 3.9+ (for local MLX GPU brain server)

### 1. Build & Run Self-Test
```bash
cd apple-silicon-personal-agent
swift run SiliconAgentSelfTest
```

### 2. Package Standalone `.app` Bundle
```bash
chmod +x scripts/*.sh
./scripts/build_app_bundle.sh
open dist/SiliconAgent.app
```
Grant **Screen Recording** and **Accessibility** permissions to `SiliconAgent` in *System Settings → Privacy & Security* on first launch.

### 3. Setup & Start Tidal MLX Brain Server
```bash
./scripts/setup_brain.sh
nohup .venv/bin/python3 brain/mlx_brain_server.py --model mlx-community/Qwen2.5-7B-Instruct-4bit --idle-unload 180 > /tmp/silicon_brain.log 2>&1 &
```

### 4. (Optional) Export Static-Shape ANE Core ML Embedding Model
```bash
source .venv/bin/activate
pip install coremltools torch transformers
python3 scripts/convert_embedding_coreml.py
```

## License

MIT License
