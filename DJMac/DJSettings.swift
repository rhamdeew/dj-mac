import DJAudio
import DJCore
import SwiftUI

struct DJSettings: View {
    let dj: DJController
    @State private var usage = "Checking…"
    @State private var confirmClear = false
    @State private var busy = false

    var body: some View {
        Form {
            Section("Audio") {
                output("Main", selection: dj.mainOutput, fallback: "System Default") { dj.send(.setMainOutput($0)) }
                Slider(value: Binding(get: { dj.mainVolume }, set: { dj.send(.setMainVolume($0)) })) {
                    Text("Main volume")
                }
                output("Headphones", selection: dj.headphoneOutput, fallback: "Off") { dj.send(.setHeadphoneOutput($0)) }
                Slider(value: Binding(get: { dj.headphoneVolume }, set: { dj.send(.setHeadphoneVolume($0)) })) {
                    Text("Headphone volume")
                }
            }
            Section("Automix") {
                Stepper("Default play time    \(Int(dj.defaultPlaySeconds)) s",
                        value: Binding(get: { dj.defaultPlaySeconds }, set: { dj.setDefaultPlaySeconds($0) }),
                        in: 15...3600, step: 15)
                Text("Applies to upcoming tracks unless the agent specifies a duration.")
                    .font(.caption).foregroundStyle(.secondary)
                Toggle("Effects between transitions", isOn: Binding(get: { dj.autoEffects }, set: { dj.setAutoEffects($0) }))
                Slider(value: Binding(get: { dj.accentStrength }, set: { dj.setAccentStrength($0) }), in: 0.1...1) {
                    Text("Effect depth")
                }.disabled(!dj.autoEffects)
            }
            Section("Display") {
                Toggle("Keep screen on while playing",
                       isOn: Binding(get: { dj.keepsScreenAwake }, set: { dj.setKeepsScreenAwake($0) }))
            }
            Section("Stem storage") {
                Picker("Cache limit", selection: Binding(get: { dj.stemCache.byteLimit >> 30 }, set: { size in
                    dj.setStemCacheLimit(size)
                    Task { await updateCache(trim: dj.stemCache.byteLimit) }
                })) {
                    ForEach([1, 2, 4, 8, 16], id: \.self) { Text("\($0) GiB").tag($0) }
                }
                HStack {
                    Text(usage).foregroundStyle(.secondary)
                    Spacer()
                    Button("Clear Cache…") { confirmClear = true }
                }
                Text("Lowering the limit removes the least recently used stems first.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            .disabled(busy || dj.hasPendingStemJobs)
        }
        .formStyle(.grouped)
        .frame(width: 465, height: 690)
        .task(id: dj.hasPendingStemJobs) {
            if !dj.hasPendingStemJobs { await updateCache() }
        }
        .confirmationDialog("Clear all cached stems?", isPresented: $confirmClear) {
            Button("Clear Cache", role: .destructive) { Task { await updateCache(trim: 0) } }
        } message: {
            Text("Original tracks and stems already loaded on decks will stay available.")
        }
    }

    private func output(_ name: String, selection: String?, fallback: String, change: @escaping @MainActor (String?) -> Void) -> some View {
        Picker(name, selection: Binding(get: { selection }, set: { change($0) })) {
            Text(fallback).tag(String?.none)
            ForEach(dj.outputs.devices) { Text($0.name).tag(Optional($0.id)) }
            if let selection, !dj.outputs.devices.contains(where: { $0.id == selection }) {
                Text("Not connected").tag(Optional(selection))
            }
        }
    }

    private func updateCache(trim: Int? = nil) async {
        busy = true
        defer { busy = false }
        let cache = dj.stemCache
        do {
            let bytes = try await Task.detached(priority: .utility) {
                if let trim { try cache.trim(to: trim) }
                return try cache.usage()
            }.value
            usage = ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .binary) + " cached"
        } catch { usage = error.localizedDescription }
    }
}
