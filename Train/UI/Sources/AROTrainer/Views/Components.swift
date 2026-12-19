import SwiftUI
import AppKit

// Content-layer building blocks. Per the HIG, Liquid Glass stays on the
// navigation layer (sidebar, toolbar, floating controls); content uses
// standard fills so it reads as content.

struct Card<Content: View>: View {
    var title: String?
    var symbol: String?
    var trailing: AnyView?
    @ViewBuilder var content: Content

    init(_ title: String? = nil, symbol: String? = nil, trailing: AnyView? = nil, @ViewBuilder content: () -> Content) {
        self.title = title
        self.symbol = symbol
        self.trailing = trailing
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if title != nil || trailing != nil {
                HStack(alignment: .firstTextBaseline) {
                    if let title {
                        if let symbol {
                            Label(title, systemImage: symbol).font(.headline)
                        } else {
                            Text(title).font(.headline)
                        }
                    }
                    Spacer()
                    trailing
                }
            }
            content
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.background.secondary, in: .rect(cornerRadius: 16, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(.separator.opacity(0.5), lineWidth: 0.5)
        }
    }
}

struct StatTile: View {
    let title: String
    let value: String
    var caption: String? = nil
    var symbol: String
    var tint: Color = .accentColor

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label(title, systemImage: symbol)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .labelStyle(TintedIconLabelStyle(tint: tint))
            Text(value)
                .font(.system(.title, design: .rounded).weight(.semibold))
                .monospacedDigit()
                .contentTransition(.numericText())
                .lineLimit(1)
                .minimumScaleFactor(0.6)
            if let caption {
                Text(caption).font(.caption).foregroundStyle(.secondary).lineLimit(2)
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, minHeight: 110, alignment: .topLeading)
        .background(.background.secondary, in: .rect(cornerRadius: 16, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(.separator.opacity(0.5), lineWidth: 0.5)
        }
        .accessibilityElement(children: .combine)
    }
}

struct TintedIconLabelStyle: LabelStyle {
    let tint: Color
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 6) {
            configuration.icon.foregroundStyle(tint)
            configuration.title
        }
    }
}

struct StatusGlyph: View {
    let status: StageStatus

    var body: some View {
        Group {
            if status == .running {
                ProgressView().controlSize(.mini)
            } else {
                Image(systemName: status.symbol)
                    .foregroundStyle(status.color)
                    .symbolRenderingMode(.hierarchical)
            }
        }
        .frame(width: 16, height: 16)
        .accessibilityLabel(status.title)
    }
}

struct StatusPill: View {
    let status: StageStatus

    var body: some View {
        HStack(spacing: 5) {
            StatusGlyph(status: status)
            Text(status.title)
        }
        .font(.callout.weight(.medium))
        .padding(.horizontal, 10)
        .padding(.vertical, 4)
        .background(status.color.opacity(0.14), in: .capsule)
    }
}

struct Tag: View {
    let text: String
    var color: Color = .secondary
    var symbol: String? = nil

    var body: some View {
        HStack(spacing: 4) {
            if let symbol { Image(systemName: symbol) }
            Text(text).lineLimit(1)
        }
        .font(.caption.weight(.medium))
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .foregroundStyle(color == .secondary ? Color.secondary : color)
        .background((color == .secondary ? Color.gray : color).opacity(0.13), in: .capsule)
    }
}

struct KeyValueGrid: View {
    let rows: [(String, String)]

    var body: some View {
        Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 6) {
            ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                GridRow {
                    Text(row.0).foregroundStyle(.secondary)
                    Text(row.1).textSelection(.enabled).monospacedDigit()
                }
            }
        }
        .font(.callout)
    }
}

struct EmptyHint: View {
    let title: String
    let symbol: String
    var message: String? = nil

    var body: some View {
        ContentUnavailableView {
            Label(title, systemImage: symbol)
        } description: {
            if let message { Text(message) }
        }
    }
}

/// A soft wash of colour at the top of a detail page, extended under the
/// floating sidebar (the HIG's background-extension pattern).
struct HeroBackground: View {
    var tint: Color

    var body: some View {
        LinearGradient(colors: [tint.opacity(0.22), tint.opacity(0.06), .clear],
                       startPoint: .top, endPoint: .bottom)
            .frame(height: 260)
            .frame(maxHeight: .infinity, alignment: .top)
            .backgroundExtensionEffect()
            .ignoresSafeArea()
            .allowsHitTesting(false)
    }
}

/// Text with ``` fences rendered as code blocks and inline Markdown elsewhere.
struct RichText: View {
    let text: String
    var codeChecks: [CodeCheck] = []

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(Array(segments.enumerated()), id: \.offset) { _, seg in
                if seg.isCode {
                    CodeBlock(code: seg.text, language: seg.language,
                              check: codeChecks.first { $0.code == seg.text.trimmingCharacters(in: .whitespacesAndNewlines) })
                } else if !seg.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    Text(markdown(seg.text))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
    }

    private struct Segment { let text: String; let isCode: Bool; let language: String }

    private var segments: [Segment] {
        let parts = text.components(separatedBy: "```")
        return parts.enumerated().map { i, part in
            guard i % 2 == 1 else { return Segment(text: part, isCode: false, language: "") }
            let first = part.prefix { $0 != "\n" }
            let lang = first.trimmingCharacters(in: .whitespaces)
            let isLangLine = !lang.isEmpty && !lang.contains(" ") && !lang.contains("(")
            let body = isLangLine ? String(part.drop { $0 != "\n" }.dropFirst()) : part
            return Segment(text: body.trimmingCharacters(in: .newlines), isCode: true, language: isLangLine ? lang : "")
        }
    }

    private func markdown(_ s: String) -> AttributedString {
        (try? AttributedString(markdown: s.trimmingCharacters(in: .whitespacesAndNewlines),
                               options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)))
            ?? AttributedString(s)
    }
}

struct CodeBlock: View {
    let code: String
    var language: String = ""
    var check: CodeCheck? = nil
    @State private var showDiagnostics = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Text(language.isEmpty ? "code" : language)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                Spacer()
                if let check {
                    Button {
                        showDiagnostics.toggle()
                    } label: {
                        Label(check.passed ? "aro check passed" : "aro check failed",
                              systemImage: check.passed ? "checkmark.seal.fill" : "xmark.seal.fill")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(check.passed ? .green : .red)
                    }
                    .buttonStyle(.plain)
                    .help("Show the diagnostics")
                }
                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(code, forType: .string)
                } label: {
                    Image(systemName: "doc.on.doc")
                }
                .buttonStyle(.borderless)
                .help("Copy")
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            Divider()
            ScrollView(.horizontal) {
                Text(code)
                    .font(.system(.callout, design: .monospaced))
                    .textSelection(.enabled)
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            if showDiagnostics, let check {
                Divider()
                Text(check.diagnostics.isEmpty ? "No output." : check.diagnostics)
                    .font(.caption.monospaced())
                    .foregroundStyle(check.passed ? Color.secondary : Color.red)
                    .textSelection(.enabled)
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .background(.quaternary.opacity(0.5), in: .rect(cornerRadius: 10, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(check.map { $0.passed ? Color.green : Color.red }?.opacity(0.4) ?? Color.clear, lineWidth: 1)
        }
    }
}
