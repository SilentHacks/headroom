import SwiftUI

struct MenuBarOrderView: View {
    @Bindable var monitor: Monitor
    let demo: Bool
    let finish: () -> Void
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Menu bar order").font(.title2.bold())
            Text("Drag accounts to set their order in the menu bar. The menu lists services in the same order.")
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            List {
                ForEach(monitor.entries) { entry in
                    HStack(spacing: 10) {
                        Image(systemName: "line.3.horizontal").foregroundStyle(.tertiary)
                        ProviderIcon(provider: entry.account.provider).frame(width: 20, height: 20)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(entry.displayName).lineLimit(1)
                            Text(entry.account.provider.title).font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 8)
                        Toggle("Show in menu bar", isOn: Binding(get: { entry.account.showInMenuBar }, set: { visible in
                            perform { try monitor.setMenuBarVisibility(entry.id, visible: visible) }
                        })).labelsHidden().toggleStyle(.switch).controlSize(.small).disabled(demo)
                    }
                    .padding(.vertical, 3)
                    .opacity(entry.account.showInMenuBar ? 1 : 0.5)
                    .accessibilityIdentifier("menuBarOrder-\(entry.id)")
                }
                .onMove { source, destination in
                    perform { try monitor.moveAccounts(fromOffsets: source, toOffset: destination) }
                }
            }
            .listStyle(.bordered(alternatesRowBackgrounds: true))
            .frame(height: min(400, max(120, CGFloat(monitor.entries.count) * 44 + 12)))
            if let error { UsageWarning(message: error) }
            HStack {
                Spacer()
                Button("Done", action: finish).keyboardShortcut(.defaultAction)
            }
        }.padding(24).frame(width: 440)
    }

    private func perform(_ action: () throws -> Void) {
        do { try action(); error = nil }
        catch { self.error = (error as? MonitorError)?.localizedDescription ?? "Could not update local account storage." }
    }
}
