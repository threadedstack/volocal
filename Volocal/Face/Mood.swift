import Foundation

/// The face's mood vocabulary (spec 4, decision 3): 33 canonical moods, each with its own expression
/// parameters (F02). `aliases` holds ONLY non-canonical words; canonical names are never aliases.
enum Mood: String, CaseIterable, Codable, Sendable {
    case neutral, happy, joyful, excited, warm, love, curious, thinking, confused, skeptical
    case surprised, amazed, scared, anxious, sad, disappointed, lonely, angry, annoyed, frustrated
    case determined, embarrassed, shy, proud, smug, mischievous, playful, sleepy, tired, bored
    case relieved, silly, attentive

    /// Non-canonical words the model might emit, mapped to a canonical mood.
    static let aliases: [String: Mood] = [
        "cheerful": .happy, "glad": .happy, "delighted": .happy, "pleased": .happy, "content": .happy, "smiling": .happy,
        "ecstatic": .joyful, "elated": .joyful, "overjoyed": .joyful, "joy": .joyful,
        "thrilled": .excited, "enthusiastic": .excited, "eager": .excited, "energetic": .excited,
        "affectionate": .love, "adoring": .love, "loving": .love, "fond": .love,
        "kind": .warm, "friendly": .warm, "caring": .warm, "gentle": .warm, "sympathetic": .warm, "empathetic": .warm,
        "interested": .curious, "intrigued": .curious, "inquisitive": .curious, "wondering": .curious,
        "pondering": .thinking, "thoughtful": .thinking, "contemplative": .thinking, "reflective": .thinking,
        "unsure": .confused, "puzzled": .confused, "perplexed": .confused, "baffled": .confused, "uncertain": .confused,
        "doubtful": .skeptical, "suspicious": .skeptical, "dubious": .skeptical, "unconvinced": .skeptical,
        "shocked": .surprised, "startled": .surprised, "astonished": .surprised, "stunned": .surprised,
        "awed": .amazed, "impressed": .amazed, "wowed": .amazed, "awestruck": .amazed, "wonder": .amazed,
        "afraid": .scared, "fearful": .scared, "frightened": .scared, "terrified": .scared, "spooked": .scared,
        "nervous": .anxious, "worried": .anxious, "uneasy": .anxious, "tense": .anxious, "concerned": .anxious,
        "unhappy": .sad, "sorrowful": .sad, "gloomy": .sad, "down": .sad, "upset": .sad, "melancholy": .sad, "crying": .sad,
        "let_down": .disappointed, "dejected": .disappointed, "discouraged": .disappointed,
        "isolated": .lonely, "alone": .lonely, "forlorn": .lonely,
        "mad": .angry, "furious": .angry, "irate": .angry, "enraged": .angry, "livid": .angry, "outraged": .angry,
        "irritated": .annoyed, "bothered": .annoyed, "peeved": .annoyed, "grumpy": .annoyed,
        "exasperated": .frustrated, "fed_up": .frustrated, "stuck": .frustrated,
        "resolute": .determined, "focused": .determined, "resolved": .determined, "driven": .determined,
        "ashamed": .embarrassed, "flustered": .embarrassed, "awkward": .embarrassed, "sheepish": .embarrassed, "blushing": .embarrassed,
        "bashful": .shy, "timid": .shy, "reserved": .shy, "coy": .shy,
        "confident": .proud, "triumphant": .proud, "accomplished": .proud, "pleased_with_self": .proud,
        "cocky": .smug, "conceited": .smug, "self_satisfied": .smug,
        "cheeky": .mischievous, "sly": .mischievous, "devious": .mischievous, "naughty": .mischievous, "impish": .mischievous,
        "fun": .playful, "teasing": .playful, "jolly": .playful, "lighthearted": .playful,
        "drowsy": .sleepy, "dozy": .sleepy, "sleeping": .sleepy, "yawning": .sleepy,
        "exhausted": .tired, "weary": .tired, "fatigued": .tired, "worn_out": .tired,
        "uninterested": .bored, "indifferent": .bored, "apathetic": .bored, "meh": .bored, "unimpressed": .bored,
        "comforted": .relieved, "reassured": .relieved, "calm": .relieved, "relaxed": .relieved, "peaceful": .relieved,
        "goofy": .silly, "wacky": .silly, "zany": .silly, "ridiculous": .silly, "funny": .silly,
        "listening": .attentive, "alert": .attentive, "engaged": .attentive, "focused_on_you": .attentive,
        // Noun and near-miss forms small models write instead of the listed adjective.
        "happiness": .happy, "excitement": .excited, "surprise": .surprised, "amazement": .amazed, "amused": .playful, "amusement": .playful,
        "fear": .scared, "anxiety": .anxious, "nervousness": .anxious, "shaky": .anxious, "sadness": .sad, "anger": .angry,
        "annoyance": .annoyed, "frustration": .frustrated, "confusion": .confused, "curiosity": .curious, "boredom": .bored,
        "embarrassment": .embarrassed, "pride": .proud, "relief": .relieved, "disappointment": .disappointed, "loneliness": .lonely,
        "determination": .determined, "stern": .determined, "serious": .determined, "shyness": .shy, "tiredness": .tired,
        "skepticism": .skeptical, "scepticism": .skeptical, "affection": .love, "warmth": .warm, "playfulness": .playful,
        "normal": .neutral, "default": .neutral, "calm_neutral": .neutral, "none": .neutral,
    ]

    /// Exact canonical name or alias only (case-insensitive, trimmed). `MoodTagParser` uses this for bare
    /// `[word]` tags, where fuzzy matching must not swallow ordinary bracketed text (M02).
    static func resolveExact(_ word: String) -> Mood? {
        let w = normalize(word)
        if let m = Mood(rawValue: w) { return m }
        return aliases[w]
    }

    /// A list of known moods joined by "and", "or" or a comma ("nervous and anxious"): its first mood. Any other word in it and
    /// it is no list.
    static func resolveList(_ phrase: String) -> Mood? {
        let words = normalize(phrase).split(whereSeparator: { !$0.isLetter && $0 != "_" }).map(String.init).filter { $0 != "and" && $0 != "or" }
        guard words.count > 1 else { return nil }
        let found = words.map { Mood(rawValue: $0) ?? aliases[$0] }
        return found.contains(where: { $0 == nil }) ? nil : found[0]
    }

    /// True when `w` (lowercased) is a prefix of a canonical name or alias; `MoodTagParser` holds a bare
    /// `[wor` only while this holds, so ordinary bracketed text is released at once.
    static func isExactPrefix(_ w: String) -> Bool {
        let k = normalize(w)
        return !k.isEmpty && bareTable.keys.contains { $0.hasPrefix(k) }
    }

    /// Ordinary English words that are also aliases. A bare `[word]` with one of these stays text (M02 review);
    /// the explicit `[mood:word]` form still resolves them.
    static let bareDenied: Set<String> = [
        "none", "default", "normal", "fun", "funny", "alert", "calm", "focused", "stuck", "meh", "down", "kind",
        "content", "alone", "listening", "engaged", "driven", "reserved", "wonder", "joy", "mad", "sleeping",
        "crying", "smiling", "resolved", "tense", "concerned", "interested",
        "amused", "shaky", "happiness", "excitement", "surprise", "amazement", "amusement", "fear", "anxiety", "nervousness", "sadness", "anger", "annoyance",
        "frustration", "confusion", "curiosity", "boredom", "embarrassment", "pride", "relief", "disappointment", "loneliness",
        "determination", "stern", "serious", "shyness", "tiredness", "skepticism", "scepticism", "affection", "warmth", "playfulness",
    ]

    /// Bare `[word]` resolution: canonical name, or an alias that is not an ordinary word (`bareDenied`).
    static func resolveBare(_ word: String) -> Mood? {
        let w = normalize(word)
        if let m = Mood(rawValue: w) { return m }
        return bareDenied.contains(w) ? nil : aliases[w]
    }

    private static let bareTable: [String: Mood] = table.filter { Mood(rawValue: $0.key) != nil || !bareDenied.contains($0.key) }

    /// Full resolution used inside an explicit `[mood:` tag: exact -> alias -> unique prefix -> Levenshtein <= 2
    /// -> `.neutral`. Ties between different moods fall to neutral rather than guessing.
    static func resolve(_ word: String) -> Mood {
        let w = normalize(word)
        guard !w.isEmpty else { return .neutral }
        if let m = resolveExact(w) ?? resolveList(w) { return m }
        // Unique prefix (at least 2 characters) over canonical names and aliases.
        if w.count >= 2 {
            let hits = Set(table.filter { $0.key.hasPrefix(w) }.map(\.value))
            if hits.count == 1, let m = hits.first { return m }
            if hits.count > 1 { return .neutral }
        }
        // Closest key within edit distance 2 (1 for very short words, which would otherwise match anything).
        let limit = w.count <= 3 ? 1 : 2
        var best = Int.max
        var bestMoods = Set<Mood>()
        for (k, m) in table {
            let d = levenshtein(w, k, cap: limit)
            guard d <= limit else { continue }
            if d < best { best = d; bestMoods = [m] } else if d == best { bestMoods.insert(m) }
        }
        return bestMoods.count == 1 ? bestMoods.first! : .neutral
    }

    private static let table: [String: Mood] = {
        var t = aliases
        for m in Mood.allCases { t[m.rawValue] = m }
        return t
    }()

    private static func normalize(_ s: String) -> String {
        s.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().replacingOccurrences(of: "-", with: "_")
    }

    /// Edit distance, early-out once every cell of a row exceeds `cap` (returns cap + 1).
    static func levenshtein(_ a: String, _ b: String, cap: Int = Int.max) -> Int {
        let x = Array(a.unicodeScalars), y = Array(b.unicodeScalars)
        if abs(x.count - y.count) > cap { return cap == Int.max ? abs(x.count - y.count) : cap + 1 }
        if x.isEmpty { return y.count }
        if y.isEmpty { return x.count }
        var prev = Array(0...y.count)
        var cur = [Int](repeating: 0, count: y.count + 1)
        for i in 1...x.count {
            cur[0] = i
            var rowMin = cur[0]
            for j in 1...y.count {
                cur[j] = min(prev[j] + 1, cur[j - 1] + 1, prev[j - 1] + (x[i - 1] == y[j - 1] ? 0 : 1))
                rowMin = min(rowMin, cur[j])
            }
            if rowMin > cap { return cap + 1 }
            swap(&prev, &cur)
        }
        return prev[y.count]
    }
}

/// Builds the mood-tag instruction appended to every persona's prompt (spec 4B, R3-2).
enum MoodPrompt {
    /// Family groups used to keep the all-33 list compact and easy for a small model to scan.
    static let groups: [(label: String, moods: [Mood])] = [
        ("calm", [.neutral, .attentive, .thinking, .curious]),
        ("warm", [.happy, .joyful, .excited, .warm, .love, .relieved, .proud]),
        ("playful", [.playful, .silly, .mischievous, .smug]),
        ("surprise", [.surprised, .amazed]),
        ("negative", [.sad, .disappointed, .lonely, .angry, .annoyed, .frustrated, .scared, .anxious]),
        ("other", [.confused, .skeptical, .determined, .embarrassed, .shy, .sleepy, .tired, .bored]),
    ]

    /// The instruction text. `moods` defaults to every case; pass a subset only in tests.
    /// Tuned on device against the default model (M03): a comma-separated list (a bare space-separated list made the
    /// model fuse neighbouring names into `neutral_attentive_thinking`) and the wording "the most specific feeling,
    /// proud / embarrassed / relieved ... are as valid as happy or sad" (without it the model collapses onto
    /// joyful/sad/curious: 9 distinct moods over 30 emotion prompts; with it 15 to 18).
    static func instruction(moods: [Mood] = Mood.allCases) -> String {
        let allowed = Set(moods)
        let list = groups.flatMap(\.moods).filter(allowed.contains).map(\.rawValue).joined(separator: ", ")
        return """
        Begin every reply with a mood tag [mood:NAME] (or [mood:NAME:3] for intensity 1-3) naming the most specific feeling behind it: proud, embarrassed, relieved, anxious, lonely, annoyed, amazed and shy are as valid as happy or sad. NAME is one of: \(list). Add a new tag mid-reply if your feeling changes.
        """
    }

    /// Soft token target for the all-33 instruction (plan R3-2 said ~70-100 for the first, untuned wording). M03 tuned
    /// the wording against the distinct-mood gate (comma separators and the specific-feeling sentence cost ~35
    /// tokens): measured 146 with the Qwen3.5 tokenizer, so the target is 150. The hard budget below is unchanged.
    static let tokenTarget = 150

    /// Hard budget for the instruction, measured with the loaded tokenizer (R2).
    static let tokenBudget = 250
}
