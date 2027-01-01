import Foundation

/// One row of the saved conversation (context plan 4.8): an utterance, a reply, a tool result or a reset marker.
struct TimelineTurn: Equatable, Sendable, Identifiable {
    enum Role: String, Sendable {
        case user, assistant, tool
        /// Reset chat: the live window starts after the newest of these. Carries no text.
        case reset
    }

    /// Row number: the order of the timeline.
    var seq: Int64
    var id: UUID
    var ts: Date
    var role: Role
    /// What was shown and spoken.
    var text: String
    /// The model's raw reply (mood tags kept) when it differs from `text`.
    var raw: String?
    var meta = TurnMeta()
}

/// The JSON `meta` column of a turn. Every field is optional so old rows keep decoding.
struct TurnMeta: Codable, Equatable, Sendable {
    /// Last mood of the reply (`happy:3`).
    var mood: String?
    var model: String?
    /// `local` or `remote`.
    var route: String?
    /// The reply was cut by a barge-in: `text` is the part generated until then.
    var interrupted: Bool?
    /// A picture was shown with this turn (no pixels are ever stored).
    var image: Bool?
    /// The lines automatic recall put in front of this utterance in the prompt (context plan 4.10).
    var recall: String?
    /// The topic rules put in front of this utterance in the prompt (context plan 4.13), in the same carrier as `recall`.
    var rules: String?
    /// Tokens of the row's text as the prompt carries it (the raw reply when there is one), counted by `tokenizer`: the
    /// loaded model's own tokenizer, or the server's reported usage. Written after the row (context plan 4.1, 4.8).
    var tokens: Int?
    /// What counted `tokens`: the model file name, or `remote:<model>` for a server's usage.
    var tokenizer: String?
    /// A `tool` row: the call it answers, how it ended and the step it belongs to (`text` is the result as the tool returned it).
    var tool: ToolRowMeta?
    /// An assistant row the companion spoke on its own, in answer to a situation report (perception mode), not to the user.
    var proactive: Bool?

    var isEmpty: Bool { self == TurnMeta() }
}

/// What the Memory tab shows about the store.
struct TimelineStats: Equatable, Sendable {
    var turns = 0
    var firstTurn: Date?
    var notes = 0
    var summaries = 0
    var facts = 0
    var vectors = 0
    var bytesOnDisk: Int64 = 0
}

struct TimelineError: Error, CustomStringConvertible {
    let description: String
    init(_ d: String) { description = d }
}

/// What a `tool` row keeps besides the result text, so a restored window holds the step as it ran (context plan 4.8).
struct ToolRowMeta: Codable, Equatable, Sendable {
    /// Place of this result in its step (the calls the model made in one pass): the rows of a step are consecutive, in call order.
    var index: Int
    var call: ToolCall
    /// The result without its text (the row's `text` is that) and without pixels.
    var result: ToolResult
    /// Only on the first row of a step (`index` 0): what was spoken before the calls, as shown and as the model wrote it, and the call
    /// markup exactly as generated (a local step).
    var prose: String?
    var rawProse: String?
    var callText: String?
}
