import Foundation

struct ConversationMessage: Identifiable {
    /// The id of the message's row in the saved timeline (context plan 4.8).
    var id = UUID()
    let role: Role
    /// What the UI and TTS show: no mood tags.
    let text: String
    /// What the LLM prompt re-reads (canonical `[mood:x:n]` tags kept) so tag compliance does not decay; nil = same as `text`.
    var rawText: String? = nil
    /// What the AI saw with this user turn (spec 4H): an on-request capture or the turn's camera frames.
    var images: [VisionImage] = []
    /// How many of the LAST `images` are continuous camera frames (V05): they get the frame hint and are replaced, not
    /// added to, when an interrupted turn is merged.
    var frameCount = 0
    /// Assistant tool step (spec 4I): the calls it made. Kept in history like any turn.
    var toolCalls: [ToolCall] = []
    /// `tool` entry: one call's result. Kept in history like any turn.
    var toolResult: ToolResult? = nil
    /// Assistant tool step: the call markup exactly as the model generated it (local), nil for a remote step.
    var toolCallText: String? = nil
    var timestamp = Date()
    /// Row number of the message's first utterance in the saved timeline; nil when it has no row.
    var seq: Int64? = nil
    /// Tokens of the text the prompt carries for this message (`rawText ?? text`), counted by `tokenizer`; nil = not counted yet.
    /// Images are not in it: they are counted by their own measured cost. Set once and kept, so a turn tokenises only new text.
    var tokens: Int? = nil
    var tokenizer: String? = nil

    /// The text the prompt carries for this message (what `chatMessages` sends as content).
    var promptText: String { role == .tool ? (toolResult?.text ?? text) : role == .user ? RecallBlock.prompt(recall: recall, rules: rules, text: rawText ?? text) : (rawText ?? text) }
    /// Lines recalled from the saved conversation for this user message (context plan 4.10). The prompt shows them in
    /// front of `text`; the transcript does not.
    var recall: String? = nil
    /// The topic rules injected for this user message (context plan 4.13): in front of the recall block and the words, as `recall` is.
    var rules: String? = nil
    /// The message carries an injected block (recall lines or topic rules): its prompt text is more than its words, so the count of the
    /// words is not the count of the prompt text.
    var carriesInjection: Bool { recall != nil || rules != nil }

    /// Carries a picture anywhere: on the turn itself or on a tool result (`look`).
    var hasImages: Bool { !images.isEmpty || !(toolResult?.images.isEmpty ?? true) }

    enum Role {
        case user
        case assistant
        /// A tool result (spec 4I).
        case tool
    }
}

extension Array where Element == ConversationMessage {
    /// Releases the pixels of every image except the newest image-bearing message's: older images are already
    /// collapsed to `(camera image)` in the prompt (`ImageHistory`), so only their ids and sizes are kept.
    mutating func releaseOlderImagePixels() {
        guard let newest = lastIndex(where: { $0.hasImages }) else { return }
        for i in 0..<newest {
            if self[i].images.contains(where: { $0.hasPixels }) { self[i].images = self[i].images.map { $0.withoutPixels() } }
            if var r = self[i].toolResult, r.images.contains(where: { $0.hasPixels }) {
                r.images = r.images.map { $0.withoutPixels() }
                self[i].toolResult = r
            }
        }
    }

    /// Appends one tool step (spec 4I): the assistant entry carrying its calls (`text` = what was spoken before
    /// them, `rawText` = that text as the model wrote it, `callText` = the call markup verbatim, kept apart), then one `tool` entry per
    /// result in call order, each with its compact transcript line as `text`.
    mutating func appendToolStep(text: String, rawText: String?, calls: [ToolCall], callText: String? = nil, results: [ToolResult], rows: [TimelineTurn?] = []) {
        append(ConversationMessage(role: .assistant, text: text, rawText: rawText, toolCalls: calls, toolCallText: callText))
        for (i, r) in results.enumerated() {
            let line = ToolLoop.compactLine(call: calls.first { $0.id == r.callID }, result: r)
            let row = i < rows.count ? rows[i] : nil
            append(ConversationMessage(id: row?.id ?? UUID(), role: .tool, text: line, toolResult: r, timestamp: row?.ts ?? Date(), seq: row?.seq))
        }
    }

    /// The transcript's entries: tool steps show as their compact lines (a step with nothing spoken has no bubble of its own).
    var transcriptEntries: [ConversationMessage] { filter { !($0.role == .assistant && !$0.toolCalls.isEmpty && $0.text.isEmpty) } }

    /// Drops the oldest entries past `limit`, then whatever is left in front of the first user entry, so a tool step is
    /// never kept without the turn that asked for it.
    mutating func trimEntries(limit: Int) {
        guard count > limit else { return }
        while count > limit { removeFirst() }
        while let f = first, f.role != .user, contains(where: { $0.role == .user }) { removeFirst() }
    }

    /// Appends a user message; when the previous entry is also a user message (its turn was interrupted before
    /// any reply), merges the two so the history keeps strictly alternating roles. `row` is the utterance's saved
    /// row: a new message takes its id, date and `seq`; a merged message keeps those of its first utterance. Recalled
    /// lines: a merged message keeps the block it has, else takes the one saved with `row` (the first block wins).
    /// `frameCount`: the trailing `images` that are continuous frames. On a merge the new frames (selected over the merged
    /// span) replace the earlier message's frames; attached images are kept.
    mutating func appendUserMessage(_ text: String, images: [VisionImage] = [], frameCount: Int = 0, row: TimelineTurn? = nil) {
        if let last = self.last, last.role == .user {
            removeLast()
            let frames = frameCount > 0 ? [VisionImage](images.suffix(frameCount)) : [VisionImage](last.images.suffix(last.frameCount))
            let attached = [VisionImage](last.images.dropLast(last.frameCount)) + [VisionImage](images.dropLast(frameCount))
            var m = ConversationMessage(id: last.id, role: .user, text: last.text + " " + text, images: attached + frames,
                                        timestamp: last.timestamp, seq: last.seq, recall: last.recall ?? row?.meta.recall, rules: last.rules ?? row?.meta.rules)
            m.frameCount = frames.count
            append(m)
        } else {
            var m = ConversationMessage(id: row?.id ?? UUID(), role: .user, text: text, images: images,
                                        timestamp: row?.ts ?? Date(), seq: row?.seq, recall: row?.meta.recall, rules: row?.meta.rules)
            m.frameCount = Swift.min(frameCount, images.count)
            // A saved picture restores as the collapsed-image text, which the stored count did not include.
            // A message that carries an injected block restores without it: the stored count is of the words alone, the prompt text has the blocks in front.
            if row?.meta.image != true, !m.carriesInjection { m.tokens = row?.meta.tokens; m.tokenizer = row?.meta.tokenizer }
            append(m)
        }
    }

    /// Appends one saved row the way the live conversation took it (context plan 4.8): utterances merge exactly as
    /// they did live, a reply cut by a barge-in is not part of the window, a tool row is its step, markers add nothing. A picture is restored
    /// as the text the prompt shows for an older image (no pixels are saved).
    mutating func appendRestored(_ row: TimelineTurn) {
        switch row.role {
        case .user:
            let shown = row.meta.image == true ? (row.text.isEmpty ? ImageHistory.collapsedText : ImageHistory.collapsedText + " " + row.text) : row.text
            appendUserMessage(shown, row: row)
        case .assistant:
            guard row.meta.interrupted != true else { return }
            var m = ConversationMessage(id: row.id, role: .assistant, text: row.text, rawText: row.raw, timestamp: row.ts, seq: row.seq)
            m.tokens = row.meta.tokens; m.tokenizer = row.meta.tokenizer
            append(m)
        case .tool:
            // A step's rows are consecutive: the first opens it (what was spoken before the calls, the calls' markup), the others add their call.
            guard let t = row.meta.tool else { return }
            var result = t.result
            result.text = row.text
            let line = ToolLoop.compactLine(call: t.call, result: result)
            let message = ConversationMessage(id: row.id, role: .tool, text: line, toolResult: result, timestamp: row.ts, seq: row.seq)
            if t.index == 0 {
                append(ConversationMessage(role: .assistant, text: t.prose ?? "", rawText: t.rawProse, toolCalls: [t.call], toolCallText: t.callText))
                append(message)
            } else if let last, last.role == .tool || (last.role == .assistant && !last.toolCalls.isEmpty),
                      let a = lastIndex(where: { $0.role == .assistant }) {
                self[a].toolCalls.append(t.call)
                append(message)
            }   // else: a row whose step starts before the rows read (a cut in the middle of a step): it has no place in the window
        case .reset:
            break
        }
    }
}
