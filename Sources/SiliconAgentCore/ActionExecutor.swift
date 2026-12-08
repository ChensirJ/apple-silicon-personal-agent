import Foundation
import AppKit
import ApplicationServices

public enum ActionExecutionError: Error, LocalizedError {
    case commandNotAllowed(String)
    case directoryNotAllowed(String)
    case appleScriptFailed(String)
    case executionFailed(String)

    public var errorDescription: String? {
        switch self {
        case .commandNotAllowed(let cmd): return "命令不在安全白名单中: \(cmd)"
        case .directoryNotAllowed(let dir): return "工作目录未获白名单授权: \(dir)"
        case .appleScriptFailed(let msg): return "AppleScript 执行失败: \(msg)"
        case .executionFailed(let msg): return "工具执行失败: \(msg)"
        }
    }
}

/// 系统级受控执行层 (Tool Use / Action)：
/// 桥接 AppleScript、Shortcuts、Accessibility UI 读取与受控 CLI 沙箱
public final class ActionExecutor: Sendable {
    private let allowedCLICommands: Set<String> = [
        "git", "ls", "pwd", "rg", "swift", "python3", "cat", "head", "tail", "wc"
    ]
    private let forbiddenCLIArgs: Set<String> = [
        "rm", "sudo", "chmod", "chown", "push", "reset", "--hard", "-rf", "clean"
    ]
    private let allowedDirectories: [String]

    public init(allowedDirectories: [String] = AgentConfiguration.default.allowedCLIWorkingDirectories) {
        self.allowedDirectories = allowedDirectories.map { URL(fileURLWithPath: $0).standardizedFileURL.path }
    }

    /// 1. 通过 AppleScript 创建 macOS 备忘录
    @discardableResult
    public func createAppleNote(title: String, body: String) throws -> String {
        let escapedTitle = Self.escapeAppleScript(title)
        let escapedBody = Self.escapeAppleScript(body)
        let script = """
        tell application "Notes"
            tell account "iCloud"
                make new note at folder "Notes" with properties {name:"\(escapedTitle)", body:"\(escapedBody)"}
            end tell
        end tell
        """
        return try runAppleScript(script)
    }

    /// 2. 通过 AppleScript 在日历中添加提醒日程
    @discardableResult
    public func createCalendarEvent(title: String, startDate: Date, durationMinutes: Int = 60, calendarName: String = "Home") throws -> String {
        let escapedTitle = Self.escapeAppleScript(title)
        let escapedCal = Self.escapeAppleScript(calendarName)
        let secondsFromNow = Int(startDate.timeIntervalSinceNow)
        let script = """
        set startD to (current date) + \(secondsFromNow)
        set endD to startD + (\(durationMinutes) * minutes)
        tell application "Calendar"
            if exists calendar "\(escapedCal)" then
                tell calendar "\(escapedCal)"
                    make new event with properties {summary:"\(escapedTitle)", start date:startD, end date:endD}
                end tell
            else
                tell first calendar
                    make new event with properties {summary:"\(escapedTitle)", start date:startD, end date:endD}
                end tell
            end if
        end tell
        """
        return try runAppleScript(script)
    }

    /// 3. 调用 macOS 快捷指令 (Shortcuts CLI)
    public func runShortcut(named name: String, inputText: String? = nil) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/shortcuts")
        process.arguments = ["run", name]

        let outPipe = Pipe()
        let errPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = errPipe

        if let inputText {
            let inPipe = Pipe()
            process.standardInput = inPipe
            try process.run()
            if let data = inputText.data(using: .utf8) {
                inPipe.fileHandleForWriting.write(data)
            }
            inPipe.fileHandleForWriting.closeFile()
        } else {
            try process.run()
        }

        process.waitUntilExit()
        let out = String(data: outPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        let err = String(data: errPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        guard process.terminationStatus == 0 else {
            throw ActionExecutionError.executionFailed(err.isEmpty ? "Shortcut exit \(process.terminationStatus)" : err)
        }
        return out.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// 4. 通过 Accessibility API 读取当前前台应用窗口标题（需辅助功能权限）
    public func readFrontmostWindowTitle() -> String {
        guard let frontApp = NSWorkspace.shared.frontmostApplication else { return "" }
        guard AXIsProcessTrusted() else {
            return frontApp.localizedName ?? ""
        }
        let appElement = AXUIElementCreateApplication(frontApp.processIdentifier)
        var focusedWindow: AnyObject?
        guard AXUIElementCopyAttributeValue(appElement, kAXFocusedWindowAttribute as CFString, &focusedWindow) == .success,
              let windowObj = focusedWindow else {
            return frontApp.localizedName ?? ""
        }
        let windowElement = windowObj as! AXUIElement
        var titleObj: AnyObject?
        if AXUIElementCopyAttributeValue(windowElement, kAXTitleAttribute as CFString, &titleObj) == .success,
           let title = titleObj as? String {
            return title
        }
        return frontApp.localizedName ?? ""
    }

    /// 5. 受控 CLI 沙箱：仅允许白名单只读/安全命令在授权目录内执行
    public func runSandboxedCLI(executable: String, arguments: [String], workingDirectory: String) throws -> String {
        let cmdName = URL(fileURLWithPath: executable).lastPathComponent
        guard allowedCLICommands.contains(cmdName) else {
            throw ActionExecutionError.commandNotAllowed(cmdName)
        }
        for arg in arguments {
            if forbiddenCLIArgs.contains(arg.lowercased()) {
                throw ActionExecutionError.commandNotAllowed("\(cmdName) \(arg)")
            }
        }

        let normalizedDir = URL(fileURLWithPath: workingDirectory).standardizedFileURL.path
        let isAuthorized = allowedDirectories.contains { allowed in
            normalizedDir == allowed || normalizedDir.hasPrefix(allowed + "/")
        }
        guard isAuthorized else {
            throw ActionExecutionError.directoryNotAllowed(normalizedDir)
        }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = [cmdName] + arguments
        process.currentDirectoryURL = URL(fileURLWithPath: normalizedDir)

        let outPipe = Pipe()
        let errPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = errPipe

        try process.run()
        process.waitUntilExit()

        let out = String(data: outPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        let err = String(data: errPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        if process.terminationStatus != 0 {
            throw ActionExecutionError.executionFailed(err.isEmpty ? out : err)
        }
        return out
    }

    private func runAppleScript(_ source: String) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        process.arguments = ["-e", source]

        let outPipe = Pipe()
        let errPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = errPipe

        try process.run()
        process.waitUntilExit()

        let out = String(data: outPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        let err = String(data: errPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        guard process.terminationStatus == 0 else {
            throw ActionExecutionError.appleScriptFailed(err)
        }
        return out.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func escapeAppleScript(_ input: String) -> String {
        input
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\n", with: "\\n")
    }
}
