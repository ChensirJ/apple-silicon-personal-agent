import Foundation

public enum PrivacyDecision: Sendable, Equatable {
    case allow
    case block(reason: String)
}

/// 双保险隐私红线：应用黑名单 + 无痕窗口检测 + 敏感实体正则拦截（不落盘原则）
public final class PrivacyGuard: Sendable {
    private let blockedBundleIDs: Set<String>
    private let blockedAppNameKeywords: [String]
    private let privateWindowKeywords: [String]

    public init(blockedBundleIDs: [String] = AgentConfiguration.default.blockedBundleIDs) {
        self.blockedBundleIDs = Set(blockedBundleIDs.map { $0.lowercased() })
        self.blockedAppNameKeywords = [
            "1password", "keychain", "钥匙串", "bitwarden", "keepass",
            "bank", "银行", "alipay", "支付宝", "wallet", "钱包", "metamask"
        ]
        self.privateWindowKeywords = [
            "private browsing", "inprivate", "incognito", "无痕", "隐私浏览", "私密浏览"
        ]
    }

    /// 第一道防线：应用黑名单与无痕窗口检测（在截屏/OCR之前立即阻断）
    public func evaluateApp(bundleID: String, appName: String, windowTitle: String) -> PrivacyDecision {
        let lowerBundle = bundleID.lowercased()
        if blockedBundleIDs.contains(lowerBundle) {
            return .block(reason: "命中应用黑名单: \(bundleID)")
        }

        let lowerApp = appName.lowercased()
        for keyword in blockedAppNameKeywords where lowerApp.contains(keyword) {
            return .block(reason: "命中高敏应用关键字: \(keyword)")
        }

        let lowerTitle = windowTitle.lowercased()
        for keyword in privateWindowKeywords where lowerTitle.contains(keyword) {
            return .block(reason: "检测到隐私/无痕窗口: \(keyword)")
        }

        return .allow
    }

    /// 第二道防线：OCR/剪贴板文本高危实体检测（命中即拦截销毁，不落盘）
    public func evaluateText(_ text: String) -> PrivacyDecision {
        guard !text.isEmpty else { return .allow }

        let highRiskPatterns: [(String, String)] = [
            (#"sk-[A-Za-z0-9_\-]{20,}"#, "OpenAI/API Secret Key"),
            (#"gh[pousr]_[A-Za-z0-9]{20,}"#, "GitHub Token"),
            (#"AKIA[0-9A-Z]{16}"#, "AWS Access Key"),
            (#"AIza[0-9A-Za-z\-_]{35}"#, "Google API Key"),
            (#"-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----"#, "私钥文件头"),
            (#"eyJ[A-Za-z0-9_\-]{10,}\.eyJ[A-Za-z0-9_\-]{10,}\.[A-Za-z0-9_\-]{10,}"#, "JWT Token"),
            (#"(?i)(?:^|[\s_"'\.\-])(?:password|passwd|pwd|secret|token|api[_-]?key|access[_-]?key)\s*[:=]\s*['"]?[^\s'"\r\n]{4,}"#, "明文密码/密钥字段"),
            (#"(?:密码|口令|密钥)\s*[:：=]\s*\S{3,}"#, "中文明文密码字段"),
            (#"(?i)authorization\s*:\s*(?:bearer|basic)\s+\S{8,}"#, "HTTP Authorization 凭据"),
            (#"(?i)\b(?:mysql|postgres|postgresql|mongodb|redis|amqp|ftp|sftp)://[^:\s/]+:[^@\s/]+@"#, "含密码的服务连接串"),
            (#"\b(?:(?:25[0-5]|2[0-4]\d|1\d\d|[1-9]?\d)\.){3}(?:25[0-5]|2[0-4]\d|1\d\d|[1-9]?\d)\b"#, "IPv4 地址"),
            (#"(?i)\b(?:[0-9a-f]{1,4}:){3,7}[0-9a-f]{1,4}\b"#, "IPv6 地址"),
            (#"(?i)\b[0-9a-f]{1,4}::[0-9a-f]{1,4}(?::[0-9a-f]{1,4})*\b"#, "IPv6 地址"),
            (#"\b[1-9]\d{5}(19|20)\d{2}(0[1-9]|1[0-2])(0[1-9]|[12]\d|3[01])\d{3}[\dXx]\b"#, "身份证号")
        ]

        let nsRange = NSRange(text.startIndex..<text.endIndex, in: text)
        for (pattern, label) in highRiskPatterns {
            if let regex = try? NSRegularExpression(pattern: pattern, options: []),
               regex.firstMatch(in: text, options: [], range: nsRange) != nil {
                return .block(reason: "检测到高敏实体: \(label)")
            }
        }

        // 银行卡号检测（16~19位连续数字 + Luhn 算法校验，避免误伤普通订单号）
        if let cardRegex = try? NSRegularExpression(pattern: #"\b(?:\d[ -]*?){16,19}\b"#, options: []) {
            let matches = cardRegex.matches(in: text, options: [], range: nsRange)
            for match in matches {
                if let range = Range(match.range, in: text) {
                    let digits = text[range].filter(\.isNumber)
                    if (16...19).contains(digits.count), Self.passesLuhn(String(digits)) {
                        return .block(reason: "检测到银行卡号")
                    }
                }
            }
        }

        return .allow
    }

    public static func passesLuhn(_ digits: String) -> Bool {
        var sum = 0
        let reversed = digits.reversed().compactMap { Int(String($0)) }
        guard reversed.count == digits.count, reversed.count >= 13 else { return false }
        for (idx, digit) in reversed.enumerated() {
            if idx % 2 == 1 {
                let doubled = digit * 2
                sum += doubled > 9 ? doubled - 9 : doubled
            } else {
                sum += digit
            }
        }
        return sum % 10 == 0
    }
}
