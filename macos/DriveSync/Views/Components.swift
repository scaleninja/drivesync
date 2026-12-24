import SwiftUI
import UniformTypeIdentifiers

extension PlanKind {
    var color: Color {
        switch self {
        case .add: return .green
        case .modify: return .blue
        case .delete: return .red
        case .skip: return .secondary
        case .conflict: return .orange
        case .error: return .red
        case .remoteOnly: return .purple
        }
    }
}

struct KindBadge: View {
    let kind: PlanKind
    let mode: SyncMode

    var body: some View {
        Label(kind.title(for: mode), systemImage: kind.systemImage)
            .font(.caption.weight(.semibold))
            .foregroundStyle(kind.color)
            .labelStyle(.titleAndIcon)
    }
}

struct StatusLabel: View {
    let status: EntryStatus

    var body: some View {
        switch status {
        case .pending:
            EmptyView()
        case .done(let verb):
            Label(verb, systemImage: "checkmark.circle.fill")
                .foregroundStyle(.green)
        case .failed(let reason):
            Label("failed", systemImage: "xmark.circle.fill")
                .foregroundStyle(.red)
                .help(reason)
        case .skipped(let reason):
            Label("skipped", systemImage: "minus.circle")
                .foregroundStyle(.secondary)
                .help(reason)
        case .gone:
            Label("already gone", systemImage: "checkmark.circle")
                .foregroundStyle(.secondary)
        }
    }
}

struct SummaryChip: View {
    let text: String
    let color: Color
    var systemImage: String? = nil

    var body: some View {
        HStack(spacing: 4) {
            if let systemImage { Image(systemName: systemImage) }
            Text(text)
        }
        .font(.callout.weight(.medium))
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(color.opacity(0.14), in: Capsule())
        .foregroundStyle(color)
    }
}

struct InfoBox: View {
    enum Style { case info, warning, success, error }

    let style: Style
    let text: String

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: symbol)
                .foregroundStyle(color)
            Text(text)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
            Spacer(minLength: 0)
        }
        .padding(10)
        .background(color.opacity(0.1), in: RoundedRectangle(cornerRadius: 8))
    }

    private var symbol: String {
        switch style {
        case .info: return "info.circle.fill"
        case .warning: return "exclamationmark.triangle.fill"
        case .success: return "checkmark.circle.fill"
        case .error: return "xmark.octagon.fill"
        }
    }

    private var color: Color {
        switch style {
        case .info: return .blue
        case .warning: return .orange
        case .success: return .green
        case .error: return .red
        }
    }
}

/// Raw dsync output, monospaced, auto-scrolling to the newest line.
struct LogView: View {
    let lines: [LogLine]

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 1) {
                    ForEach(lines) { line in
                        Text(line.text)
                            .font(.system(.caption, design: .monospaced))
                            .foregroundStyle(line.isError ? Color.red : Color.primary)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .id(line.id)
                    }
                }
                .padding(8)
            }
            .background(Color(nsColor: .textBackgroundColor))
            .onChange(of: lines.count) {
                if let last = lines.last { proxy.scrollTo(last.id, anchor: .bottom) }
            }
        }
    }
}

extension NSOpenPanel {
    @MainActor
    static func chooseFolder(title: String, message: String) -> URL? {
        let panel = NSOpenPanel()
        panel.title = title
        panel.message = message
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = String(localized: "Choose", comment: "Open panel button that confirms a folder choice")
        return panel.runModal() == .OK ? panel.url : nil
    }

    @MainActor
    static func chooseFile(title: String, message: String, allowedExtensions: [String]) -> URL? {
        let panel = NSOpenPanel()
        panel.title = title
        panel.message = message
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = false
        if !allowedExtensions.isEmpty {
            panel.allowedContentTypes = allowedExtensions.compactMap { UTType(filenameExtension: $0) }
        }
        return panel.runModal() == .OK ? panel.url : nil
    }
}
