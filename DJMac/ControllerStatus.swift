import DJMIDI
import SwiftUI

/// Shows whether the controller is connected. Click to see what it sends.
struct ControllerStatus: View {
    let hub: ControllerHub
    @State private var isOpen = false

    var body: some View {
        Button { isOpen.toggle() } label: {
            Label(hub.connected ?? "No controller", systemImage: "slider.vertical.3").labelStyle(.titleAndIcon)
        }
        .help("DJ controller")
        .popover(isPresented: $isOpen) {
            VStack(alignment: .leading, spacing: 10) {
                Text(hub.connected ?? "No controller").font(.headline)
                if hub.connected == nil {
                    Text("Plug in a Numark DJ2GO2 or DJ2GO2 Touch. It connects by itself.").foregroundStyle(.secondary)
                } else if hub.log.isEmpty {
                    Text("Press or turn anything to see what it does.").foregroundStyle(.secondary)
                }
                ForEach(hub.log) { entry in
                    HStack {
                        Text(String(format: "%02X %02X %02X", entry.message.status, entry.message.number, entry.message.value))
                            .monospaced()
                        Text(entry.action ?? "Not used").foregroundStyle(entry.action == nil ? .red : .primary)
                    }
                }
            }
            .frame(width: 300, alignment: .leading)
            .padding(16)
            .onAppear { hub.isMonitoring = true }
            .onDisappear { hub.isMonitoring = false }
        }
    }
}
