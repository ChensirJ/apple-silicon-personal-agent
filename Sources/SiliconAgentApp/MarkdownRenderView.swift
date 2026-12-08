import SwiftUI
import AppKit

/// 轻量原生 SwiftUI Markdown 渲染器（零外部依赖）
/// 支持标题 (#/##/###)、引用块 (>)、代码块 (```)、无序/有序列表、以及行内粗体/斜体/行内代码/链接。
struct MarkdownRenderView: View {
    let markdown: String

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(Array(parseBlocks(markdown).enumerated()), id: \.offset) { _, block in
                switch block {
                case .heading(let level, let text):
                    inlineMarkdownText(text)
                        .font(headingFont(level: level))
                        .padding(.top, level == 1 ? 6 : 4)
                        .padding(.bottom, 2)
                        .textSelection(.enabled)

                case .blockquote(let text):
                    HStack(alignment: .top, spacing: 10) {
                        RoundedRectangle(cornerRadius: 2)
                            .fill(Color.accentColor.opacity(0.65))
                            .frame(width: 3)
                        inlineMarkdownText(text)
                            .font(.system(size: 12.5))
                            .foregroundStyle(.secondary)
                            .lineSpacing(4)
                            .textSelection(.enabled)
                    }
                    .padding(.vertical, 4)

                case .bullet(let text):
                    HStack(alignment: .top, spacing: 8) {
                        Text("•")
                            .font(.system(size: 13, weight: .bold))
                            .foregroundStyle(Color.accentColor)
                            .padding(.top, 1)
                        inlineMarkdownText(text)
                            .font(.system(size: 13))
                            .lineSpacing(4)
                            .fixedSize(horizontal: false, vertical: true)
                            .textSelection(.enabled)
                    }
                    .padding(.leading, 4)

                case .numbered(let number, let text):
                    HStack(alignment: .top, spacing: 8) {
                        Text("\(number).")
                            .font(.system(size: 12.5, weight: .semibold, design: .monospaced))
                            .foregroundStyle(Color.accentColor)
                            .frame(minWidth: 18, alignment: .trailing)
                            .padding(.top, 1)
                        inlineMarkdownText(text)
                            .font(.system(size: 13))
                            .lineSpacing(4)
                            .fixedSize(horizontal: false, vertical: true)
                            .textSelection(.enabled)
                    }

                case .codeBlock(let language, let code):
                    VStack(alignment: .leading, spacing: 4) {
                        if !language.isEmpty {
                            Text(language)
                                .font(.system(size: 10, weight: .medium, design: .monospaced))
                                .foregroundStyle(.secondary)
                        }
                        ScrollView(.horizontal, showsIndicators: false) {
                            Text(code)
                                .font(.system(size: 12, design: .monospaced))
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(Color.primary.opacity(0.06))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .stroke(Color.primary.opacity(0.08), lineWidth: 1)
                    )

                case .divider:
                    Divider().padding(.vertical, 4)

                case .paragraph(let text):
                    inlineMarkdownText(text)
                        .font(.system(size: 13))
                        .lineSpacing(4)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func headingFont(level: Int) -> Font {
        switch level {
        case 1: return .system(size: 18, weight: .bold)
        case 2: return .system(size: 15, weight: .bold)
        default: return .system(size: 13.5, weight: .semibold)
        }
    }

    private func inlineMarkdownText(_ raw: String) -> Text {
        let options = AttributedString.MarkdownParsingOptions(
            interpretedSyntax: .inlineOnlyPreservingWhitespace
        )
        if let attr = try? AttributedString(markdown: raw, options: options) {
            return Text(attr)
        }
        return Text(raw)
    }

    private enum Block {
        case heading(Int, String)
        case blockquote(String)
        case bullet(String)
        case numbered(String, String)
        case codeBlock(String, String)
        case divider
        case paragraph(String)
    }

    private func stripOuterMarkdownFence(_ source: String) -> String {
        let trimmed = source.trimmingCharacters(in: .whitespacesAndNewlines)
        let lines = trimmed.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        guard let first = lines.first?.trimmingCharacters(in: .whitespaces).lowercased(),
              first == "```markdown" || first == "```md" else {
            return source
        }
        var inner = Array(lines.dropFirst())
        if let last = inner.last?.trimmingCharacters(in: .whitespaces), last == "```" {
            inner.removeLast()
        }
        return inner.joined(separator: "\n")
    }

    private func parseBlocks(_ source: String) -> [Block] {
        let unwrapped = stripOuterMarkdownFence(source)
        let lines = unwrapped.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        var blocks: [Block] = []
        var inCodeBlock = false
        var codeLang = ""
        var codeLines: [String] = []
        var paragraphBuffer: [String] = []

        func flushParagraph() {
            guard !paragraphBuffer.isEmpty else { return }
            blocks.append(.paragraph(paragraphBuffer.joined(separator: "\n")))
            paragraphBuffer.removeAll()
        }

        for rawLine in lines {
            let trimmed = rawLine.trimmingCharacters(in: .whitespaces)

            if trimmed.hasPrefix("```") {
                flushParagraph()
                if inCodeBlock {
                    blocks.append(.codeBlock(codeLang, codeLines.joined(separator: "\n")))
                    codeLines.removeAll()
                    codeLang = ""
                    inCodeBlock = false
                } else {
                    inCodeBlock = true
                    codeLang = String(trimmed.dropFirst(3)).trimmingCharacters(in: .whitespaces)
                }
                continue
            }

            if inCodeBlock {
                codeLines.append(rawLine)
                continue
            }

            if trimmed.isEmpty {
                flushParagraph()
                continue
            }

            if trimmed == "---" || trimmed == "***" || trimmed == "___" {
                flushParagraph()
                blocks.append(.divider)
                continue
            }

            if trimmed.hasPrefix("### ") {
                flushParagraph()
                blocks.append(.heading(3, String(trimmed.dropFirst(4))))
                continue
            }
            if trimmed.hasPrefix("## ") {
                flushParagraph()
                blocks.append(.heading(2, String(trimmed.dropFirst(3))))
                continue
            }
            if trimmed.hasPrefix("# ") {
                flushParagraph()
                blocks.append(.heading(1, String(trimmed.dropFirst(2))))
                continue
            }

            if trimmed.hasPrefix("> ") || trimmed == ">" {
                flushParagraph()
                let content = trimmed.hasPrefix("> ") ? String(trimmed.dropFirst(2)) : ""
                blocks.append(.blockquote(content))
                continue
            }

            if trimmed.hasPrefix("- ") || trimmed.hasPrefix("* ") {
                flushParagraph()
                blocks.append(.bullet(String(trimmed.dropFirst(2))))
                continue
            }

            if let dotIdx = trimmed.firstIndex(of: "."),
               dotIdx > trimmed.startIndex,
               trimmed[..<dotIdx].allSatisfy(\.isNumber) {
                let afterDot = trimmed.index(after: dotIdx)
                if afterDot < trimmed.endIndex, trimmed[afterDot] == " " {
                    flushParagraph()
                    let num = String(trimmed[..<dotIdx])
                    let content = String(trimmed[trimmed.index(after: afterDot)...])
                    blocks.append(.numbered(num, content))
                    continue
                }
            }

            paragraphBuffer.append(rawLine)
        }

        if inCodeBlock && !codeLines.isEmpty {
            blocks.append(.codeBlock(codeLang, codeLines.joined(separator: "\n")))
        }
        flushParagraph()
        return blocks
    }
}
