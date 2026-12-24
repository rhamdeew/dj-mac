import DJAudio
import DJCore
import DJLibrary
import DJMIDI
import DJRemote
import SwiftUI

@main
struct DJMacApp: App {
    @NSApplicationDelegateAdaptor(QuitDelegate.self) private var quitDelegate
    @State private var dj: DJController?
    @State private var hub: ControllerHub?
    @State private var agents: AgentServer?
    @State private var didStartAgents = false
    @State private var startupError: String?

    init() {
        do {
            // `-libraryPath /tmp/test.sqlite` runs against a separate library.
            let library = try UserDefaults.standard.string(forKey: "libraryPath").map(Library.init(path:)) ?? .standard()
            let dj = DJController(engine: try MixEngine(), library: library, settings: .standard)
            _dj = State(initialValue: dj)
            _agents = State(initialValue: AgentServer(dj: dj))
            _hub = State(initialValue: ControllerHub(dj: dj))
        } catch {
            _startupError = State(initialValue: error.localizedDescription)
        }
    }

    var body: some Scene {
        Window("DJ Mac", id: "main") {
            Group {
                if let dj, let hub {
                    MixView(dj: dj).toolbar { OutputToolbar(dj: dj, hub: hub) }.onAppear {
                        quitDelegate.dj = dj
                        Task.detached(priority: .utility) { StemCache.standard.cleanInterruptedJobs() }
                        dj.start()
                        hub.start()
                        startAgents()
                        loadFromArguments(dj)
                    }
                    .onDisappear {
                        dj.stopRecording()
                        dj.setStemsEnabled(false)
                    }
                    .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in
                        dj.stopRecording()
                        dj.setStemsEnabled(false)
                    }
                    .alert("Recording error", isPresented: Binding(
                        get: { dj.recordingError != nil }, set: { if !$0 { dj.recordingError = nil } }
                    )) { Button("OK") {} } message: { Text(dj.recordingError ?? "") }
                } else {
                    ContentUnavailableView(
                        "DJ Mac could not start", systemImage: "exclamationmark.triangle", description: Text(startupError ?? ""))
                }
            }
            .frame(minWidth: 940, minHeight: 820)
            .preferredColorScheme(.dark)
        }
        .defaultSize(width: 1160, height: 940)
        Settings {
            if let dj { DJSettings(dj: dj) }
        }
    }

    /// Mixing by hand works without it, so a failure is only logged.
    private func startAgents() {
        guard !didStartAgents else { return }
        didStartAgents = true
        do { try agents?.start() } catch { NSLog("Agents can't connect: %@", error.localizedDescription) }
    }

    /// `DJMac -deckA /path/one.mp3 -deckB /path/two.mp3`
    private func loadFromArguments(_ dj: DJController) {
        for (key, deck) in [("deckA", DeckID.a), ("deckB", .b)] {
            if let path = UserDefaults.standard.string(forKey: key) {
                dj.send(.load(deck, URL(filePath: path)))
            }
        }
    }
}

/// Keep the main run loop alive while the worker is terminating and its temporary files are removed.
@MainActor
private final class QuitDelegate: NSObject, NSApplicationDelegate {
    weak var dj: DJController?

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let dj, dj.hasPendingStemJobs else { return .terminateNow }
        Task {
            await dj.shutdownStems()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
}
