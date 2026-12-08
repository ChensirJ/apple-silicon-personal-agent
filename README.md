# SiliconAgent — Apple Silicon 端侧个人智能体

[简体中文](README.md) | [English](README_EN.md)

面向 **Apple Silicon（M 系列芯片 / 16GB 统一内存 / 无风扇被动散热 MacBook Air）** 打造的原生 macOS 端侧 Personal Agent。  
采用 **「NPU + Metal 低功耗小脑 7×24h 常驻 + GPU (MLX) 潮汐按需唤醒」** 的异构大小脑架构，所有屏幕记忆、向量索引与大模型推理 100% 本地离线运行，严守 16GB 内存红线与双保险隐私防线。

---

## 界面预览与系统架构

![SiliconAgent 异构大小脑架构](docs/images/architecture.svg)

### 时空回溯 RAG（SSE 逐字流式 Markdown 渲染）
![时空回溯 RAG 控制台](docs/images/preview-rag.svg)

### 硬件遥测与双保险隐私红线
![硬件遥测与隐私红线](docs/images/preview-telemetry.svg)

---

## 核心特性

- **统一内存零拷贝去重**：基于 `ScreenCaptureKit` 捕获 `IOSurface` 帧，通过自定义 Metal Compute Shader（`MTLStorageModeShared` + `CVMetalTextureCache`）在 GPU 原地计算 64-bit 感知哈希（pHash），画面静止直接丢弃，大幅降低无效 OCR 与 SSD 写入。
- **双保险隐私红线（绝不落盘）**：
  - **应用级拦截**：自动跳过 1Password、钥匙串、Bitwarden、KeePass、银行/钱包 App 及浏览器无痕/隐私窗口。
  - **内容级拦截**：OCR 与剪贴板入库前实时扫描明文密码（`password`/`passwd`/`密码`）、JWT/Bearer Token、含密码数据库连接串、IPv4/IPv6 地址、API Key（`sk-`/`ghp_`/`AKIA`/`AIza`）、PEM 私钥头、18 位身份证号与 Luhn 校验银行卡号，命中即整帧销毁。
- **时空回溯 RAG 与相对时间解析**：SQLite WAL + FTS5 + Accelerate `vDSP_dotpr` SIMD 混合语义检索，支持「昨天干了啥 / 今天做了什么 / 刚才终端报错」等自然语言时间区间回溯。
- **GPU 潮汐大脑（SSE 逐字流式推理）**：本地运行 `mlx-lm` 加载 4-bit `Qwen2.5-7B-Instruct-4bit`，支持首字秒出的 SSE 流式 Markdown 渲染；空闲超过设定时间自动卸载模型并调用 `mx.clear_cache()` 归还 ~5GB 统一内存。
- **主动洞察与内置 Markdown 复盘**：自动识别终端连续报错、SSH 连接与日程描述；一键生成每日工作与知识复盘报告，内置原生 SwiftUI Markdown 渲染器直接阅读历史报告。
- **无风扇散热保护与系统语言自适应**：实时监测 `phys_footprint` 物理内存与 `thermalState`，高热自动拉长采样周期；界面与推理提示词自动跟随 macOS 系统语言（简体中文 / English）。
- **受控系统执行层**：桥接 AppleScript（备忘录/日历）、Shortcuts、Accessibility 窗口标题读取与严格白名单 CLI 沙箱。

---

## 系统架构

| 模块 | 核心文件 | 技术实现 |
| :--- | :--- | :--- |
| **零拷贝 Metal pHash** | `Sources/SiliconAgentCore/MetalPHashEngine.swift` | `CVMetalTextureCache` + `MTLStorageModeShared` + 双重缓冲信号量 |
| **双保险隐私红线** | `Sources/SiliconAgentCore/PrivacyGuard.swift` | 应用黑名单 + 无痕窗口检测 + 敏感实体正则/Luhn 拦截 |
| **原生 OCR 与 HEIC 存储** | `VisionOCREngine.swift` / `HEICImageEncoder.swift` | Apple `Vision` 中英文/代码 OCR + `VideoToolbox` 硬件 HEIC 压缩 |
| **NPU 语义向量化** | `Sources/SiliconAgentCore/ANEEmbeddingEngine.swift` | 优先加载静态 Shape Core ML（`.cpuAndNeuralEngine`），内置 `NaturalLanguage` + SIMD 回退 |
| **本地混合记忆库** | `Sources/SiliconAgentCore/MemoryStore.swift` | SQLite WAL + FTS5 + Accelerate SIMD 余弦相似度 + Keychain 密钥盐 |
| **GPU 潮汐大脑** | `TidalBrainEngine.swift` + `brain/mlx_brain_server.py` | `mlx_lm.stream_generate` SSE 流式推理 + 空闲自动卸载 |
| **原生菜单栏宿主应用** | `Sources/SiliconAgentApp/` | Swift 6 + SwiftUI `MenuBarExtra` + 四标签页控制台 + 内置 Markdown 渲染 |

---

## 快速开始

### 环境要求
- Apple Silicon Mac（M1 / M2 / M3 / M4 / M5），macOS 14.0+
- Swift 6 工具链（Xcode 或 Command Line Tools）
- Python 3.9+（用于本地 MLX GPU 推理服务）

### 1. 编译与自检
```bash
cd apple-silicon-personal-agent
swift run SiliconAgentSelfTest
```

### 2. 打包独立 macOS `.app` 应用
```bash
chmod +x scripts/*.sh
./scripts/build_app_bundle.sh
open dist/SiliconAgent.app
```
首次使用需在「系统设置 → 隐私与安全性」中授予 `SiliconAgent` **屏幕录制** 与 **辅助功能** 权限。

### 3. 安装并启动本地 MLX GPU 潮汐大脑
```bash
./scripts/setup_brain.sh
nohup .venv/bin/python3 brain/mlx_brain_server.py --model mlx-community/Qwen2.5-7B-Instruct-4bit --idle-unload 180 > /tmp/silicon_brain.log 2>&1 &
```
国内网络可优先通过 ModelScope 下载权重到 `models/Qwen2.5-7B-Instruct-4bit`（服务端会自动离线优先加载）：
```bash
.venv/bin/pip install -q modelscope
.venv/bin/python3 -c "from modelscope import snapshot_download; snapshot_download('mlx-community/Qwen2.5-7B-Instruct-4bit', local_dir='models/Qwen2.5-7B-Instruct-4bit')"
```

### 4. （可选）导出静态 Shape ANE Core ML Embedding 模型
```bash
source .venv/bin/activate
pip install coremltools torch transformers
python3 scripts/convert_embedding_coreml.py
```

### 5. （可选）开机自启
```bash
./scripts/install_autostart.sh
```

## 开源协议

MIT License
