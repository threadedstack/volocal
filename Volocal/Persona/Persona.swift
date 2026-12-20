import Foundation

/// Partial sampling overrides a persona carries (any subset of the `SamplingParams` keys, spec 4A). Stored as
/// a plain `{key: number}` object so a persona file written by an older or newer build stays readable.
struct SamplingOverrides: Codable, Equatable, Sendable {
    var values: [String: Double]

    init(_ values: [String: Double] = [:]) { self.values = values }
    var isEmpty: Bool { values.isEmpty }

    /// Validates the keys (unknown keys throw so a typo is never silently ignored) and clamps via `SamplingParams`.
    init(json: [String: Any]) throws {
        var v: [String: Double] = [:]
        for (k, raw) in json {
            guard SamplingParams.ranges[k] != nil else { throw SamplingError.unknownKey(k) }
            guard let n = (raw as? NSNumber)?.doubleValue, n.isFinite else { throw SamplingError.badValue(k) }
            v[k] = n
        }
        values = v
    }

    init(from decoder: Decoder) throws {
        let raw = (try? decoder.singleValueContainer().decode([String: Double].self)) ?? [:]
        values = raw.filter { SamplingParams.ranges[$0.key] != nil && $0.value.isFinite }
    }
    func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        try c.encode(values)
    }

    /// `base` with every override applied (and clamped).
    func apply(to base: SamplingParams) -> SamplingParams {
        guard !values.isEmpty else { return base }
        let json = values.mapValues { $0 as Any }
        return (try? base.applying(json)) ?? base
    }
}

/// A saved persona (PocketPal "pal"): a name, the system prompt, an optional default model and optional
/// sampling overrides. The mood instruction is NOT part of `systemPrompt`: `PromptComposer` appends it.
struct Persona: Codable, Identifiable, Equatable, Sendable {
    var id: UUID
    var name: String
    var systemPrompt: String
    var defaultModelID: String?
    var samplingOverrides: SamplingOverrides?
    var isBuiltIn: Bool
    /// For a built-in: the shipped text `reset` restores. nil for user personas.
    var originalPrompt: String?

    init(id: UUID = UUID(), name: String, systemPrompt: String, defaultModelID: String? = nil,
         samplingOverrides: SamplingOverrides? = nil, isBuiltIn: Bool = false, originalPrompt: String? = nil) {
        self.id = id; self.name = name; self.systemPrompt = systemPrompt; self.defaultModelID = defaultModelID
        self.samplingOverrides = samplingOverrides; self.isBuiltIn = isBuiltIn; self.originalPrompt = originalPrompt
    }

    /// Stable id of the built-in Default persona.
    static let defaultID = UUID(uuidString: "00000000-0000-0000-0000-00000000D0F1")!

    static var builtInDefault: Persona {
        Persona(id: defaultID, name: PromptComposer.defaultPersonaName, systemPrompt: PromptComposer.defaultPersonaText,
                isBuiltIn: true, originalPrompt: PromptComposer.defaultPersonaText)
    }

    private enum K: String, CodingKey { case id, name, systemPrompt, defaultModelID, samplingOverrides, isBuiltIn, originalPrompt }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: K.self)
        id = try c.decode(UUID.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        systemPrompt = (try? c.decodeIfPresent(String.self, forKey: .systemPrompt)) ?? ""
        defaultModelID = (try? c.decodeIfPresent(String.self, forKey: .defaultModelID)) ?? nil
        samplingOverrides = (try? c.decodeIfPresent(SamplingOverrides.self, forKey: .samplingOverrides)) ?? nil
        isBuiltIn = (try? c.decodeIfPresent(Bool.self, forKey: .isBuiltIn)) ?? false
        originalPrompt = (try? c.decodeIfPresent(String.self, forKey: .originalPrompt)) ?? nil
    }

    var json: [String: Any] {
        ["id": id.uuidString, "name": name, "prompt": systemPrompt, "defaultModelID": defaultModelID ?? NSNull(),
         "samplingOverrides": samplingOverrides?.values ?? NSNull(), "isBuiltIn": isBuiltIn,
         "modified": isBuiltIn && systemPrompt != originalPrompt]
    }
}
