import DJMIDI
import SwiftUI

/// Shows whether the controller is connected. Click to see what it sends.
struct ControllerStatus: View {
    let hub: ControllerHub
    @State private var isOpen = false
    @State private var showCheck = false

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
                } else {
                    Picker("Monitor", selection: $showCheck) {
                        Text("Messages").tag(false)
                        Text("Input check").tag(true)
                    }.pickerStyle(.segmented).labelsHidden()
                    if showCheck {
                        InputCheckView(check: hub.check, reset: hub.resetMonitor)
                    } else {
                        if hub.log.isEmpty {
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
                }
            }
            .frame(width: showCheck ? 420 : 320, alignment: .leading)
            .padding(16)
            .onAppear { hub.isMonitoring = true }
            .onDisappear { hub.isMonitoring = false }
        }
    }
}

struct InputCheckView: View {
    let check: InputCheck
    let reset: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("\(check.count) of \(InputCheck.total) inputs received").monospacedDigit()
                Spacer()
                Button("Reset", action: reset).controlSize(.small)
            }
            Text("Controls are live. Use test tracks. Clear removes saved cues.")
                .foregroundStyle(.orange).font(.callout)
            ScrollView {
                VStack(spacing: 4) {
                    ForEach(InputCheck.groups, id: \.label) { group in
                        HStack(spacing: 5) {
                            Text(group.label).frame(width: 92, alignment: .leading)
                            ForEach(group.controls.indices, id: \.self) { i in
                                let done = check.received(group, at: i)
                                HStack(spacing: 3) {
                                    if done { Image(systemName: "checkmark") }
                                    Text(group.controls[i])
                                }
                                .font(.caption).lineLimit(1)
                                .frame(maxWidth: .infinity, minHeight: 19)
                                .foregroundStyle(done ? Color.mint : .secondary)
                                .background((done ? Color.mint : .secondary).opacity(0.13), in: RoundedRectangle(cornerRadius: 4))
                                .accessibilityElement(children: .ignore)
                                .accessibilityLabel(group.label + " " + group.controls[i])
                                .accessibilityValue(done ? "Received" : "Waiting")
                            }
                        }
                    }
                }
            }.frame(height: 365)
            Text("Turn jogs and Browse both ways. Press and release Cue and Touch. Move faders and knobs. Check lights and audio separately.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }
}
