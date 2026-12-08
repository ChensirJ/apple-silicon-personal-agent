import Foundation

public enum AppLanguage: String, Sendable {
    case zh
    case en

    /// 自动读取 macOS 系统首选语言（同时支持「系统设置 → 语言与地区」中的单应用语言覆盖）
    public static var current: AppLanguage {
        let preferred = Locale.preferredLanguages.first?.lowercased() ?? "en"
        return preferred.hasPrefix("zh") ? .zh : .en
    }

    public static var isChinese: Bool {
        current == .zh
    }
}

@inline(__always)
public func L(_ zh: String, _ en: String) -> String {
    AppLanguage.isChinese ? zh : en
}
