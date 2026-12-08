import Foundation

public enum BrainError: Error, LocalizedError {
    case invalidEndpoint
    case serverUnreachable(String)
    case decodingFailed

    public var errorDescription: String? {
        switch self {
        case .invalidEndpoint: return "本地大脑服务地址无效"
        case .serverUnreachable(let msg): return "无法连接本地 MLX 大脑服务（请确认已启动 brain/mlx_brain_server.py）: \(msg)"
        case .decodingFailed: return "解析大脑响应失败"
        }
    }
}

/// GPU 大脑按需唤醒引擎（潮汐内存管理：按需加载 4-bit 大模型，空闲自动卸载释放 ~5GB 统一内存）
public actor TidalBrainEngine {
    private var endpointURL: URL
    private var modelID: String
    private var idleUnloadSeconds: Double
    private var isModelLoaded: Bool = false
    private var idleUnloadTask: Task<Void, Never>?
    private let session: URLSession

    public init(
        endpointURLString: String = AgentConfiguration.default.brainEndpointURL,
        modelID: String = AgentConfiguration.default.brainModelID,
        idleUnloadSeconds: Double = AgentConfiguration.default.brainIdleUnloadSeconds
    ) {
        self.endpointURL = URL(string: endpointURLString) ?? URL(string: "http://localhost:11435")!
        self.modelID = modelID
        self.idleUnloadSeconds = idleUnloadSeconds

        // 绕过 macOS 系统代理（Clash/Surge 等），直连本地回环服务
        let cfg = URLSessionConfiguration.ephemeral
        cfg.connectionProxyDictionary = [:]
        cfg.timeoutIntervalForRequest = 120
        self.session = URLSession(configuration: cfg)
    }

    public func loadedState() -> Bool {
        isModelLoaded
    }

    /// 检查本地 MLX / OpenAI 兼容大脑服务健康状态
    public func checkHealth() async -> (reachable: Bool, loaded: Bool, model: String?) {
        let healthURL = endpointURL.appendingPathComponent("health")
        var req = URLRequest(url: healthURL)
        req.timeoutInterval = 2.0
        do {
            let (data, resp) = try await session.data(for: req)
            guard let http = resp as? HTTPURLResponse, http.statusCode == 200 else {
                return (false, false, nil)
            }
            if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                let loaded = (json["loaded"] as? Bool) ?? false
                let model = json["model"] as? String
                self.isModelLoaded = loaded
                return (true, loaded, model)
            }
            return (true, false, nil)
        } catch {
            return (false, false, nil)
        }
    }

    /// 显式唤醒加载 4-bit 大模型到统一内存
    public func loadModel() async throws {
        let url = endpointURL.appendingPathComponent("v1/model/load")
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.timeoutInterval = 120
        let payload: [String: Any] = ["model": modelID]
        req.httpBody = try JSONSerialization.data(withJSONObject: payload)

        do {
            let (_, resp) = try await session.data(for: req)
            if let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode) {
                isModelLoaded = true
                scheduleIdleUnload()
            } else {
                throw BrainError.serverUnreachable("HTTP 非 2xx")
            }
        } catch {
            throw BrainError.serverUnreachable(error.localizedDescription)
        }
    }

    /// 显式卸载模型，释放 ~4-5GB Apple Silicon 统一内存并清空 Metal Cache
    public func unloadModel() async {
        idleUnloadTask?.cancel()
        idleUnloadTask = nil

        let url = endpointURL.appendingPathComponent("v1/model/unload")
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 10
        _ = try? await session.data(for: req)
        isModelLoaded = false
    }

    /// 基于检索到的本地记忆执行 RAG 深度推理（精简上下文加速 Prefill）
    public func answerWithMemories(query: String, memories: [SearchResult]) async throws -> String {
        let (systemPrompt, userPrompt) = buildRAGPrompts(query: query, memories: memories)
        return try await chatCompletion(systemPrompt: systemPrompt, userPrompt: userPrompt, maxTokens: 512)
    }

    /// 流式 RAG 推理：首字秒出，逐字回调更新界面
    public func streamAnswerWithMemories(
        query: String,
        memories: [SearchResult],
        onChunk: @escaping @Sendable (String) async -> Void
    ) async throws -> String {
        let (systemPrompt, userPrompt) = buildRAGPrompts(query: query, memories: memories)
        return try await streamChatCompletion(
            systemPrompt: systemPrompt,
            userPrompt: userPrompt,
            maxTokens: 512,
            onChunk: onChunk
        )
    }

    private func buildRAGPrompts(query: String, memories: [SearchResult]) -> (String, String) {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        let nowText = formatter.string(from: Date())

        // 精简上下文至 Top 6 × 280 字符并压缩空白，大幅降低 M5 Prefill 延迟
        let contextBlocks = memories.prefix(6).enumerated().map { idx, item -> String in
            let r = item.record
            let compact = r.ocrText
                .components(separatedBy: .newlines)
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }
                .joined(separator: " ")
            let snippet = String(compact.prefix(280))
            return "[\(idx + 1)] \(formatter.string(from: r.timestamp)) | \(r.appName) | \(snippet)"
        }.joined(separator: "\n")

        let systemPrompt = L(
            """
            你是运行在用户 MacBook Air (Apple Silicon) 本地的 Personal Agent。当前时间：\(nowText)。
            请严格基于以下记忆片段用简洁的 Markdown 列表回答问题（不要包裹 ```markdown 代码块）。若无相关记录请直接说明。
            """,
            """
            You are a local Personal Agent running on the user's Apple Silicon MacBook Air. Current time: \(nowText).
            Answer strictly based on the memory snippets below using concise Markdown bullets (do not wrap in ```markdown fences). If no relevant record exists, say so directly.
            """
        )

        let userPrompt = L(
            """
            问题：\(query)

            本地记忆：
            \(contextBlocks.isEmpty ? "(暂无匹配记忆)" : contextBlocks)
            """,
            """
            Question: \(query)

            Local memories:
            \(contextBlocks.isEmpty ? "(No matching memories)" : contextBlocks)
            """
        )
        return (systemPrompt, userPrompt)
    }

    /// 生成每日工作知识复盘 Markdown
    public func generateDailyDigestMarkdown(records: [MemoryRecord], date: Date = Date()) async -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd"
        let dayString = formatter.string(from: date)

        var appCounts: [String: Int] = [:]
        var sampleSnippets: [String] = []
        let timeFmt = DateFormatter()
        timeFmt.dateFormat = "HH:mm"

        for rec in records.prefix(60) {
            appCounts[rec.appName, default: 0] += 1
            let clean = rec.ocrText.replacingOccurrences(of: "\n", with: " ").prefix(140)
            if !clean.isEmpty {
                sampleSnippets.append("- [\(timeFmt.string(from: rec.timestamp))] **\(rec.appName)** (\(rec.windowTitle)): \(clean)")
            }
        }

        let topApps = appCounts.sorted { $0.value > $1.value }.prefix(6)
            .map { "- **\($0.key)**: \($0.value) 条关键帧记忆" }
            .joined(separator: "\n")

        let health = await checkHealth()
        if health.reachable {
            let prompt = """
            请根据以下 \(dayString) 的本地屏幕轨迹摘要，生成一份精炼的《每日工作与知识复盘》Markdown（包含：核心工作主线、遇到的问题与解决线索、待跟进事项）。
            应用分布：
            \(topApps)

            轨迹抽样：
            \(sampleSnippets.prefix(25).joined(separator: "\n"))
            """
            if let aiMarkdown = try? await chatCompletion(
                systemPrompt: "你是精炼高效的个人知识管理助手，直接输出 Markdown 正文，不要在最外层包裹 ```markdown 代码块。",
                userPrompt: prompt,
                maxTokens: 900
            ) {
                return aiMarkdown
            }
        }

        return """
        # 每日工作复盘 (\(dayString))

        > 本地小脑离线聚合生成（启动 `brain/mlx_brain_server.py` 后可启用 Qwen2.5-7B 深度语义归纳）

        ## 活跃应用分布
        \(topApps.isEmpty ? "- 今日暂无入库记忆" : topApps)

        ## 关键轨迹摘录（最近 \(min(sampleSnippets.count, 15)) 条）
        \(sampleSnippets.prefix(15).joined(separator: "\n"))
        """
    }

    public func chatCompletion(systemPrompt: String, userPrompt: String, maxTokens: Int = 512) async throws -> String {
        let url = endpointURL.appendingPathComponent("v1/chat/completions")
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.timeoutInterval = 120

        let body: [String: Any] = [
            "model": modelID,
            "messages": [
                ["role": "system", "content": systemPrompt],
                ["role": "user", "content": userPrompt]
            ],
            "max_tokens": maxTokens,
            "temperature": 0.3
        ]
        req.httpBody = try JSONSerialization.data(withJSONObject: body)

        let data: Data
        let resp: URLResponse
        do {
            (data, resp) = try await session.data(for: req)
        } catch {
            throw BrainError.serverUnreachable(error.localizedDescription)
        }

        guard let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            throw BrainError.serverUnreachable("HTTP \((resp as? HTTPURLResponse)?.statusCode ?? -1)")
        }

        isModelLoaded = true
        scheduleIdleUnload()

        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let choices = json["choices"] as? [[String: Any]],
              let first = choices.first,
              let message = first["message"] as? [String: Any],
              let content = message["content"] as? String else {
            throw BrainError.decodingFailed
        }
        return content.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public func streamChatCompletion(
        systemPrompt: String,
        userPrompt: String,
        maxTokens: Int = 512,
        onChunk: @escaping @Sendable (String) async -> Void
    ) async throws -> String {
        let url = endpointURL.appendingPathComponent("v1/chat/completions")
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.timeoutInterval = 120

        let body: [String: Any] = [
            "model": modelID,
            "messages": [
                ["role": "system", "content": systemPrompt],
                ["role": "user", "content": userPrompt]
            ],
            "max_tokens": maxTokens,
            "temperature": 0.3,
            "stream": true
        ]
        req.httpBody = try JSONSerialization.data(withJSONObject: body)

        let bytes: URLSession.AsyncBytes
        let resp: URLResponse
        do {
            (bytes, resp) = try await session.bytes(for: req)
        } catch {
            throw BrainError.serverUnreachable(error.localizedDescription)
        }

        guard let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            throw BrainError.serverUnreachable("HTTP \((resp as? HTTPURLResponse)?.statusCode ?? -1)")
        }

        isModelLoaded = true
        scheduleIdleUnload()

        var accumulated = ""
        for try await line in bytes.lines {
            guard line.hasPrefix("data: ") else { continue }
            let payload = String(line.dropFirst(6)).trimmingCharacters(in: .whitespaces)
            if payload == "[DONE]" { break }
            guard let data = payload.data(using: .utf8),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let choices = json["choices"] as? [[String: Any]],
                  let delta = choices.first?["delta"] as? [String: Any],
                  let content = delta["content"] as? String else {
                continue
            }
            accumulated += content
            await onChunk(content)
        }
        scheduleIdleUnload()
        return accumulated.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func scheduleIdleUnload() {
        idleUnloadTask?.cancel()
        let delay = idleUnloadSeconds
        idleUnloadTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled else { return }
            await self?.unloadModel()
        }
    }
}
