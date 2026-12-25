import CryptoKit
import XCTest
@testable import Volocal

/// R01a (context plan 4.13): the always-rules. The store, the prompt of both paths, the marker strip, the budget term.
// target: sim (no model, audio, thermal, lock or performance dependency)
@MainActor
final class RuleTests: XCTestCase {
    private func store() -> RuleStore {
        RuleStore(fileURL: FileManager.default.temporaryDirectory.appendingPathComponent("rules-\(UUID().uuidString)/rules.json"))
    }

    /// The remote window the user set for this test (put back afterwards).
    private func remoteWindow(_ tokens: Int) throws {
        let store = SettingsStore.shared, before = store.llm.remote.contextWindow
        try store.set(key: "llm.remote.contextWindow", value: tokens)
        addTeardownBlock { try? store.set(key: "llm.remote.contextWindow", value: before) }
    }

    private func remote(_ llm: LLMManager) -> RemoteOpenAIProvider {
        RemoteOpenAIProvider(config: { RemoteServerConfig() }, systemPrompt: { llm.systemPrompt },
                             systemParts: { (llm.composed.persona, RulesBlock.render(Array(llm.alwaysRules.prefix(llm.remoteRuleCount()))), llm.composed.suffix) })
    }

    // MARK: No rules: nothing changes

    func testWithNoRulesThePromptsAreMains() throws {
        let c = PromptComposer.compose()
        XCTAssertEqual(c.rules, "")
        XCTAssertEqual(c.personaSide, c.persona)
        XCTAssertEqual(c.full, c.persona + c.suffix)
        let llm = LLMManager()
        llm.applyPrompt(c)
        XCTAssertEqual(llm.local.personaSide, c.persona)
        XCTAssertEqual(llm.systemPrompt, c.persona + c.suffix)
        // The remote request's system text is what it was.
        let p = remote(llm)
        let look = LookTool().spec
        XCTAssertEqual(p.wireMessages([ChatMessage(role: .user, content: "hi")], tools: [look])[0].content,
                       c.persona + PromptComposer.suffix(c.suffix, tools: [look.forLocal]))
        // The provider's own persona text is what the local prompt starts from.
        let provider = LocalLlamaProvider()
        XCTAssertEqual(provider.personaSide, provider.persona)
    }

    func testWithNoRulesAPersonaThatHoldsThePhraseRendersAsMainDoes() throws {
        let phrase = "Begin every reply with"
        let c = PromptComposer.compose(persona: "Be kind. \(phrase) a wave. \(phrase) a smile.")
        let llm = LLMManager(); llm.applyPrompt(c)
        let look = LookTool().spec.forLocal
        // Main: the one text (persona + instruction) goes through the replacement, every occurrence of the phrase.
        let lead = "If the user wants you to look at something, read text aloud, describe or identify something, call the look tool first, with no mood tag. Otherwise begin every reply with"
        let main = (c.persona + c.suffix).replacingOccurrences(of: phrase, with: lead)
        XCTAssertEqual(remote(llm).wireMessages([ChatMessage(role: .user, content: "hi")], tools: [LookTool().spec])[0].content, main)
        XCTAssertEqual(PromptComposer.suffix(c.suffix, tools: [look]), c.suffix.replacingOccurrences(of: phrase, with: lead))
    }

    func testRulesThatWereAddedAndRemovedLeaveTheBytesAsTheyWere() throws {
        let s = store(); let llm = LLMManager(); s.llm = llm
        let before = (llm.systemPrompt, llm.local.personaSide, llm.local.protectedSuffix)
        let r = try s.add(text: "Always answer in rhyme.")
        XCTAssertNotEqual(llm.systemPrompt, before.0)
        try s.delete(id: r.id)
        XCTAssertEqual(llm.systemPrompt, before.0)
        XCTAssertEqual(llm.local.personaSide, before.1)
        XCTAssertEqual(llm.local.protectedSuffix, before.2)
    }

    // MARK: Where the rules sit

    func testRulesSitAfterThePersonaAndBeforeTheMoodInstruction() throws {
        let s = store(); let llm = LLMManager(); s.llm = llm
        let plain = PromptComposer.compose()
        try s.add(text: "Rule one.")
        try s.add(text: "Rule two.")
        let full = llm.systemPrompt
        let block = RulesBlock.render(["Rule one.", "Rule two."])
        XCTAssertEqual(full, plain.persona + "\n\n" + block + plain.suffix, "persona, rules, then the instruction, nothing else moved")
        XCTAssertTrue(full.hasSuffix(plain.instruction), "the mood instruction is still last")
        XCTAssertEqual(llm.composed.suffix, plain.suffix, "the instruction's bytes are unchanged")
        XCTAssertEqual(llm.local.protectedSuffix, plain.suffix)
        XCTAssertEqual(llm.local.personaSide, plain.persona + "\n\n" + block)
        let a = try XCTUnwrap(full.range(of: "Rule one.")), b = try XCTUnwrap(full.range(of: "Rule two."))
        XCTAssertLessThan(try XCTUnwrap(full.range(of: plain.persona)).upperBound, a.lowerBound)
        XCTAssertLessThan(a.lowerBound, b.lowerBound, "list order is injection order")
        XCTAssertLessThan(b.upperBound, try XCTUnwrap(full.range(of: plain.instruction)).lowerBound)
    }

    func testRulesAreOutsideThePersonaTokenLimit() async throws {
        let s = store(); let llm = LLMManager(); s.llm = llm
        let count: (String) async -> Int = { $0.split(separator: " ").count }
        let rule = String(repeating: "keep this rule whole ", count: 400)   // 1,600 words, far over a quarter of 1,024
        try s.add(text: rule)
        let fit = await PromptComposer.composeFitted(persona: "short persona", nCtx: 1024, count: count)
        XCTAssertFalse(fit.truncated)
        llm.applyPrompt(fit.composed)
        let ruleTokens = await count(rule)
        XCTAssertGreaterThan(ruleTokens, PromptComposer.personaTokenLimit(nCtx: 1024))
        XCTAssertEqual(llm.composed.rules, RulesBlock.render([rule.trimmingCharacters(in: .whitespaces)]), "the rule is in the prompt in full")
        XCTAssertEqual(llm.composed.persona, "short persona")
    }

    // MARK: The user's text

    func testMarkerStripRemovesMarkersAndKeepsTheRestAsWritten() throws {
        let s = store()
        try s.add(text: "  Be brief [mood:angry] and <!--mood--> kind.\nSecond line,  two spaces.  ")
        let t = s.alwaysTexts[0]
        XCTAssertFalse(t.lowercased().contains("[mood"))
        XCTAssertFalse(t.contains("<!--"))
        for kept in ["Be brief", "and", "kind.", "Second line,  two spaces."] { XCTAssertTrue(t.contains(kept), kept) }
        try s.add(text: "Copy: \(MoodPrompt.instruction()) end")
        XCTAssertFalse(s.alwaysTexts[1].contains("[mood"))
        XCTAssertTrue(s.alwaysTexts[1].hasPrefix("Copy:") && s.alwaysTexts[1].hasSuffix("end"))
        try s.add(text: "[mood:sad]")
        XCTAssertEqual(s.alwaysTexts.count, 2, "a rule left empty by the strip is not injected")
        XCTAssertEqual(s.rules[0].text, "Be brief [mood:angry] and <!--mood--> kind.\nSecond line,  two spaces.", "the stored text is as written, trimmed only")
    }

    func testARuleThatHoldsThePhraseIsKeptAsWrittenAndTheInstructionStaysLast() throws {
        try remoteWindow(36_864)
        let s = store(); let llm = LLMManager(); s.llm = llm
        let phrase = "Begin every reply with"
        try s.add(text: "Say it: \(phrase) a joke.")
        let look = LookTool().spec
        let wired = remote(llm).wireMessages([ChatMessage(role: .user, content: "hi")], tools: [look])[0].content
        XCTAssertTrue(wired.contains("Say it: \(phrase) a joke."), "the rule's own words are not rewritten by the tool lead")
        XCTAssertTrue(wired.hasSuffix(PromptComposer.suffix(llm.composed.suffix, tools: [look.forLocal])))
        XCTAssertEqual(llm.local.protectedSuffix, PromptComposer.compose().suffix)
    }

    // MARK: Both paths

    func testRulesReachTheRemoteRequest() throws {
        try remoteWindow(36_864)
        let s = store(); let llm = LLMManager(); s.llm = llm
        try s.add(text: "Always end with the word kumquat.")
        let p = remote(llm)
        let system = p.wireMessages([ChatMessage(role: .user, content: "hi")])[0].content
        XCTAssertTrue(system.contains("Always end with the word kumquat."))
        XCTAssertEqual(system, llm.composed.persona + "\n\n" + RulesBlock.render(["Always end with the word kumquat."]) + llm.composed.suffix)
        let body = RemoteOpenAIProvider.requestBody(messages: p.wireMessages([ChatMessage(role: .user, content: "hi")]), params: .voiceDefault,
                                                    config: RemoteServerConfig(), thinkingOff: true, tools: [])
        let data = try JSONSerialization.data(withJSONObject: body)
        XCTAssertTrue(String(decoding: data, as: UTF8.self).contains("kumquat"))
    }

    func testRulesReachTheLocalPromptThroughTheFitter() async throws {
        let s = store(); let llm = LLMManager(); s.llm = llm
        try s.add(text: "Always end with the word kumquat.")
        let c = llm.composed
        let template = ChatTemplates.qwen3
        let built = await LocalLlamaProvider.assemble(
            conversation: [ChatMessage(role: .user, content: "hello")], counts: [2], hint: 0, room: 8_000,
            persona: llm.composed.persona, rules: llm.alwaysRules, protectedSuffix: c.suffix, renderTools: [], tooling: nil, template: template, thinking: .off,
            onWindow: { _, _ in }, reserve: { 100 }, imageTokens: { _ in 0 },
            fit: { input, reserve in PromptFitter.fit(input, budget: 8_000 - reserve, count: { PromptUnchangedTests.count($0) }) },
            limit: 8_000, promptTokens: { PromptUnchangedTests.count($0) })
        let prompt = built.prompt
        let rule = try XCTUnwrap(prompt.range(of: "Always end with the word kumquat."))
        let instruction = try XCTUnwrap(prompt.range(of: c.instruction))
        XCTAssertLessThan(try XCTUnwrap(prompt.range(of: c.persona)).upperBound, rule.lowerBound)
        XCTAssertLessThan(rule.upperBound, instruction.lowerBound)
    }

    // MARK: Too big for the window

    private static let rulesPersona = (0..<400).map { "persona\($0)" }.joined(separator: " ")
    private static let instruction = PromptComposer.separator + "INSTRUCTION: begin with a mood tag"
    private func fitInput(_ rules: [String], persona: String = RuleTests.rulesPersona) -> PromptFitter.Input {
        PromptFitter.Input(systemHead: "<s>", persona: persona, ruleTexts: rules, protectedSuffix: Self.instruction, systemTail: "</s>",
                           turns: [PromptFitter.Turn(head: "<u>", body: "hello there", tail: "</u>")], generationPrefix: "<a>")
    }

    func testTheFitterCutsThePersonaAsWithoutRulesAndKeepsTheRulesWhole() {
        let count = PromptUnchangedTests.count
        let rules = ["First rule, kept whole.", "Second rule, kept whole."]
        let plain = PromptFitter.fit(fitInput([]), budget: 300, count: count)
        let out = PromptFitter.fit(fitInput(rules), budget: 300, count: count)
        XCTAssertTrue(plain.personaTruncated)
        XCTAssertEqual(out.persona, plain.persona, "the persona is cut exactly as main cuts it: the rules never take room from it")
        XCTAssertEqual(out.rules, PromptComposer.separator + RulesBlock.render(rules))
        XCTAssertTrue(out.prompt.contains(RulesBlock.render(rules)), "the rules are whole")
        XCTAssertEqual(out.suffix, Self.instruction, "the instruction is never cut because of rules")
        XCTAssertFalse(out.suffixTruncated)
    }

    /// A system block built as the app builds it, over the fake tokenizer.
    private func system(_ persona: String, _ rulesPart: String) -> String { "<s>" + persona + rulesPart + Self.instruction + "</s>" }

    func testTheSelectionTakesWholeRulesInOrderAndNeverCutsThePersonaForThem() {
        let count = PromptUnchangedTests.count
        let a = "Rule A, short.", b = "Rule B, short.", c = String(repeating: "Rule C is very long indeed. ", count: 40)
        let short = "You are terse."
        func used(_ rules: [String], persona: String, allowed: Int) -> Int { RulesBlock.select(rules, persona: persona, allowed: allowed, count: count, system: system) }
        let both = count(system(short, RulesBlock.part([a, b])))
        XCTAssertEqual(used([a, b, c], persona: short, allowed: both), 2, "the fitting rules are in, the one that does not fit is out whole")
        XCTAssertEqual(used([a, b, c], persona: short, allowed: both - 1), 1)
        XCTAssertEqual(used([c, a], persona: short, allowed: both), 0, "after one that does not fit nothing is in: the list order is the priority")
        XCTAssertEqual(used([], persona: short, allowed: 10_000), 0)
        // A persona that overflows is cut as without rules, which fills the allowance: there is no room left for a rule that would
        // fit only if the persona were cut further.
        let allowed = 60
        XCTAssertGreaterThan(count(system(Self.rulesPersona, "")), allowed)
        XCTAssertEqual(used([a], persona: Self.rulesPersona, allowed: allowed), 0)
        XCTAssertGreaterThan(count(system(String(Self.rulesPersona.prefix(10)), RulesBlock.part([a]))), 0)
    }

    /// `fit` with no rules is main's: the prompts of `PromptFitter` at 8a32f42c for the same input, as sha256 (a persona that overflows,
    /// the history cut, and the last resort that cuts the instruction).
    func testWithNoRulesTheFitterEqualsMains() {
        let count = PromptUnchangedTests.count
        let persona = (0..<300).map { "persona\($0)" }.joined(separator: " ")
        let turns = [PromptFitter.Turn(head: "<u>", body: "older question about things", tail: "</u>", group: 1, source: 0),
                     PromptFitter.Turn(head: "<a>", body: "older answer", tail: "</a>", group: 1, source: 1),
                     PromptFitter.Turn(head: "<u>", body: "hello there", tail: "</u>", group: 2, source: 2)]
        let input = PromptFitter.Input(systemHead: "<s>", persona: persona, protectedSuffix: "\n\nINSTRUCTION: begin with a mood tag", systemTail: "</s>",
                                       turns: turns, generationPrefix: "<a>")
        let main: [(budget: Int, tokens: Int, personaChars: Int, suffixCut: Bool, sha: String)] = [
            (300, 300, 1133, false, "6a83a2ceebc381d72bc15aef959937e4f72a2827e232970aa99e31156f7f377a"),
            (120, 120, 413, false, "c0cb7bccc04cea4ed8e9e39989e7764da40aceb411edd6c32e2723dac14e70e8"),
            (40, 40, 93, false, "5934b65ecc6ab81bf05e956d002320818a4d0b17bb367e2b5ef16dfe2a338402"),
            (12, 12, 0, true, "1c14af958208e02340ce8d4a3b700e6b954d34a47370dc730482171c765f29f0")]
        for m in main {
            let o = PromptFitter.fit(input, budget: m.budget, count: count)
            XCTAssertEqual(o.tokens, m.tokens, "budget \(m.budget)")
            XCTAssertEqual(o.persona.count, m.personaChars, "budget \(m.budget)")
            XCTAssertEqual(o.suffixTruncated, m.suffixCut, "budget \(m.budget)")
            XCTAssertEqual(SHA256.hash(data: Data(o.prompt.utf8)).map { String(format: "%02x", $0) }.joined(), m.sha, "budget \(m.budget)")
            XCTAssertEqual(o.rules, ""); XCTAssertEqual(o.rulesUsed, 0)
        }
    }

    func testPromptRulAndRulesStateAgreeWhenTheRuleFitsOnlyIfThePersonaWereCut() async throws {
        let rule = "Keep it short."
        let persona = String(repeating: "You are a friendly companion who talks a lot. ", count: 60)
        let p = LocalLlamaProvider()
        p.persona = persona
        p.alwaysRuleTexts = [rule]
        p.protectedSuffix = PromptComposer.separator + MoodPrompt.instruction()
        // The window leaves the persona less than it needs: the persona is cut (as without rules) and a rule would fit only by cutting it more.
        let window = 700
        let snap = await p.budgetSnapshot(window: window)
        XCTAssertEqual(snap.budget.rulesUsed, 0)
        XCTAssertEqual(snap.budget.rules, 0, "rul counts only what is in the prompt")
        XCTAssertEqual(p.ruleSelection(window: window), 0)
        // The fitter's persona is main's cut: the same input without rules and with the (empty) selection give the same bytes.
        let count = PromptUnchangedTests.count
        func fit(_ rules: [String]) -> PromptFitter.Output {
            PromptFitter.fit(PromptFitter.Input(systemHead: "<s>", persona: persona, ruleTexts: rules, protectedSuffix: p.protectedSuffix, systemTail: "</s>",
                                                turns: [PromptFitter.Turn(head: "<u>", body: "hi", tail: "</u>")], generationPrefix: "<a>"),
                             budget: 300, count: count)
        }
        let chosen = Array(p.alwaysRuleTexts.prefix(p.ruleSelection(window: window)))
        XCTAssertEqual(fit(chosen).prompt, fit([]).prompt)
        // With room, the rule is in everywhere at once.
        let roomy = await p.budgetSnapshot(window: 36_864)
        XCTAssertEqual(roomy.budget.rulesUsed, 1)
        XCTAssertGreaterThan(roomy.budget.rules, 0)
        XCTAssertEqual(p.ruleSelection(window: 36_864), 1)
    }

    func testTheSelectionFollowsTheToolSetAtOnce() {
        let p = LocalLlamaProvider()
        p.persona = "You are terse."
        p.protectedSuffix = PromptComposer.separator + MoodPrompt.instruction()
        p.alwaysRuleTexts = ["Short rule."]
        var differs = false
        for window in stride(from: 300, through: 4_000, by: 1) {
            p.promptTools = []
            let without = p.ruleSelection(window: window)
            p.promptTools = [LookTool().spec]
            let with = p.ruleSelection(window: window)
            XCTAssertLessThanOrEqual(with, without, "a tool takes room: it never lets a rule in")
            if with < without { differs = true; break }
        }
        XCTAssertTrue(differs, "a window exists where offering the look tool leaves the rule out: the tool terms are measured on every ask")
    }

    func testRemoteOnlyWithNoLocalModelLeavesOutARuleThatDoesNotFitTheRemoteWindow() throws {
        let store = SettingsStore.shared
        let before = store.llm.remote.contextWindow
        defer { try? store.set(key: "llm.remote.contextWindow", value: before); RemoteWindowLookup.forget() }
        RemoteWindowLookup.forget()   // what an earlier suite's lookup of the shared endpoint cached is not this test's window
        let s = self.store(); let llm = LLMManager(); s.llm = llm
        XCTAssertNil(llm.local.context, "no local model is loaded")
        try s.add(text: String(repeating: "A long rule that will not fit. ", count: 40))
        try store.set(key: "llm.remote.contextWindow", value: 600)
        XCTAssertEqual(llm.remoteRuleCount(), 0)
        let sent = remote(llm).wireMessages([ChatMessage(role: .user, content: "hi")])[0].content
        XCTAssertFalse(sent.contains("A long rule"), "the rule is left out whole")
        XCTAssertTrue(sent.hasSuffix(llm.composed.suffix), "the instruction is present")
        try store.set(key: "llm.remote.contextWindow", value: 36_864)
        XCTAssertEqual(llm.remoteRuleCount(), 1)
        XCTAssertTrue(remote(llm).wireMessages([ChatMessage(role: .user, content: "hi")])[0].content.contains("A long rule"))
    }

    func testTheBudgetReportsWhichRulesAreInAndWhenTheTermsDoNotFit() async {
        let p = LocalLlamaProvider()
        p.persona = "You are terse."
        let short = "Short rule.", long = String(repeating: "A long rule. ", count: 200)
        p.alwaysRuleTexts = [short, long, short]
        let small = await p.budgetSnapshot(window: 1_024)
        XCTAssertEqual(small.budget.rulesTotal, 3)
        XCTAssertEqual(small.budget.rulesUsed, 1, "the short one is in, the long one is out whole, and so is everything after it")
        XCTAssertTrue(small.budget.termsFit)
        XCTAssertEqual(small.budget.json["rulesUsed"] as? Int, 1)
        XCTAssertEqual(small.budget.rules, (PromptComposer.separator + RulesBlock.render([short])).utf8.count, "rul is only what is in the prompt")
        let big = await p.budgetSnapshot(window: 36_864)
        XCTAssertEqual(big.budget.rulesUsed, 3)
        XCTAssertEqual(p.ruleSelection(window: 1_024), 1, "the remote path's selection is the same arithmetic against its own window")
        XCTAssertEqual(p.ruleSelection(window: 36_864), 3)
        let none = await p.budgetSnapshot(window: 64)   // not even the instruction-free system block and the reply reserve fit
        XCTAssertEqual(none.budget.rulesUsed, 0)
        XCTAssertFalse(none.budget.termsFit)
    }

    func testTheRemoteSelectionIsTheSameArithmeticAgainstItsOwnWindow() throws {
        let s = store(); let llm = LLMManager(); s.llm = llm
        try s.add(text: "Short rule.")
        try s.add(text: String(repeating: "A long rule. ", count: 400))
        XCTAssertEqual(llm.local.ruleSelection(window: 36_864), 2)
        XCTAssertEqual(llm.local.ruleSelection(window: 2_048), 1, "the short one is in, the long one out whole")
        XCTAssertEqual(llm.local.ruleSelection(window: 64), 0)
    }

    func testRulTermIsMeasuredAndSubtractedFromTheHistoryRoom() async throws {
        let p = LocalLlamaProvider()
        p.persona = "You are terse."
        let none = await p.budgetSnapshot(window: 4_096)
        XCTAssertEqual(none.budget.rules, 0)
        let block = RulesBlock.render(["Always end with the word kumquat.", "Never mention the weather."])
        p.alwaysRuleTexts = ["Always end with the word kumquat.", "Never mention the weather."]
        let with = await p.budgetSnapshot(window: 4_096)
        XCTAssertGreaterThan(with.budget.rules, 0)
        XCTAssertEqual(with.budget.system, none.budget.system, "sys is the system block without the rules")
        XCTAssertEqual(with.budget.rules, (PromptComposer.separator + block).utf8.count, "no model loaded: the added UTF-8 bytes, never fewer than the tokens")
        XCTAssertEqual(none.budget.historyRoom - with.budget.historyRoom, with.budget.rules, "H falls by exactly rul")
        XCTAssertEqual(with.budget.json["rul"] as? Int, with.budget.rules)
    }

    // MARK: The store

    func testRulesPersistAndSurviveResetChatAndEraseMemory() async throws {
        let s = store()
        let pipeline = VoicePipeline()
        pipeline.llmManager.local.contextParams.nCtx = 36_864   // no model is loaded: the size the active model would get
        s.llm = pipeline.llmManager
        let a = try s.add(text: "First.")
        let b = try s.add(text: "Second.", enabled: false)
        let recorder = TimelineRecorder(store: TimelineStore(url: FileManager.default.temporaryDirectory.appendingPathComponent("rules-tl-\(UUID().uuidString)/timeline.sqlite")))
        await pipeline.attachTimeline(recorder)   // Erase memory empties the live window through this hook
        pipeline.conversationHistory = [ConversationMessage(role: .user, text: "hello"), ConversationMessage(role: .assistant, text: "hi")]
        let before = pipeline.llmManager.systemPrompt
        pipeline.resetChat()
        XCTAssertTrue(pipeline.conversationHistory.isEmpty, "Reset chat ran")
        pipeline.conversationHistory = [ConversationMessage(role: .user, text: "again")]
        await recorder.erase()
        XCTAssertTrue(pipeline.conversationHistory.isEmpty, "Erase memory ran")
        XCTAssertEqual(s.rules.map(\.id), [a.id, b.id])
        XCTAssertEqual(s.alwaysTexts, ["First."])
        XCTAssertEqual(pipeline.llmManager.systemPrompt, before, "the prompt still carries the rules")
        let fresh = RuleStore(fileURL: s.fileURL)
        XCTAssertEqual(fresh.rules.map(\.id), [a.id, b.id])
        XCTAssertEqual(fresh.rules.map(\.text), ["First.", "Second."])
        XCTAssertEqual(fresh.rules.map(\.enabled), [true, false])
    }

    func testReorderEditDeleteAndOff() throws {
        let s = store(); let llm = LLMManager(); s.llm = llm
        let a = try s.add(text: "A"), b = try s.add(text: "B"), c = try s.add(text: "C")
        XCTAssertNotEqual(a.id, b.id)
        XCTAssertEqual(llm.alwaysRules, ["A", "B", "C"])
        try s.move(id: c.id, by: -1)
        XCTAssertEqual(llm.alwaysRules, ["A", "C", "B"])
        try s.move(id: a.id, by: -1)
        XCTAssertEqual(s.rules.map(\.text), ["A", "C", "B"], "at the top nothing moves")
        try s.move(id: a.id, by: 1)
        XCTAssertEqual(llm.alwaysRules, ["C", "A", "B"])
        try s.update(id: c.id, enabled: false)
        XCTAssertEqual(llm.alwaysRules, ["A", "B"], "off: absent from the prompt, kept in the list")
        XCTAssertFalse(llm.systemPrompt.contains("C\n"), "the switched-off rule is not in the prompt")
        XCTAssertEqual(s.rules.count, 3)
        try s.update(id: b.id, text: "  B edited \n")
        XCTAssertEqual(s.rule(id: b.id)?.text, "B edited")
        XCTAssertEqual(llm.alwaysRules, ["A", "B edited"])
        XCTAssertThrowsError(try s.update(id: b.id, text: "   "))
        try s.delete(id: b.id)
        XCTAssertEqual(llm.alwaysRules, ["A"])
        try s.delete(id: a.id); try s.delete(id: c.id)
        XCTAssertEqual(llm.composed.rules, "")
        XCTAssertThrowsError(try s.delete(id: a.id))
    }

    func testOneMalformedRuleDoesNotDiscardTheOthers() throws {
        let s = store()
        let good = Rule(text: "Good.")
        let json = """
        {"version":1,"rules":[{"id":"\(good.id.uuidString)","text":"Good.","enabled":true},{"id":"nope","text":1}]}
        """
        try json.write(to: s.fileURL, atomically: true, encoding: .utf8)
        XCTAssertEqual(RuleStore(fileURL: s.fileURL).rules.map(\.text), ["Good."])
    }

    func testTheSettingsShellHasARulesTab() {
        XCTAssertTrue(SettingsTab.allCases.contains(.rules))
        XCTAssertEqual(SettingsTab(word: "Rules"), .rules)
    }
}
