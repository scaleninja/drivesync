import SwiftUI

/// An ⓘ button that explains an option: what it does, and the dsync flag behind it.
struct InfoTip: View {
    let title: LocalizedStringKey
    let detail: LocalizedStringKey
    /// The dsync command-line flag this option maps to, shown verbatim.
    var flag: String?
    var extra: LocalizedStringKey?

    @State private var isPresented = false

    var body: some View {
        Button {
            isPresented = true
        } label: {
            Image(systemName: "info.circle")
                .foregroundStyle(.secondary)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text("About this option", comment: "Accessibility label for the ⓘ button next to a sync option"))
        .popover(isPresented: $isPresented, arrowEdge: .bottom) {
            VStack(alignment: .leading, spacing: 8) {
                Text(title).font(.headline)
                Text(detail)
                    .fixedSize(horizontal: false, vertical: true)
                if let extra {
                    Text(extra)
                        .fixedSize(horizontal: false, vertical: true)
                        .foregroundStyle(.secondary)
                }
                if let flag {
                    Divider()
                    HStack(spacing: 6) {
                        Text("dsync option", comment: "Label before a command-line flag such as --delete")
                            .foregroundStyle(.secondary)
                        Text(verbatim: flag)
                            .font(.system(.callout, design: .monospaced))
                            .textSelection(.enabled)
                    }
                    .font(.callout)
                }
            }
            .padding(14)
            .frame(width: 340)
        }
    }
}
