import SwiftUI

/// Interactive breadcrumb trail for navigating between the root agent session
/// and any drilled-in subagent or Swarm worker transcript.
struct AgentSubagentBreadcrumb: View {
    let items: [AgentBreadcrumbItem]
    let onSelect: (String?) -> Void

    private var isDrilledIn: Bool { items.count > 1 }

    var body: some View {
        HStack(spacing: 4) {
            if isDrilledIn {
                Button {
                    onSelect(nil)
                } label: {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(MactermTheme.fgMuted)
                        .frame(width: 20, height: 20)
                        .background(MactermTheme.surface, in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                }
                .buttonStyle(AgentCardButtonStyle())
                .help(String(localized: "Back to parent session (Esc)"))
            }

            ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                let isLast = index == items.count - 1
                if index > 0 {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(MactermTheme.fgDim)
                }

                if isLast {
                    Text(verbatim: item.title)
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(MactermTheme.fg)
                        .lineLimit(1)
                        .truncationMode(.tail)
                } else {
                    Button {
                        onSelect(item.subagentID)
                    } label: {
                        Text(verbatim: item.title)
                            .font(.system(size: 12.5, weight: .medium))
                            .foregroundStyle(MactermTheme.fgMuted)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    .buttonStyle(.plain)
                    .help(String(localized: "Return to \(item.title)"))
                }
            }
        }
    }
}
