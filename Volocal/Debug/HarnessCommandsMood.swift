#if DEBUG
import Foundation

private let logger = VLog.logger("harness")

/// M03 harness commands: `inject_assistant` (ground truth for mood timing, bypasses the LLM) and `mood_compliance`
/// (does the model emit the mood tag, with and without the local prefill).
@MainActor
enum HarnessCommandsMood {
    /// 30 prompts, one per mood family of the vocabulary (the 30 moods a conversation can naturally call for; neutral,
    /// attentive and thinking are the defaults and need no prompt of their own).
    static let compliancePrompts = [
        "It's a sunny Saturday and I'm having a lovely cup of coffee.", "I just won the lottery!", "I'm about to ride the biggest roller coaster in the world, I can't wait!",
        "Thank you for always being here for me.", "I think I'm in love with my best friend.", "Why do cats purr?",
        "A stranger just handed me a winning ticket and ran off.", "I just saw the northern lights for the first time.",
        "Someone is trying my front door handle right now and I'm home alone.", "I have a big exam tomorrow and I can't stop worrying.",
        "My grandmother passed away this morning.", "I trained for months but didn't make the team.", "I've eaten dinner alone every night this week.",
        "My landlord just threw out all my belongings.", "My neighbor's alarm has been beeping for three hours.",
        "My code has failed to compile twelve times in a row.", "I failed the bar exam three times, but I'm not quitting, I will pass it.",
        "I called my teacher 'mom' in front of the whole class.", "There's a person I like and I get tongue-tied around them.",
        "My daughter just graduated at the top of her class.", "I told my brother he'd lose the bet and he did.",
        "I'm about to hide a rubber snake in my roommate's bed, heh heh.", "Want to play a guessing game?", "It's three in the morning and I can barely keep my eyes open.",
        "I worked a double shift and my feet are killing me.", "There is absolutely nothing to do on this rainy afternoon.",
        "The doctor said my test results are all clear!", "Tell me your silliest joke about penguins.",
        "This assembly manual makes no sense to me at all.", "My friend says he can read minds. Do you buy that?",
    ]

    /// Replays `prompts` and measures what the model emitted. `consecutive` keeps the history (canonical tags
    /// re-injected exactly as the pipeline does) so decay across turns shows.
    static func compliance(pipeline: VoicePipeline, llm: LocalLlamaProvider, prompts: [String], prefill: Bool, maxTokens: Int, consecutive: Bool, instruction: String? = nil) async throws -> [String: Any] {
        let savedSampling = llm.sampling, savedMax = llm.maxTokens
        let savedOverride = llm.moodPrefillOverride
        let savedSuffix = llm.protectedSuffix
        // Instruction experiments (tuning only): the real composed suffix is restored afterwards.
        if let instruction { llm.protectedSuffix = PromptComposer.separator + instruction }
        let instrTokens = await llm.context?.tokenCount(instruction ?? MoodPrompt.instruction()) ?? 0
        defer {
            llm.protectedSuffix = savedSuffix
            llm.setSampling(savedSampling, userSet: llm.samplingIsUserSet); llm.maxTokens = savedMax
            llm.moodPrefillOverride = savedOverride
        }
        var s = llm.sampling
        s.maxTokens = maxTokens
        llm.setSampling(s, userSet: llm.samplingIsUserSet)
        llm.moodPrefillOverride = prefill
        var history: [ChatMessage] = []
        var rows: [[String: Any]] = []
        var distribution: [String: Int] = [:]
        var tagPresent = 0, malformed = 0, withMid = 0, invalidName = 0, explicitTags = 0
        for p in prompts {
            if !consecutive { history = [] }
            history.append(ChatMessage(role: .user, content: p))
            var raw = ""
            for try await e in llm.streamResponse(messages: history, params: llm.sampling) {
                if case .token(let t) = e { raw += t }
            }
            var parser = MoodTagParser()
            let chunks = parser.feed(raw) + parser.finishForSpeech()
            var canonical = "", spoken = ""
            var moods: [Mood] = []
            for c in chunks {
                switch c {
                case .text(let t): canonical += t; spoken += t
                case .mood(let m, let n): canonical += "[mood:\(m.rawValue):\(n)]"; moods.append(m)
                }
            }
            let lead = raw.drop(while: { $0.isWhitespace }).first
            let present = lead.map { "[(<*".contains($0) } == true && !moods.isEmpty
            // Tag text the model wrote (before the parser): is the mood name one we know?
            var invalid = false
            if let r = raw.range(of: #"\[\s*mood\s*[:=]\s*([A-Za-z_ -]+)"#, options: .regularExpression) {
                let word = raw[r].replacingOccurrences(of: #"\[\s*mood\s*[:=]\s*"#, with: "", options: .regularExpression)
                invalid = Mood.resolveExact(word) == nil
            }
            let bad = spoken.contains("[") || spoken.contains("]") || spoken.lowercased().contains("mood:") || spoken.contains("<mood")
            if present { tagPresent += 1; explicitTags += 1 }
            if bad { malformed += 1 }
            if invalid { invalidName += 1 }
            if moods.count > 1 { withMid += 1 }
            if present { for m in moods { distribution[m.rawValue, default: 0] += 1 } }
            history.append(ChatMessage(role: .assistant, content: canonical.trimmingCharacters(in: .whitespacesAndNewlines)))
            rows.append(["prompt": p, "raw": String(raw.prefix(240)), "tagPresent": present, "moods": moods.map(\.rawValue),
                         "malformedSpoken": bad, "invalidName": invalid])
        }
        let n = Double(max(prompts.count, 1))
        return ["prefill": prefill, "consecutive": consecutive, "turns": prompts.count, "tagPresent": tagPresent,
                "tagPresentRate": Double(tagPresent) / n, "malformedSpoken": malformed, "midReplyTagRate": Double(withMid) / n,
                "invalidNameRate": Double(invalidName) / n, "distinctMoods": distribution.count, "distribution": distribution,
                "rows": rows, "model": pipeline.llmManager.loadedModelID ?? "", "instructionTokens": instrTokens]
    }

    static func install(pipeline: VoicePipeline) {
        let h = Harness.shared

        // inject_assistant{text, chunking?: chars per token (0 = whole text), delayMs?}: the reply goes through the
        // real ThinkFilter -> MoodTagParser -> SentenceBuffer -> TTS -> face path without the LLM.
        h.register("inject_assistant") { args in
            guard let text = args["text"] as? String else { throw HarnessError("missing text") }
            guard pipeline.isReady else { throw HarnessError("pipeline not ready") }
            pipeline.debugInjectAssistant(text, chunk: (args["chunking"] as? Int) ?? 0, delayMs: (args["delayMs"] as? Int) ?? 0)
            return "injected"
        }

        // mood_compliance{prefill: bool, consecutive: bool, prompts?: [String], count?: Int, maxTokens?: Int}
        h.register("mood_compliance") { args in
            let llm = pipeline.llmManager.local
            guard llm.isModelLoaded else { throw HarnessError("llm not loaded") }
            var prompts = (args["prompts"] as? [String]) ?? compliancePrompts
            if let c = args["count"] as? Int { prompts = Array(prompts.prefix(max(1, c))) }
            return try await compliance(pipeline: pipeline, llm: llm, prompts: prompts, prefill: (args["prefill"] as? Bool) ?? false,
                                        maxTokens: (args["maxTokens"] as? Int) ?? 56, consecutive: (args["consecutive"] as? Bool) ?? false, instruction: args["instruction"] as? String)
        }
    }
}
#endif
