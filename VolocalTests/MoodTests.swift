import XCTest
@testable import Volocal

/// M01: Mood vocabulary, aliases, resolve() and the composed prompt. The token-budget test runs against the
/// real Qwen3.5-2B tokenizer in the app container.
@MainActor
final class MoodTests: XCTestCase {
    func testThirtyThreeCanonicalMoods() {
        XCTAssertEqual(Mood.allCases.count, 33)
        XCTAssertEqual(Set(Mood.allCases.map(\.rawValue)).count, 33)
    }

    func testEveryCaseResolvesToItself() {
        for m in Mood.allCases {
            XCTAssertEqual(Mood.resolve(m.rawValue), m)
            XCTAssertEqual(Mood.resolve(m.rawValue.uppercased()), m)
            XCTAssertEqual(Mood.resolveExact(m.rawValue), m)
        }
    }

    func testNoAliasKeyIsACaseName() {
        for k in Mood.aliases.keys { XCTAssertNil(Mood(rawValue: k), "alias \(k) duplicates a case") }
        XCTAssertNil(Mood.aliases["joyful"]); XCTAssertNil(Mood.aliases["tired"])
    }

    func testEachAliasResolves() {
        XCTAssertGreaterThan(Mood.aliases.count, 80)
        for (k, v) in Mood.aliases {
            XCTAssertEqual(Mood.resolve(k), v, k)
            XCTAssertEqual(Mood.resolveExact(k), v, k)
        }
        XCTAssertEqual(Mood.resolve("cheerful"), .happy)
        XCTAssertEqual(Mood.resolve("mad"), .angry)
        XCTAssertEqual(Mood.resolve("exhausted"), .tired)
        XCTAssertEqual(Mood.resolve("shocked"), .surprised)
        XCTAssertEqual(Mood.resolve("puzzled"), .confused)
    }

    func testTyposAndPrefixes() {
        XCTAssertEqual(Mood.resolve("hapy"), .happy)
        XCTAssertEqual(Mood.resolve("exicted"), .excited)
        XCTAssertEqual(Mood.resolve("embarasssed"), .embarrassed)
        XCTAssertEqual(Mood.resolve("mischiev"), .mischievous)
        XCTAssertEqual(Mood.resolve("skept"), .skeptical)
        XCTAssertEqual(Mood.resolve("sleepyy"), .sleepy)
    }

    func testUnknownGoesNeutral() {
        for w in ["", "   ", "zzzzqqq", "xylophone", "very happy indeed", "42"] {
            XCTAssertEqual(Mood.resolve(w), .neutral, w)
        }
    }

    func testResolveExactDoesNotBeFuzzy() {
        for w in ["sic", "ok", "maybe", "1", "hapy", "skept", ""] { XCTAssertNil(Mood.resolveExact(w), w) }
    }

    func testGroupsCoverEveryMoodExactlyOnce() {
        let all = MoodPrompt.groups.flatMap(\.moods)
        XCTAssertEqual(all.count, 33)
        XCTAssertEqual(Set(all), Set(Mood.allCases))
    }

    func testInstructionContainsEveryMood() {
        let text = MoodPrompt.instruction()
        for m in Mood.allCases {
            XCTAssertNotNil(text.range(of: "\\b\(m.rawValue)\\b", options: .regularExpression), m.rawValue)
        }
        XCTAssertTrue(text.contains("[mood:NAME]"))
        XCTAssertTrue(text.contains("[mood:NAME:3]"))
        // Comma separated: a bare space-separated list made the model fuse neighbours (`neutral_attentive_thinking`).
        XCTAssertTrue(text.contains("neutral, attentive, thinking, curious,"))
    }

    func testComposedPromptEndsWithInstruction() {
        let c = PromptComposer.compose(personaName: "Pirate", persona: "Talk like a pirate. <!--mood--> [mood:angry] Always.")
        XCTAssertTrue(c.full.hasSuffix(c.instruction))
        XCTAssertFalse(c.persona.contains("<!--"))
        XCTAssertFalse(c.persona.contains("[mood"))
        XCTAssertTrue(c.persona.contains("pirate"))
        XCTAssertEqual(c.instruction, MoodPrompt.instruction())
        // A persona that tries to fake the instruction cannot displace the real one from last place.
        let spoof = PromptComposer.compose(persona: MoodPrompt.instruction(moods: [.sad]))
        XCTAssertTrue(spoof.full.hasSuffix(MoodPrompt.instruction()))
    }

    func testDefaultComposedUsesDefaultPersona() {
        let c = PromptComposer.compose()
        XCTAssertEqual(c.personaName, "Default")
        XCTAssertTrue(c.full.hasPrefix(PromptComposer.defaultPersonaText))
    }

    func testLLMManagerInstallsComposedPrompt() {
        let m = LLMManager()
        XCTAssertEqual(m.local.persona, PromptComposer.defaultPersonaText)
        XCTAssertEqual(m.local.protectedSuffix, m.composed.suffix)
    }

    /// Acceptance (R2): instruction <= 250 tokens with the loaded tokenizer.
    func testInstructionTokenBudgetWithLoadedTokenizer() async throws {
        let path = try XCTUnwrap(ModelRegistry.llmModelPath, "Qwen3.5-2B GGUF missing")
        var o = LlamaLoadOptions(); o.contextSize = 512
        let ctx = try LlamaContext.create(path: path, options: o)
        let n = await ctx.tokenCount(MoodPrompt.instruction())
        print("instruction_tokens=\(n)")
        XCTAssertLessThanOrEqual(n, MoodPrompt.tokenTarget, "tuned soft target (M03), hard budget 250")
        XCTAssertLessThanOrEqual(n, MoodPrompt.tokenBudget)
        XCTAssertGreaterThan(n, 40)
    }

    func testSanitizeStripsDanglingMoodFragments() {
        for raw in ["Be kind. [mood:", "Be kind. [ mood : x", "Be kind. [mood:angry:3", "Be kind. [MOOD:sad]"] {
            let t = PromptComposer.sanitizePersona(raw)
            XCTAssertFalse(t.lowercased().contains("mood"), raw)
            XCTAssertTrue(t.contains("Be kind."))
        }
    }

    func testFitterKeepsInstructionWithHugePersona() {
        let c = PromptComposer.compose(persona: String(repeating: "word ", count: 5000))
        let count: (String) -> Int = { $0.count / 4 }
        let input = PromptFitter.Input(systemHead: "<|im_start|>system\n", persona: c.persona, protectedSuffix: c.suffix,
                                       systemTail: "<|im_end|>\n",
                                       turns: [.init(head: "<|im_start|>user\n", body: "hi", tail: "<|im_end|>\n")],
                                       generationPrefix: "<|im_start|>assistant\n")
        let out = PromptFitter.fit(input, budget: 1024, count: count)
        XCTAssertTrue(out.personaTruncated)
        XCTAssertLessThanOrEqual(out.tokens, 1024)
        XCTAssertTrue(out.suffix.hasSuffix(c.instruction))
        XCTAssertTrue(out.prompt.contains(c.instruction))
    }
}
