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

let styles: Value = ["auto", "bass_swap", "filter", "eq_swap", "long_blend", "double_drop", "loop_out", "drum_swap", "vocal_over",
                     "build_drop", "chop", "tempo_ride", "blend", "loop_roll", "echo", "cut", "custom"]

func pairs(_ description: String) -> Value {
    ["type": "array", "description": .string(description),
     "items": ["type": "array", "items": ["type": "number"], "minItems": 2, "maxItems": 2]]
}

let effect: Value = [
    "type": "string", "enum": ["flanger", "phaser", "filter", "echo", "ping_pong", "reverb", "brake", "stutter", "reverse"],
    "description": """
    flanger: jet sweep for drums and build-ups. phaser: slow swirl for pads and grooves. filter: rises to treble, then the bass \
    returns; for a drop. echo: repeats the last hits. ping_pong: repeats left and right; for sparse parts. reverb: washes out; for \
    vocals and breakdowns. brake: slows to a stop with an echo. stutter: chops into fast repeats. reverse: plays backwards.
    """,
]
let effectBeats = "Length in beats. Default 8 for flanger, phaser, filter and ping_pong, 4 for reverb, 2 for echo, 1 for the rest. " +
    "2 to 32, but stutter 1 to 4, reverse 1 to 2, brake 1"
let effectAmount = number("Peak strength, 0 to 1. Default 0.3 to 0.7, depending on the effect. filter: -1 to 1, negative keeps only the bass. Not for brake, stutter and reverse")

/// How to overlap two tracks. Shared by queue_track and check_transition.
let transition: [String: Value] = [
    "beats": integer("Transition length, 4 to 128. Default 32; 64 for long_blend and double_drop, 16 for build_drop, chop and loop_roll, 8 for echo. Required for custom"),
    "leave_at": number("Seconds into the PREVIOUS track where this one takes over, such as the start of its breakdown or outro. Overrides its play_seconds"),
    "land_at": number("Seconds into THIS track that fall on that moment, such as a section where the bass comes in. The app starts the track early enough"),
    "start_at": number("Instead of leave_at: seconds into the PREVIOUS track where the transition starts. Overrides its play_seconds"),
    "entry_at": number("Instead of land_at: seconds into THIS track where it comes in. Default: so that its drop lands on the handover"),
    "handover": integer("custom only: beat on which this track takes over, a multiple of 4. leave_at and land_at meet here"),
    "moves": [
        "type": "array",
        "description": """
        custom only: a curve for each control that moves. Must include fader (0 previous track, 1 this track). Others: tempo \
        (0 to 1, from the previous tempo to this one), and old.X or new.X for the previous and this track, where X is \
        low, mid, high (0 normal, -1 cut), filter (-1 only bass, 0 off, 1 only treble), vocals, drums, bass, other (stems, 1 on, 0 off) \
        or one effect per track: echo, reverb, flanger, phaser, ping_pong (0 to 1). Controls left out stay normal. \
        End with fader at 1 and everything new.X normal.
        """,
        "items": [
            "type": "object", "required": ["control", "points"], "additionalProperties": false,
            "properties": ["control": ["type": "string"], "points": pairs("[beat, value] in order, joined by straight lines. Two points on one beat make a jump")],
        ],
    ],
    "loops": pairs("custom only: loops of the previous track as [beat, length in beats]: 16, 8, 4, 2, 1, 0.5, 0.25, or 0 to stop looping"),
]

let queueID = integer("queue_id from queue in get_state")

/// A track with everything about it. Shared by queue_track and change_queued.
let step: [String: Value] = [
    "track_id": trackID,
    "style": [
        "type": "string", "enum": styles,
        "description": """
        auto (default): keeps the beat going, by bass_swap, filter or tempo_ride. Prefer it. bass_swap: new track slips in without bass, then takes \
        the bass. filter: they trade the bass, then the old track thins out. loop_roll: old track stutters in a shrinking \
        loop, then the drop. tempo_ride: old track glides to the new tempo, then trades the bass. blend: slow fade. \
        eq_swap: highs, bass and mids change hands in quick steps; raises the energy. long_blend: trades highs, mids, then bass; \
        for deep, matching tracks. double_drop: both drops at once; needs matching keys and leave_at on a drop. \
        loop_out: loops the last 16 beats of the old track from start_at; for short outros. \
        These need stems of both tracks: drum_swap (new music over the old drums, then its own), vocal_over (old vocals \
        stay over the new track). \
        These break the flow, so use them rarely, when asked, or if tempos are over 25% apart: build_drop (old track thins out \
        in reverb, then the drop), chop (cuts between the tracks), loop_roll, echo (old track \
        echoes away under the drop), cut (instant). \
        custom: your own handover, moves and loops. Riskier: base it on get_transition_curves and run check_transition first.
        """,
    ],
    "play_seconds": number("About how long THIS track plays before the next takes over. Defaults to the app setting, initially 90"),
    "effects": [
        "type": "array",
        "description": """
        Effects while THIS track plays alone, not during transitions. Omit to let the app add a few by itself; an empty list means none. \
        Each leads into a moment and ends there. One every 16 bars or so is enough, and they must not overlap.
        """,
        "items": [
            "type": "object", "required": ["effect", "into"], "additionalProperties": false,
            "properties": [
                "effect": effect, "beats": number(effectBeats), "amount": effectAmount,
                "into": number("Seconds into THIS track where the effect ends, such as a drop or the start of a section. Moves to the nearest bar"),
            ],
        ],
    ],
].merging(transition) { old, _ in old }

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
            "exclude_explicit": ["type": "boolean", "description": "Leave out tracks the user marked as explicit. Use it for every search if they want a clean set"],
            "limit": integer("Most tracks to return, 50 by default, 200 at most"),
        ]), annotations: [.readOnly(true)]),
    Tool(
        name: "get_track",
        description: """
        Shape of a track. highlights lists its most exciting passages of up to 16 bars, best first, and why: drop, full energy, vocals, \
        hot cue. Land on one and play it. sections lists its parts in order: when each starts, its kind (intro, main, breakdown, outro), \
        what changes there (bass, mids, highs, new harmony) and how strong bass, mids and highs are, 0-10 compared to the \
        rest of the track. vocals (0-10) appears if stems were prepared. vocal_lines and drums too. \
        Also drops, breakdowns, hot cues and bar_seconds. Times are in seconds and fit leave_at and land_at of queue_track. All of it is estimated from the audio.
        """,
        inputSchema: schema(["track_id": trackID], required: ["track_id"]), annotations: [.readOnly(true)]),
    Tool(
        name: "queue_track",
        description: """
        Adds a track to the end of the set with the transition into it. The app plays each track for about play_seconds, \
        leaves it on a phrase, skips the new track's intro and lands its drop on the handover, all on the beat. If nothing \
        is playing, the first track starts right away. Tempos must be within 12%, where half and double tempo count as equal; \
        tempo_ride, build_drop and custom with a tempo curve work within 25%; auto, echo and cut work with any tempo.
        """,
        inputSchema: schema(step, required: ["track_id"])),
    Tool(
        name: "change_queued",
        description: """
        Replaces a queued track or its plan, and keeps its place. Takes the same arguments as queue_track and forgets the old ones, \
        so repeat what should stay. Refused shortly before that transition starts.
        """,
        inputSchema: schema(["queue_id": queueID].merging(step) { old, _ in old }, required: ["queue_id", "track_id"])),
    Tool(
        name: "remove_queued", description: "Takes one track out of the queue.",
        inputSchema: schema(["queue_id": queueID], required: ["queue_id"])),
    Tool(
        name: "play_effect",
        description: """
        Adds one effect to the track that is playing now, on the beat. For requests in the moment; plan the others with effects in \
        queue_track. get_state lists the effects of the playing track and whether each was done or skipped.
        """,
        inputSchema: schema([
            "effect": effect, "beats": integer(effectBeats), "amount": effectAmount,
            "into": number("Seconds into the playing track where the effect ends. Default: the next bar it can reach"),
        ], required: ["effect"])),
    Tool(
        name: "check_transition",
        description: """
        Tries a transition on paper, without playing or queueing it. Returns a timeline of both tracks side by side, with \
        section, bass, mids, highs, vocals and level (0-10), and warnings about clashing basslines, vocals or keys, missing \
        stems and handovers off the phrase. Give a time for each track. Use it for custom transitions and important moments.
        """,
        inputSchema: schema([
            "from_track_id": integer("The previous track"), "track_id": integer("The track that comes in"),
            "style": ["type": "string", "enum": styles],
        ].merging(transition) { old, _ in old }, required: ["from_track_id", "track_id"]), annotations: [.readOnly(true)]),
    Tool(
        name: "get_transition_curves",
        description: "The curves of a built-in style in the format of custom, to learn from or change. Not for the oldest styles, such as bass_swap.",
        inputSchema: schema([
            "style": ["type": "string", "enum": ["eq_swap", "long_blend", "double_drop", "loop_out", "drum_swap", "vocal_over", "build_drop", "chop"]],
            "beats": integer("Length to work them out for, 32 by default"),
        ], required: ["style"]), annotations: [.readOnly(true)]),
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
