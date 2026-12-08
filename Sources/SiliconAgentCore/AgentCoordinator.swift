import Foundation
import AppKit
import ScreenCaptureKit
import CoreVideo
import CoreGraphics

private struct UncheckedSendableBox<T>: @unchecked Sendable {
    let value: T
}

/// 事件驱动屏幕采集与异构流水线协调器
/// 管线：ScreenCaptureKit (IOSurface CVPixelBuffer) -> PrivacyGuard -> Metal pHash 去重
///      -> Vision OCR + ANE Embedding -> HEIC 硬件编码 -> SQLite 记忆库 -> 主动洞察
@MainActor
public final class AgentCoordinator: ObservableObject {
    @Published public private(set) var isMonitoring: Bool = false
    @Published public private(set) var metrics = PipelineMetrics()
    @Published public private(set) var recentRecords: [MemoryRecord] = []
    @Published public private(set) var insights: [ProactiveInsight] = []
    @Published public private(set) var lastStatusMessage: String = "就绪（点击启动低功耗小脑监听）"
    @Published public private(set) var brainServerReachable: Bool = false
    @Published public private(set) var hasScreenRecordingPermission: Bool = CGPreflightScreenCaptureAccess()

    public let config: AgentConfiguration
    public let storageDirectory: URL
    public let memoryStore: MemoryStore
    public let privacyGuard: PrivacyGuard
    public let pHashEngine: MetalPHashEngine?
    public let ocrEngine: VisionOCREngine
    public let embeddingEngine: ANEEmbeddingEngine
    public let heicEncoder: HEICImageEncoder
    public let brainEngine: TidalBrainEngine
    public let insightEngine: ProactiveInsightEngine
    public let actionExecutor: ActionExecutor
    public let telemetry: HardwareTelemetry

    private var captureTask: Task<Void, Never>?
    private var clipboardTask: Task<Void, Never>?
    private var workspaceObserver: NSObjectProtocol?
    private var lastPHash: UInt64?
    private var lastClipboardChangeCount: Int = NSPasteboard.general.changeCount

    public init(config: AgentConfiguration = .default, storageDirectory: URL? = nil) throws {
        self.config = config
        let baseDir = storageDirectory ?? FileManager.default
            .urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            .appendingPathComponent("AppleSiliconPersonalAgent", isDirectory: true)
        self.storageDirectory = baseDir
        try FileManager.default.createDirectory(at: baseDir, withIntermediateDirectories: true)

        self.memoryStore = try MemoryStore(databaseURL: baseDir.appendingPathComponent("memory.sqlite"))
        self.privacyGuard = PrivacyGuard(blockedBundleIDs: config.blockedBundleIDs)
        self.pHashEngine = try? MetalPHashEngine()
        self.ocrEngine = VisionOCREngine()

        let coreMLURL = baseDir.appendingPathComponent("models/bge_small_zh_ane.mlpackage")
        self.embeddingEngine = ANEEmbeddingEngine(coreMLModelURL: coreMLURL)
        self.heicEncoder = try HEICImageEncoder(
            storageRoot: baseDir.appendingPathComponent("keyframes", isDirectory: true),
            quality: config.heicQuality
        )
        self.brainEngine = TidalBrainEngine(
            endpointURLString: config.brainEndpointURL,
            modelID: config.brainModelID,
            idleUnloadSeconds: config.brainIdleUnloadSeconds
        )
        self.insightEngine = ProactiveInsightEngine()
        self.actionExecutor = ActionExecutor(allowedDirectories: config.allowedCLIWorkingDirectories)
        self.telemetry = HardwareTelemetry()

        self.recentRecords = (try? memoryStore.fetchRecent(limit: 40)) ?? []
        self.metrics.recordsStored = memoryStore.countRecords()
        refreshTelemetry()
    }

    public func requestScreenRecordingPermission() {
        let granted = CGPreflightScreenCaptureAccess()
        hasScreenRecordingPermission = granted
        if !granted {
            _ = CGRequestScreenCaptureAccess()
            if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
                NSWorkspace.shared.open(url)
            }
            lastStatusMessage = "请在系统设置中勾选 SiliconAgent 的「屏幕录制」权限后重启应用"
        }
    }

    public func startMonitoring() {
        guard !isMonitoring else { return }
        let granted = CGPreflightScreenCaptureAccess()
        hasScreenRecordingPermission = granted
        guard granted else {
            requestScreenRecordingPermission()
            return
        }

        isMonitoring = true
        lastStatusMessage = "小脑常驻监听中（ScreenCaptureKit + Metal pHash + Vision OCR）"

        // 1. 监听窗口切换事件，第一时间捕获新上下文
        workspaceObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                await self?.captureSingleScreenTick()
            }
        }

        // 2. 定时低功耗采样循环（随无风扇热状态自动调节间隔）
        captureTask = Task { [weak self] in
            while let self, !Task.isCancelled {
                await self.captureSingleScreenTick()
                let multiplier = self.telemetry.recommendedThrottleMultiplier()
                let interval = max(1.5, self.config.captureIntervalSeconds * multiplier)
                try? await Task.sleep(for: .seconds(interval))
            }
        }

        // 3. 轻量剪贴板监听循环
        clipboardTask = Task { [weak self] in
            while let self, !Task.isCancelled {
                self.pollClipboardOnce()
                try? await Task.sleep(for: .seconds(2.0))
            }
        }
    }

    public func stopMonitoring() {
        isMonitoring = false
        captureTask?.cancel()
        captureTask = nil
        clipboardTask?.cancel()
        clipboardTask = nil
        if let observer = workspaceObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
            workspaceObserver = nil
        }
        lastStatusMessage = "监听已暂停"
    }

    public func refreshTelemetry() {
        hasScreenRecordingPermission = CGPreflightScreenCaptureAccess()
        metrics.appMemoryMB = telemetry.currentMemoryFootprintMB()
        metrics.lastThermalState = telemetry.thermalStateLabel()
        metrics.recordsStored = memoryStore.countRecords()
        Task {
            let health = await brainEngine.checkHealth()
            self.brainServerReachable = health.reachable
            self.metrics.brainLoaded = health.loaded
        }
    }

    /// 执行单次屏幕捕获 -> 隐私红线 -> Metal pHash 去重 -> Vision OCR -> ANE 向量化 -> SQLite 落盘
    public func captureSingleScreenTick() async {
        refreshTelemetry()

        guard let frontApp = NSWorkspace.shared.frontmostApplication else { return }
        let appName = frontApp.localizedName ?? "Unknown"
        let bundleID = frontApp.bundleIdentifier ?? "unknown.bundle"
        let windowTitle = actionExecutor.readFrontmostWindowTitle()

        // 第一道防线：应用黑名单 & 无痕窗口检查
        if case .block(let reason) = privacyGuard.evaluateApp(bundleID: bundleID, appName: appName, windowTitle: windowTitle) {
            metrics.framesPrivacyBlocked += 1
            lastStatusMessage = "隐私拦截：\(reason)"
            return
        }

        // 使用 ScreenCaptureKit 捕获当前主屏幕帧 (IOSurface-backed)
        guard let pixelBuffer = await captureMainDisplayPixelBuffer() else {
            return
        }
        metrics.totalFramesCaptured += 1

        // Metal 零拷贝感知哈希去重
        var currentHash: UInt64 = 0
        if let pHashEngine {
            let t0 = CFAbsoluteTimeGetCurrent()
            if let hash = try? pHashEngine.computeHash(pixelBuffer: pixelBuffer) {
                currentHash = hash
                metrics.lastPHashMs = (CFAbsoluteTimeGetCurrent() - t0) * 1000.0
                if let prev = lastPHash, MetalPHashEngine.hammingDistance(prev, hash) <= config.pHashThreshold {
                    metrics.framesDeduplicated += 1
                    return
                }
                lastPHash = hash
            }
        }

        // 后台异步执行 Vision OCR + ANE Embedding + HEIC 硬件编码
        let ocrEngine = self.ocrEngine
        let embeddingEngine = self.embeddingEngine
        let privacyGuard = self.privacyGuard
        let heicEncoder = self.heicEncoder
        let recordID = UUID().uuidString
        let pixelBufferBox = UncheckedSendableBox(value: pixelBuffer)

        let result: (ocrText: String, ocrMs: Double, embedding: [Float], embMs: Double, blockedReason: String?, imagePath: String?) = await Task.detached(priority: .utility) {
            let pb = pixelBufferBox.value
            let tOCR = CFAbsoluteTimeGetCurrent()
            let text = (try? ocrEngine.recognizeText(from: pb)) ?? ""
            let ocrMs = (CFAbsoluteTimeGetCurrent() - tOCR) * 1000.0

            // 第二道防线：OCR 敏感实体拦截（不落盘原则）
            if case .block(let reason) = privacyGuard.evaluateText(text) {
                return ("", ocrMs, [], 0, reason, nil)
            }

            let tEmb = CFAbsoluteTimeGetCurrent()
            let vector = embeddingEngine.embed(text: "\(appName) \(windowTitle)\n\(text)")
            let embMs = (CFAbsoluteTimeGetCurrent() - tEmb) * 1000.0

            let savedPath = try? heicEncoder.saveKeyframe(pixelBuffer: pb, recordID: recordID)
            return (text, ocrMs, vector, embMs, nil, savedPath)
        }.value

        metrics.lastOCRMs = result.ocrMs
        metrics.lastEmbeddingMs = result.embMs

        if let reason = result.blockedReason {
            metrics.framesPrivacyBlocked += 1
            lastStatusMessage = "隐私红线阻断落盘：\(reason)"
            return
        }

        let record = MemoryRecord(
            id: recordID,
            timestamp: Date(),
            source: .screen,
            appName: appName,
            bundleID: bundleID,
            windowTitle: windowTitle,
            ocrText: result.ocrText,
            pHash: currentHash,
            imagePath: result.imagePath,
            embedding: result.embedding
        )

        persistAndAnalyze(record)
    }

    private func pollClipboardOnce() {
        let pb = NSPasteboard.general
        guard pb.changeCount != lastClipboardChangeCount else { return }
        lastClipboardChangeCount = pb.changeCount

        guard let text = pb.string(forType: .string)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !text.isEmpty else { return }

        if case .block(let reason) = privacyGuard.evaluateText(text) {
            metrics.framesPrivacyBlocked += 1
            lastStatusMessage = "剪贴板隐私拦截：\(reason)"
            return
        }

        let frontApp = NSWorkspace.shared.frontmostApplication
        let appName = frontApp?.localizedName ?? "Clipboard"
        let bundleID = frontApp?.bundleIdentifier ?? "com.apple.pasteboard"
        let embedding = embeddingEngine.embed(text: text)

        let record = MemoryRecord(
            source: .clipboard,
            appName: appName,
            bundleID: bundleID,
            windowTitle: "剪贴板内容",
            ocrText: text,
            pHash: 0,
            imagePath: nil,
            embedding: embedding
        )
        persistAndAnalyze(record)
    }

    private func persistAndAnalyze(_ record: MemoryRecord) {
        do {
            try memoryStore.insert(record)
            recentRecords.insert(record, at: 0)
            if recentRecords.count > 60 {
                recentRecords.removeLast(recentRecords.count - 60)
            }
            metrics.recordsStored = memoryStore.countRecords()

            let newInsights = insightEngine.analyze(latest: record, recentHistory: recentRecords)
            for item in newInsights {
                if !insights.contains(where: { $0.title == item.title && !$0.isResolved }) {
                    insights.insert(item, at: 0)
                }
            }
            lastStatusMessage = "已入库：\(record.appName) (\(record.ocrText.count) 字符)"
        } catch {
            lastStatusMessage = "入库失败：\(error.localizedDescription)"
        }
    }

    /// 自然语言时空回溯检索（支持「昨天 / 今天 / 前天 / 刚才 / 上周」等相对时间区间解析）
    public func searchMemories(query: String, limit: Int = 12) -> [SearchResult] {
        let parsed = Self.parseTemporalQuery(query)

        // 若是纯时间回顾问题（例如「昨天干了啥」「今天做了什么」），在该时间段内均匀抽样代表性记忆
        if parsed.isBroadTimeSummary, let start = parsed.startDate, let end = parsed.endDate {
            let rangeRecords = (try? memoryStore.fetchRecords(from: start, to: end, limit: 300)) ?? []
            let sampled = Self.sampleRepresentative(records: rangeRecords, limit: limit)
            return sampled.map { rec in
                SearchResult(record: rec, score: 1.0, matchReason: "时间区间命中(\(parsed.label))")
            }
        }

        let effectiveQuery = parsed.topicQuery.isEmpty ? query : parsed.topicQuery
        let qVec = embeddingEngine.embed(text: effectiveQuery)
        var hits = (try? memoryStore.hybridSearch(
            query: effectiveQuery,
            queryEmbedding: qVec,
            limit: limit,
            startDate: parsed.startDate,
            endDate: parsed.endDate
        )) ?? []

        // 若带时间过滤但语义词未命中，回退返回该时间段的代表性记录，避免漏掉真实记忆
        if hits.isEmpty, let start = parsed.startDate, let end = parsed.endDate {
            let rangeRecords = (try? memoryStore.fetchRecords(from: start, to: end, limit: 200)) ?? []
            hits = Self.sampleRepresentative(records: rangeRecords, limit: limit).map {
                SearchResult(record: $0, score: 0.6, matchReason: "时间区间回退(\(parsed.label))")
            }
        }
        return hits
    }

    /// 唤醒 GPU 大脑基于检索记忆回答问题
    public func askBrain(query: String) async throws -> (answer: String, sources: [SearchResult]) {
        let hits = searchMemories(query: query, limit: 8)
        let answer = try await brainEngine.answerWithMemories(query: query, memories: hits)
        refreshTelemetry()
        return (answer, hits)
    }

    /// 流式唤醒 GPU 大脑：立即返回检索到的记忆并逐字回调生成内容
    public func streamAskBrain(
        query: String,
        onSources: @MainActor ([SearchResult]) -> Void,
        onChunk: @escaping @MainActor (String) -> Void
    ) async throws {
        let hits = searchMemories(query: query, limit: 8)
        onSources(hits)
        _ = try await brainEngine.streamAnswerWithMemories(query: query, memories: hits) { chunk in
            await MainActor.run {
                onChunk(chunk)
            }
        }
        refreshTelemetry()
    }

    private static func parseTemporalQuery(_ query: String, now: Date = Date()) -> (startDate: Date?, endDate: Date?, label: String, topicQuery: String, isBroadTimeSummary: Bool) {
        let cal = Calendar.current
        let startOfToday = cal.startOfDay(for: now)
        let lower = query.lowercased()

        var startDate: Date?
        var endDate: Date?
        var label = ""
        var cleaned = query

        if lower.contains("昨天") || lower.contains("昨日") || lower.contains("yesterday") {
            startDate = cal.date(byAdding: .day, value: -1, to: startOfToday)
            endDate = startOfToday
            label = "昨天"
        } else if lower.contains("前天") {
            startDate = cal.date(byAdding: .day, value: -2, to: startOfToday)
            endDate = cal.date(byAdding: .day, value: -1, to: startOfToday)
            label = "前天"
        } else if lower.contains("今天") || lower.contains("今日") || lower.contains("today") {
            startDate = startOfToday
            endDate = cal.date(byAdding: .day, value: 1, to: startOfToday)
            label = "今天"
        } else if lower.contains("刚才") || lower.contains("刚刚") {
            startDate = now.addingTimeInterval(-3600)
            endDate = now.addingTimeInterval(60)
            label = "最近1小时"
        } else if lower.contains("上周") || lower.contains("上星期") {
            startDate = cal.date(byAdding: .day, value: -14, to: startOfToday)
            endDate = cal.date(byAdding: .day, value: -7, to: startOfToday)
            label = "上周"
        } else if lower.contains("这周") || lower.contains("本周") || lower.contains("最近") {
            startDate = cal.date(byAdding: .day, value: -7, to: startOfToday)
            endDate = cal.date(byAdding: .day, value: 1, to: startOfToday)
            label = "最近7天"
        }

        let fillerWords = [
            "昨天", "昨日", "前天", "今天", "今日", "刚才", "刚刚", "上周", "上星期", "这周", "本周", "最近",
            "yesterday", "today", "干了啥", "干了什么", "做了什么", "做了啥", "在干嘛", "在看啥", "看什么",
            "总结", "复盘", "回顾", "一下", "帮我", "看看", "我", "的", "了", "吗", "呢", "？", "?", " "
        ]
        for w in fillerWords {
            cleaned = cleaned.replacingOccurrences(of: w, with: "", options: .caseInsensitive)
        }

        let isBroad = (startDate != nil) && cleaned.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        return (startDate, endDate, label, cleaned.trimmingCharacters(in: .whitespacesAndNewlines), isBroad)
    }

    private static func sampleRepresentative(records: [MemoryRecord], limit: Int) -> [MemoryRecord] {
        guard records.count > limit, limit > 0 else { return records }
        let step = Double(records.count - 1) / Double(max(1, limit - 1))
        var result: [MemoryRecord] = []
        var usedIndices = Set<Int>()
        for i in 0..<limit {
            let idx = min(records.count - 1, Int((Double(i) * step).rounded()))
            if usedIndices.insert(idx).inserted {
                result.append(records[idx])
            }
        }
        return result
    }

    public struct SavedDigest: Identifiable, Sendable, Hashable {
        public var id: String { url.path }
        public let title: String
        public let url: URL
        public let content: String
    }

    /// 读取本地已保存的历史每日复盘 Markdown 列表（按日期倒序）
    public func loadSavedDigests() -> [SavedDigest] {
        let digestDir = storageDirectory.appendingPathComponent("digests", isDirectory: true)
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: digestDir,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }
        return files
            .filter { $0.pathExtension.lowercased() == "md" }
            .sorted { $0.lastPathComponent > $1.lastPathComponent }
            .compactMap { url in
                guard let content = try? String(contentsOf: url, encoding: .utf8) else { return nil }
                let title = url.deletingPathExtension().lastPathComponent.replacingOccurrences(of: "digest-", with: "")
                return SavedDigest(title: title, url: url, content: content)
            }
    }

    /// 生成并保存当日 Markdown 知识复盘
    public func exportDailyDigest() async throws -> URL {
        let startOfDay = Calendar.current.startOfDay(for: Date())
        let todayRecords = try memoryStore.fetchRecords(since: startOfDay, limit: 300)
        let markdown = await brainEngine.generateDailyDigestMarkdown(records: todayRecords)

        let digestDir = storageDirectory.appendingPathComponent("digests", isDirectory: true)
        try FileManager.default.createDirectory(at: digestDir, withIntermediateDirectories: true)
        let fmt = DateFormatter()
        fmt.dateFormat = "yyyy-MM-dd"
        let fileURL = digestDir.appendingPathComponent("digest-\(fmt.string(from: Date())).md")
        try markdown.write(to: fileURL, atomically: true, encoding: .utf8)
        return fileURL
    }

    /// 通过 ScreenCaptureKit 捕获主屏并转换为 IOSurface-backed CVPixelBuffer
    private func captureMainDisplayPixelBuffer() async -> CVPixelBuffer? {
        // 先用 CGPreflightScreenCaptureAccess 检查，避免无权限时在定时循环里反复触发系统弹窗
        guard CGPreflightScreenCaptureAccess() else {
            hasScreenRecordingPermission = false
            if isMonitoring {
                stopMonitoring()
            }
            lastStatusMessage = "未获得录屏权限（重新编译后需在系统设置中删掉旧条目并重新勾选，然后重启 App）"
            return nil
        }
        hasScreenRecordingPermission = true

        do {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            guard let display = content.displays.first else { return nil }

            let filter = SCContentFilter(display: display, excludingWindows: [])
            let cfg = SCStreamConfiguration()
            let scale = min(1.0, 1920.0 / Double(max(1, display.width)))
            cfg.width = Int(Double(display.width) * scale)
            cfg.height = Int(Double(display.height) * scale)
            cfg.pixelFormat = kCVPixelFormatType_32BGRA
            cfg.showsCursor = false

            let cgImage = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: cfg)
            return Self.makeIOSurfacePixelBuffer(from: cgImage)
        } catch {
            lastStatusMessage = "截屏失败：\(error.localizedDescription)"
            return nil
        }
    }

    private static func makeIOSurfacePixelBuffer(from cgImage: CGImage) -> CVPixelBuffer? {
        let width = cgImage.width
        let height = cgImage.height
        let attrs: [CFString: Any] = [
            kCVPixelBufferCGImageCompatibilityKey: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey: true,
            kCVPixelBufferMetalCompatibilityKey: true,
            kCVPixelBufferIOSurfacePropertiesKey: [:]
        ]
        var pixelBuffer: CVPixelBuffer?
        let status = CVPixelBufferCreate(
            kCFAllocatorDefault,
            width,
            height,
            kCVPixelFormatType_32BGRA,
            attrs as CFDictionary,
            &pixelBuffer
        )
        guard status == kCVReturnSuccess, let buffer = pixelBuffer else { return nil }

        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }

        guard let base = CVPixelBufferGetBaseAddress(buffer),
              let ctx = CGContext(
                  data: base,
                  width: width,
                  height: height,
                  bitsPerComponent: 8,
                  bytesPerRow: CVPixelBufferGetBytesPerRow(buffer),
                  space: CGColorSpaceCreateDeviceRGB(),
                  bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
              ) else {
            return nil
        }
        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))
        return buffer
    }
}
