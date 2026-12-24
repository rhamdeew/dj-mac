import DJLink
import Foundation
import MCP

// Agents start this program and speak MCP over stdio. It passes every tool call to the running app.

func number(_ description: String) -> Value { ["type": "number", "description": .string(description)] }
func integer(_ description: String) -> Value { ["type": "integer", "description": .string(description)] }

func schema(_ properties: [String: Value] = [:], required: [Value] = []) -> Value {
    ["type": "object", "properties": .object(properties), "required": .array(required), "additionalProperties": false]
}

let trackID = integer("Id from search_library")

let tools = [
    Tool(
        name: "get_state",
        description: """
        Decks, queue, tracks already played, and who controls the mix (agent, user or idle). next_transition and \
        latest_transition show what the app really does: style, beats, tempo change, whether the keys match, and the \
        times described in queue_track. next_transition appears once the track has loaded, a moment after queueing.
        """,
        inputSchema: schema(), annotations: [.readOnly(true)]),
    Tool(
        name: "search_library",
        description: """
        Finds tracks by title, artist, album, BPM and harmonic compatibility. Results include key, camelot, genre and energy (1–10) when known. \
        For a long blend, try compatible_with using the last planned track ID and a close BPM range. If no match fits, \
        retry without compatible_with and use shorter transitions (16 beats) for distant keys.
        """,
        inputSchema: schema([
            "query": ["type": "string"], "min_bpm": number("Lowest BPM"), "max_bpm": number("Highest BPM"),
            "min_energy": integer("Minimum estimated energy, 1 to 10"),
            "max_energy": integer("Maximum estimated energy, 1 to 10"),
            "compatible_with": integer("Track ID. Return other tracks with the same, relative or neighboring Camelot key. Excludes unknown keys."),
            "limit": integer("Most tracks to return, 50 by default, 200 at most"),
        ]), annotations: [.readOnly(true)]),
    Tool(
        name: "get_track",
        description: """
        Shape of a track. sections lists its parts in order: when each starts, its kind (intro, main, breakdown, outro), \
        what changes there (bass, mids, highs, new harmony) and how strong bass, mids and highs are, 0-10 compared to the \
        rest of the track. vocals (0-10) appears if stems were prepared. Also drops, breakdowns and hot cues. Times are \
        in seconds and fit leave_at and land_at of queue_track. All of it is estimated from the audio.
        """,
        inputSchema: schema(["track_id": trackID], required: ["track_id"]), annotations: [.readOnly(true)]),
    Tool(
        name: "queue_track",
        description: """
        Adds a track to the end of the set with the transition into it. The app plays each track for about play_seconds, \
        leaves it on a phrase, skips the new track's intro and lands its drop on the handover, all on the beat. If nothing \
        is playing, the first track starts right away. blend, bass_swap, filter and loop_roll need tempos within 12%, where \
        half and double tempo count as equal; tempo_ride works within 25%; auto, echo and cut work with any tempo.
        """,
        inputSchema: schema([
            "track_id": trackID,
            "style": [
                "type": "string", "enum": ["auto", "bass_swap", "filter", "loop_roll", "tempo_ride", "blend", "echo", "cut"],
                "description": """
                auto (default): keeps the beat going, by bass_swap, filter or tempo_ride. Prefer it. bass_swap: new track slips in without bass, then takes \
                the bass. filter: they trade the bass, then the old track thins out. loop_roll: old track stutters in a shrinking \
                loop, then the drop. tempo_ride: old track glides to the new tempo, then trades the bass. blend: slow fade. \
                These break the flow, so only use them when asked or if tempos are over 25% apart: loop_roll, echo (old track \
                echoes away under the drop), cut (instant).
                """,
            ],
            "play_seconds": number("About how long THIS track plays before the next takes over. Defaults to the app setting, initially 90"),
            "beats": integer("Transition length, 4 to 128. Default 32; 16 for loop_roll, 8 for echo"),
            "leave_at": number("Seconds into the PREVIOUS track where this one takes over, such as the start of its breakdown or outro. Overrides its play_seconds"),
            "land_at": number("Seconds into THIS track that fall on that moment, such as a section where the bass comes in. The app starts the track early enough"),
            "start_at": number("Instead of leave_at: seconds into the PREVIOUS track where the transition starts. Overrides its play_seconds"),
            "entry_at": number("Instead of land_at: seconds into THIS track where it comes in. Default: so that its drop lands on the handover"),
        ], required: ["track_id"])),
    Tool(name: "mix_now", description: "Starts the next queued transition at the coming bar instead of waiting.", inputSchema: schema()),
    Tool(name: "clear_queue", description: "Forgets all queued tracks. The current one keeps playing.", inputSchema: schema()),
    Tool(
        name: "stop_music", description: "Stops both decks at once and clears the queue. Only when the user asks for silence.",
        inputSchema: schema()),
    Tool(
        name: "wait",
        description: "Waits until a transition finishes, the user takes over or hands back, or the time is up. Returns the state.",
        inputSchema: schema(["seconds": number("Longest wait, 55 at most, 50 by default")]), annotations: [.readOnly(true)]),
]

let server = Server(name: "dj-mac", version: "1.0.0")
for tool in tools {
    await server.addTool(tool) { arguments, _ in
        do {
            let decoded = try JSONDecoder().decode(AgentRequest.Arguments.self, from: JSONEncoder().encode(arguments))
            let request = try JSONEncoder().encode(AgentRequest(tool: tool.name, arguments: decoded))
            let data = try await withCheckedThrowingContinuation { continuation in
                DispatchQueue.global().async {
                    continuation.resume(with: Result { try LocalSocket.request(request, path: LocalSocket.defaultPath) })
                }
            }
            let reply = try JSONDecoder().decode(AgentReply.self, from: data)
            return reply.isError ? .error(reply.text) : .text(reply.text)
        } catch let error as POSIXError where [.ENOENT, .ECONNREFUSED].contains(error.code) {
            return .error("DJ Mac is not running. Ask the user to open it.")
        } catch {
            return .error("Could not reach DJ Mac: \(error.localizedDescription)")
        }
    }
}

try await server.start(transport: StdioTransport())
do {
    try await server.waitUntilFinished()
} catch {
    FileHandle.standardError.write(Data("djmac-mcp: \(error)\n".utf8))
    exit(1)
}
