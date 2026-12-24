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
        description: "Decks, queue, time to the next transition, tracks already played, and who controls the mix (agent, user or idle).",
        inputSchema: schema(), annotations: [.readOnly(true)]),
    Tool(
        name: "search_library",
        description: "Finds tracks by title, artist or album. Leave query out to list everything.",
        inputSchema: schema([
            "query": ["type": "string"], "min_bpm": number("Lowest BPM"), "max_bpm": number("Highest BPM"),
            "limit": integer("Most tracks to return, 50 by default, 200 at most"),
        ]), annotations: [.readOnly(true)]),
    Tool(
        name: "get_track",
        description: "Shape of a track: loudness and bass (0-10) for every 32 beats, with times in seconds. Shows intros, breaks and outros.",
        inputSchema: schema(["track_id": trackID], required: ["track_id"]), annotations: [.readOnly(true)]),
    Tool(
        name: "queue_track",
        description: """
        Adds a track to the end of the set with the transition into it. The app loads it and performs the transition on the \
        beat. If nothing is playing, the first track starts right away. Beat-matched styles (blend, bass_swap, filter) need \
        tempos within 12%, where half and double tempo count as equal; echo and cut work with any tempo.
        """,
        inputSchema: schema([
            "track_id": trackID,
            "style": [
                "type": "string", "enum": ["blend", "bass_swap", "filter", "echo", "cut"],
                "description": "bass_swap (default): both together, bass changes over halfway. blend: plain fade. filter: old track thins out. echo: old track echoes away. cut: instant.",
            ],
            "beats": integer("Transition length, 4 to 128. Default 32, or 8 for echo"),
            "start_at": number("Seconds into the PREVIOUS track where the transition starts. Default: a phrase near its end"),
            "entry_at": number("Seconds into THIS track where it comes in. Default: its first bar"),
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
