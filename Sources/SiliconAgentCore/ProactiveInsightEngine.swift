import Foundation

/// 主动洞察检测器（小脑实时规则 + 语义触发，低功耗常驻）：
/// 1. 工程排障助手：识别终端/IDE 连续报错
/// 2. 碎片信息流转：识别服务器 SSH 连接信息或会议日程
public final class ProactiveInsightEngine: Sendable {
    private let terminalApps: Set<String> = [
        "terminal", "iterm2", "warp", "alacritty", "ghostty", "cursor", "visual studio code", "xcode"
    ]

    public init() {}

    /// 对最新入库的记录与近期历史进行轻量级主动洞察分析
    public func analyze(latest: MemoryRecord, recentHistory: [MemoryRecord]) -> [ProactiveInsight] {
        var insights: [ProactiveInsight] = []

        if let errorInsight = detectRepeatedTerminalError(latest: latest, history: recentHistory) {
            insights.append(errorInsight)
        }
        if let sshInsight = detectSSHConnection(in: latest) {
            insights.append(sshInsight)
        }
        if let scheduleInsight = detectScheduleMention(in: latest) {
            insights.append(scheduleInsight)
        }

        return insights
    }

    private func detectRepeatedTerminalError(latest: MemoryRecord, history: [MemoryRecord]) -> ProactiveInsight? {
        let errorKeywords = [
            "address already in use",
            "command not found",
            "fatal error:",
            "segmentation fault",
            "module not found",
            "permission denied",
            "compilation failed",
            "error:"
        ]

        let lowerLatest = latest.ocrText.lowercased()
        guard let matchedError = errorKeywords.first(where: { lowerLatest.contains($0) }) else {
            return nil
        }

        let isTerminalOrBrowser = terminalApps.contains(latest.appName.lowercased())
            || latest.appName.lowercased().contains("safari")
            || latest.appName.lowercased().contains("chrome")
            || latest.appName.lowercased().contains("arc")
        guard isTerminalOrBrowser else { return nil }

        // 检查最近 10 分钟内是否已多次出现同类报错
        let tenMinutesAgo = latest.timestamp.addingTimeInterval(-600)
        let repeatCount = history.filter { rec in
            rec.timestamp >= tenMinutesAgo && rec.ocrText.lowercased().contains(matchedError)
        }.count

        guard repeatCount >= 1 else { return nil }

        return ProactiveInsight(
            kind: .errorLoop,
            title: "检测到连续报错: \(matchedError)",
            summary: "在 \(latest.appName) 中连续捕获到「\(matchedError)」相关错误，建议唤醒本地 GPU 大脑结合上下文生成修复命令或 Patch。",
            suggestedActionPayload: matchedError
        )
    }

    private func detectSSHConnection(in record: MemoryRecord) -> ProactiveInsight? {
        let pattern = #"ssh\s+(?:-p\s+(\d+)\s+)?([a-zA-Z0-9._-]+)@(\d{1,3}(?:\.\d{1,3}){3}|[a-zA-Z0-9.-]+\.[a-zA-Z]{2,})"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: []) else { return nil }
        let range = NSRange(record.ocrText.startIndex..<record.ocrText.endIndex, in: record.ocrText)
        guard let match = regex.firstMatch(in: record.ocrText, options: [], range: range) else { return nil }

        let port: String
        if match.range(at: 1).location != NSNotFound, let r = Range(match.range(at: 1), in: record.ocrText) {
            port = String(record.ocrText[r])
        } else {
            port = "22"
        }
        guard let userRange = Range(match.range(at: 2), in: record.ocrText),
              let hostRange = Range(match.range(at: 3), in: record.ocrText) else {
            return nil
        }
        let user = String(record.ocrText[userRange])
        let host = String(record.ocrText[hostRange])

        let sshConfigSnippet = """
        Host \(host.replacingOccurrences(of: ".", with: "-"))
            HostName \(host)
            User \(user)
            Port \(port)
        """

        return ProactiveInsight(
            kind: .sshConfigDetected,
            title: "发现服务器连接: \(user)@\(host)",
            summary: "在 \(record.appName) 中检测到 SSH 连接串，可一键生成标准 ~/.ssh/config 配置片段。",
            suggestedActionPayload: sshConfigSnippet
        )
    }

    private func detectScheduleMention(in record: MemoryRecord) -> ProactiveInsight? {
        let pattern = #"(明天|后天|下周[一二三四五六日天]|今天)\s*(上午|下午|晚上)?\s*(\d{1,2})[:点时](\d{0,2}).{0,16}(会议|评审|同步|讨论|面试|复盘|对齐)"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: []) else { return nil }
        let range = NSRange(record.ocrText.startIndex..<record.ocrText.endIndex, in: record.ocrText)
        guard let match = regex.firstMatch(in: record.ocrText, options: [], range: range),
              let matchedRange = Range(match.range, in: record.ocrText) else {
            return nil
        }
        let snippet = String(record.ocrText[matchedRange])
        return ProactiveInsight(
            kind: .scheduleDetected,
            title: "检测到潜在日程安排",
            summary: "在 \(record.appName) 中识别到时间与会议信息：「\(snippet)」，可一键写入 macOS 日历。",
            suggestedActionPayload: snippet
        )
    }
}
