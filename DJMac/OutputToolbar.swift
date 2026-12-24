import DJAudio
import DJCore
import DJMIDI
import SwiftUI
import UniformTypeIdentifiers

/// Output devices, headphone blend and headphone volume.
struct OutputToolbar: ToolbarContent {
    let dj: DJController
    let hub: ControllerHub

    var body: some ToolbarContent {
        ToolbarItemGroup(placement: .navigation) {
            Button {
                if dj.recordingURL != nil {
                    dj.stopRecording()
                } else {
                    let panel = NSSavePanel()
                    panel.allowedContentTypes = [.wav]
                    panel.nameFieldStringValue = "DJ Mix " + Date.now.formatted(.iso8601).replacingOccurrences(of: ":", with: "-") + ".wav"
                    panel.prompt = "Record"
                    panel.begin { response in
                        if response == .OK, let url = panel.url { dj.startRecording(to: url) }
                    }
                }
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: dj.recordingURL == nil ? "record.circle" : "stop.circle.fill")
                        .foregroundStyle(.red)
                    if dj.recordingURL != nil {
                        Text(Duration.seconds(dj.recordedSeconds), format: .time(pattern: .hourMinuteSecond))
                            .monospacedDigit()
                    } else { Text("REC") }
                }
            }
            .help(dj.recordingURL.map { "Stop recording \($0.lastPathComponent)" } ?? "Record the main mix to stereo WAV")
            .accessibilityLabel(dj.recordingURL == nil ? "Record main mix" : "Stop recording")
            Toggle(isOn: Binding(get: { dj.stemsEnabled }, set: { dj.setStemsEnabled($0) })) {
                HStack(spacing: 5) {
                    SwitchMark(on: dj.stemsEnabled)
                    Text("Stems")
                }
            }
            .toggleStyle(.button)
            .help("Show stem controls for this session. Turning off cancels separation and restores both decks.")
        }
        ToolbarItemGroup(placement: .primaryAction) {
            ControllerStatus(hub: hub)
            menu("Main output", icon: "hifispeaker", choice: dj.mainOutput, active: dj.outputs.main,
                 none: "System Default") { dj.send(.setMainOutput($0)) }
            slider("Vol", nil, value: dj.mainVolume, help: "Main volume") { dj.send(.setMainVolume($0)) }
            menu("Headphones", icon: "headphones", choice: dj.headphoneOutput, active: dj.outputs.headphones,
                 none: "Off") { dj.send(.setHeadphoneOutput($0)) }
            if dj.outputs.headphones != nil {
                slider("Cue", "Main", value: dj.headphoneMix,
                       help: "Headphone blend: cued decks on the left, main mix on the right") {
                    dj.send(.setHeadphoneMix($0))
                }
                slider("Vol", nil, value: dj.headphoneVolume, help: "Headphone volume") {
                    dj.send(.setHeadphoneVolume($0))
                }
            }
        }
    }

    private func menu(
        _ title: String, icon: String, choice: String?, active: String?, none: String,
        onChoose: @escaping @MainActor (String?) -> Void
    ) -> some View {
        let devices = dj.outputs.devices
        let name = devices.first { $0.id == active }?.name ?? (choice == nil ? none : "Not connected")
        return Menu {
            Picker(title, selection: Binding(get: { choice }, set: { onChoose($0) })) {
                Text(none).tag(String?.none)
                ForEach(devices) { Text($0.name).tag(String?.some($0.id)) }
                if let choice, !devices.contains(where: { $0.id == choice }) {
                    Text("Not connected").tag(String?.some(choice))
                }
            }
            .pickerStyle(.inline)
        } label: {
            Label(name, systemImage: icon).labelStyle(.titleAndIcon)
        }
        .help(title)
    }

    private func slider(
        _ low: String, _ high: String?, value: Double, help: String, onChange: @escaping @MainActor (Double) -> Void
    ) -> some View {
        HStack(spacing: 6) {
            Text(low)
            Slider(value: Binding(get: { value }, set: { onChange($0) }), in: 0...1).controlSize(.small).frame(width: 80)
            if let high { Text(high) }
        }
        .font(.system(size: 11))
        .foregroundStyle(.secondary)
        .padding(.horizontal, 8)
        .help(help)
    }
}
