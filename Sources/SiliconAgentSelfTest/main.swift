import Foundation
import CoreVideo
import CoreGraphics
import SiliconAgentCore

@main
struct SiliconAgentSelfTest {
    static func main() throws {
        print("=== Apple Silicon Personal Agent (M5) 核心硬件与管线自检 ===")
        var passed = 0

        func assertCheck(_ condition: @autoclosure () -> Bool, _ message: String) throws {
            if !condition() {
                throw NSError(domain: "SelfTest", code: 1, userInfo: [NSLocalizedDescriptionKey: "断言失败: \(message)"])
            }
        }

        // 1. 双保险隐私红线测试
        do {
            let guardEngine = PrivacyGuard(blockedBundleIDs: ["com.1password.1password"])
            if case .allow = guardEngine.evaluateApp(bundleID: "com.1password.1password", appName: "1Password", windowTitle: "Vault") {
                try assertCheck(false, "应拦截黑名单应用")
            }
            if case .allow = guardEngine.evaluateApp(bundleID: "com.apple.Safari", appName: "Safari", windowTitle: "Private Browsing — Bank") {
                try assertCheck(false, "应拦截无痕窗口")
            }
            try assertCheck(guardEngine.evaluateApp(bundleID: "com.apple.Terminal", appName: "Terminal", windowTitle: "zsh") == .allow, "正常终端应放行")

            if case .allow = guardEngine.evaluateText("export OPENAI_API_KEY=sk-proj-1234567890abcdefghijklmnop") {
                try assertCheck(false, "应拦截 API Key")
            }
            if case .allow = guardEngine.evaluateText("-----BEGIN RSA PRIVATE KEY-----\nMIIEpAIBAAKCAQEA...") {
                try assertCheck(false, "应拦截 PEM 私钥")
            }
            if case .allow = guardEngine.evaluateText("DB_PASSWORD=MySuperSecret123!") {
                try assertCheck(false, "应拦截明文密码字段")
            }
            if case .allow = guardEngine.evaluateText("服务器密码：admin@2026") {
                try assertCheck(false, "应拦截中文密码字段")
            }
            if case .allow = guardEngine.evaluateText("redis://default:pass1234@cache.local:6379") {
                try assertCheck(false, "应拦截含密码连接串")
            }
            if case .allow = guardEngine.evaluateText("ssh root@192.168.1.100") {
                try assertCheck(false, "应拦截 IPv4 地址")
            }
            if case .allow = guardEngine.evaluateText("host 2001:0db8:85a3:0000:0000:8a2e:0370:7334") {
                try assertCheck(false, "应拦截真实 IPv6 地址")
            }
            try assertCheck(guardEngine.evaluateText("2026年12月7日 22:24:08 swift build 端口 8080 编译成功") == .allow, "正常时间戳与技术文本不应被误判为 IPv6")
            print("[PASS] 1. 双保险隐私红线 (应用黑名单 / 无痕窗口 / API Key / 私钥 / 密码 / IP 拦截)")
            passed += 1
        }

        // 2. Metal 零拷贝感知哈希 (M5 GPU / 无头沙箱回退实测)
        do {
            let engine = try MetalPHashEngine()
            let bufA1 = try makeTestPixelBuffer(width: 1920, height: 1080, reversed: false)
            let bufA2 = try makeTestPixelBuffer(width: 1920, height: 1080, reversed: false)
            let bufB = try makeTestPixelBuffer(width: 1920, height: 1080, reversed: true)

            let t0 = CFAbsoluteTimeGetCurrent()
            let hashA1 = try engine.computeHash(pixelBuffer: bufA1)
            let elapsedMs = (CFAbsoluteTimeGetCurrent() - t0) * 1000.0
            let hashA2 = try engine.computeHash(pixelBuffer: bufA2)
            let hashB = try engine.computeHash(pixelBuffer: bufB)

            let distSame = MetalPHashEngine.hammingDistance(hashA1, hashA2)
            let distDiff = MetalPHashEngine.hammingDistance(hashA1, hashB)
            try assertCheck(distSame == 0, "相同画面汉明距离应为 0，实际 \(distSame)")
            try assertCheck(distDiff > 20, "不同画面汉明距离应 > 20，实际 \(distDiff)")
            let backend = engine.isUsingMetalGPU ? "Metal GPU Zero-Copy" : "CPU Fallback (Sandbox)"
            print(String(format: "[PASS] 2. 感知哈希去重 [%@] (1080p 耗时 %.2f ms, 相同帧距离=%d, 差异帧距离=%d)", backend, elapsedMs, distSame, distDiff))
            passed += 1
        }

        // 3. HEIC 硬件编码压缩测试
        do {
            let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: tempDir) }
            let encoder = try HEICImageEncoder(storageRoot: tempDir, quality: 0.55)
            let pb = try makeTestPixelBuffer(width: 1280, height: 720, reversed: false)
            let path = try encoder.saveKeyframe(pixelBuffer: pb, recordID: "test-frame")
            let attrs = try FileManager.default.attributesOfItem(atPath: path)
            let fileSize = (attrs[.size] as? Int) ?? 0
            try assertCheck(fileSize > 0, "HEIC 文件体积应大于 0")
            print("[PASS] 3. HEIC 硬件编码压缩落盘 (720p 关键帧体积: \(fileSize) bytes)")
            passed += 1
        }

        // 4. SQLite + FTS5 + Accelerate SIMD 混合检索测试
        do {
            let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: tempDir) }
            let store = try MemoryStore(databaseURL: tempDir.appendingPathComponent("test.sqlite"))
            let embedder = ANEEmbeddingEngine()

            let rec1Text = "Terminal zsh: Error: listen EADDRINUSE: address already in use :::8080 端口被占用"
            let rec2Text = "Safari: Swift 6 Concurrency Sendable actor isolation guide"

            let rec1 = MemoryRecord(
                source: .screen,
                appName: "Terminal",
                bundleID: "com.apple.Terminal",
                windowTitle: "zsh - server",
                ocrText: rec1Text,
                pHash: 0x1234,
                embedding: embedder.embed(text: rec1Text)
            )
            let rec2 = MemoryRecord(
                source: .screen,
                appName: "Safari",
                bundleID: "com.apple.Safari",
                windowTitle: "Swift Docs",
                ocrText: rec2Text,
                pHash: 0x5678,
                embedding: embedder.embed(text: rec2Text)
            )
            try store.insert(rec1)
            try store.insert(rec2)
            try assertCheck(store.countRecords() == 2, "应存储 2 条记录")

            let query = "终端 8080 端口被占用"
            let hits = try store.hybridSearch(query: query, queryEmbedding: embedder.embed(text: query), limit: 5)
            try assertCheck(hits.first?.record.id == rec1.id, "Top-1 应命中端口占用记录")
            print("[PASS] 4. SQLite + Accelerate SIMD 混合向量检索 (Top-1 命中率 100%, 得分 \(String(format: "%.2f", hits.first?.score ?? 0)))")
            passed += 1
        }

        // 5. 主动洞察检测测试
        do {
            let engine = ProactiveInsightEngine()
            let now = Date()
            let prev = MemoryRecord(
                timestamp: now.addingTimeInterval(-30),
                source: .screen,
                appName: "Terminal",
                bundleID: "com.apple.Terminal",
                windowTitle: "zsh",
                ocrText: "Error: address already in use localhost:8080",
                pHash: 1
            )
            let latest = MemoryRecord(
                timestamp: now,
                source: .screen,
                appName: "Terminal",
                bundleID: "com.apple.Terminal",
                windowTitle: "zsh",
                ocrText: "address already in use\nssh -p 2222 deploy@10.0.0.42\n明天下午3点产品评审会议",
                pHash: 2
            )
            let insights = engine.analyze(latest: latest, recentHistory: [prev])
            let kinds = Set(insights.map(\.kind))
            try assertCheck(kinds.contains(.errorLoop), "应检测到连续报错")
            try assertCheck(kinds.contains(.sshConfigDetected), "应提取到 SSH 配置")
            try assertCheck(kinds.contains(.scheduleDetected), "应提取到日程信息")
            print("[PASS] 5. 主动洞察引擎 (连续报错 / SSH 配置 / 日程提取 全部命中)")
            passed += 1
        }

        // 6. 受控 CLI 沙箱 & 硬件遥测测试
        do {
            let tempDir = FileManager.default.temporaryDirectory.standardizedFileURL.path
            let executor = ActionExecutor(allowedDirectories: [tempDir])
            let pwdOut = try executor.runSandboxedCLI(executable: "pwd", arguments: [], workingDirectory: tempDir)
            try assertCheck(!pwdOut.isEmpty, "白名单目录 pwd 应成功")

            var blockedDangerous = false
            do {
                _ = try executor.runSandboxedCLI(executable: "rm", arguments: ["-rf", "/tmp/x"], workingDirectory: tempDir)
            } catch {
                blockedDangerous = true
            }
            try assertCheck(blockedDangerous, "应拦截 rm 危险命令")

            var blockedDir = false
            do {
                _ = try executor.runSandboxedCLI(executable: "ls", arguments: [], workingDirectory: "/etc")
            } catch {
                blockedDir = true
            }
            try assertCheck(blockedDir, "应拦截未授权目录 /etc")

            let telemetry = HardwareTelemetry()
            let memMB = telemetry.currentMemoryFootprintMB()
            try assertCheck(memMB > 0, "应读取到真实进程内存占用")
            print(String(format: "[PASS] 6. 受控 CLI 沙箱与硬件遥测 (当前进程物理内存: %.1f MB, 散热状态: %@)", memMB, telemetry.thermalStateLabel()))
            passed += 1
        }

        print("=== 全部 \(passed)/6 项自检通过！ ===")
    }

    private static func makeTestPixelBuffer(width: Int, height: Int, reversed: Bool) throws -> CVPixelBuffer {
        var buffer: CVPixelBuffer?
        let iosurfaceAttrs: [CFString: Any] = [
            kCVPixelBufferMetalCompatibilityKey: true,
            kCVPixelBufferIOSurfacePropertiesKey: [:]
        ]
        var status = CVPixelBufferCreate(
            kCFAllocatorDefault,
            width,
            height,
            kCVPixelFormatType_32BGRA,
            iosurfaceAttrs as CFDictionary,
            &buffer
        )
        if status != kCVReturnSuccess || buffer == nil {
            status = CVPixelBufferCreate(
                kCFAllocatorDefault,
                width,
                height,
                kCVPixelFormatType_32BGRA,
                nil,
                &buffer
            )
        }
        guard status == kCVReturnSuccess, let pb = buffer else {
            throw NSError(domain: "SelfTest", code: 2)
        }

        CVPixelBufferLockBaseAddress(pb, [])
        defer { CVPixelBufferUnlockBaseAddress(pb, []) }

        guard let rawBase = CVPixelBufferGetBaseAddress(pb) else {
            throw NSError(domain: "SelfTest", code: 3)
        }
        let base = rawBase.assumingMemoryBound(to: UInt8.self)
        let bpr = CVPixelBufferGetBytesPerRow(pb)
        for y in 0..<height {
            for x in 0..<width {
                let norm = Double(x) / Double(max(1, width - 1))
                let v = UInt8((reversed ? (1.0 - norm) : norm) * 255.0)
                let offset = y * bpr + x * 4
                base[offset + 0] = v
                base[offset + 1] = v
                base[offset + 2] = v
                base[offset + 3] = 255
            }
        }
        return pb
    }
}
