import SwiftUI

struct KnotBarSettingsView: View {
    @ObservedObject var store: KnotBarSettingsStore
    @ObservedObject private var controller = KnotBarController.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            VStack(alignment: .leading, spacing: 5) {
                Text("Knot Bar")
                    .font(.title2.weight(.semibold))
                Text("Keep less-used menu bar items out of the way.")
                    .foregroundStyle(.secondary)
            }

            VStack(alignment: .leading, spacing: 16) {
                Toggle("Enable Knot Bar", isOn: enabledBinding)
                    .fontWeight(.medium)

                Divider()

                HStack(spacing: 12) {
                    Label(stateTitle, systemImage: controller.isCollapsed ? "eye.slash" : "eye")
                        .foregroundStyle(.secondary)

                    Spacer()

                    Button(controller.willReveal ? "Reveal Items" : "Hide Items") {
                        controller.toggle()
                    }
                    .disabled(!store.isEnabled)
                }

                Divider()
                VStack(alignment: .leading, spacing: 12) {
                    HStack {
                        Toggle("Automatically hide items after", isOn: Binding(
                            get: { store.isAutoHide }, set: { store.setAutoHide($0) }
                        ))
                        Stepper("\(Int(store.autoHideDelay)) seconds", value: Binding(
                            get: { store.autoHideDelay }, set: { store.setAutoHideDelay($0) }
                        ), in: 3...60, step: 1)
                        .monospacedDigit()
                        .disabled(!store.isAutoHide)
                    }
                    Toggle("Reveal items when hovering over the menu bar", isOn: Binding(
                        get: { store.revealOnHover }, set: { store.setRevealOnHover($0) }
                    ))
                }
                .disabled(!store.isEnabled)
            }
            .padding(16)
            .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 12))

            Label {
                Text(controller.usesMacOS27Compatibility
                     ? "Hold ⌘ and drag items you want to hide to the left of Knot Bar’s chevron."
                     : "Hold ⌘ and drag items you want to hide to the left of Knot Bar’s separator. Keep the chevron on the right.")
            } icon: {
                Image(systemName: "command")
            }
            .font(.callout)
            .foregroundStyle(.secondary)

            if let message = controller.compatibilityMessage {
                Label(message, systemImage: "exclamationmark.triangle")
                    .font(.callout)
                    .foregroundStyle(.orange)
            } else if controller.usesMacOS27Compatibility {
                Text("Uses the macOS 27 compatibility mode. System status items stay visible.")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            }

            Spacer()
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var stateTitle: String {
        switch controller.state {
        case .revealed: "Items visible"
        case .collapsing: "Hiding items…"
        case .collapsed: "Items hidden"
        }
    }

    private var enabledBinding: Binding<Bool> {
        Binding(get: { store.isEnabled }, set: { store.setEnabled($0) })
    }
}
