import XCTest
@testable import Volocal

/// R01a (context plan 4.13): the always-rules. The store, the prompt of both paths, the marker strip, the budget term.
// target: sim (no model, audio, thermal, lock or performance dependency)
@MainActor
final class RuleTests: XCTestCase {
    private func store() -> RuleStore {
        RuleStore(fileURL: FileManager.default.temporaryDirectory.appendingPathComponent("rules-\(UUID().uuidString)/rules.json"))
    }

    private func remote(_ llm: LLMManager) -> RemoteOpenAIProvider {
        RemoteOpenAIProvider(config: { RemoteServerConfig() }, systemPrompt: { llm.systemPrompt },
                             systemParts: { (llm.composed.persona, llm.composed.rules, llm.composed.suffix) })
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
            conversation: [ChatMessage(role: .user, content: "hello")], counts: [2], hint: 0, historyWindow: HistoryWindow.Config(),
            persona: llm.local.personaSide, protectedSuffix: c.suffix, renderTools: [], tooling: nil, template: template, thinking: .off,
            onWindow: { _, _ in }, reserve: { 100 }, imageTokens: { _ in 0 },
            fit: { input, reserve in PromptFitter.fit(input, budget: 8_000 - reserve, count: { PromptUnchangedTests.count($0) }) })
        let prompt = built.prompt
        let rule = try XCTUnwrap(prompt.range(of: "Always end with the word kumquat."))
        let instruction = try XCTUnwrap(prompt.range(of: c.instruction))
        XCTAssertLessThan(try XCTUnwrap(prompt.range(of: c.persona)).upperBound, rule.lowerBound)
        XCTAssertLessThan(rule.upperBound, instruction.lowerBound)
    }

    // MARK: Too big for the window

    func testTheFitterCutsThePersonaAsBeforeAndNeverTheRules() {
        let count = PromptUnchangedTests.count
        let persona = (0..<400).map { "persona\($0)" }.joined(separator: " ")
        let rules = RulesBlock.render(["First rule, kept whole.", "Second rule, kept whole."])
        let turn = PromptFitter.Turn(head: "<u>", body: "hello there", tail: "</u>")
        func input(rules: String) -> PromptFitter.Input {
            PromptFitter.Input(systemHead: "<s>", persona: persona, rules: rules, protectedSuffix: PromptComposer.separator + "INSTRUCTION", systemTail: "</s>",
                               turns: [turn], generationPrefix: "<a>")
        }
        let budget = 300
        let out = PromptFitter.fit(input(rules: PromptComposer.separator + rules), budget: budget, count: count)
        XCTAssertTrue(out.personaTruncated)
        XCTAssertEqual(out.rules, PromptComposer.separator + rules)
        XCTAssertTrue(out.prompt.contains(rules), "the rules are whole")
        XCTAssertTrue(out.prompt.contains("INSTRUCTION"))
        XCTAssertTrue(persona.hasPrefix(out.persona) && out.persona.count < persona.count)
        // The persona is cut by the fitter's own rule: the longest prefix whose system block leaves room for the newest turn.
        let rest = count(turn.text) + count("<a>")
        func system(_ p: String) -> Int { count("<s>" + p + PromptComposer.separator + rules + PromptComposer.separator + "INSTRUCTION" + "</s>") }
        XCTAssertLessThanOrEqual(system(out.persona) + rest, budget)
        XCTAssertGreaterThan(system(String(persona.prefix(out.persona.count + 1))) + rest, budget)
        // With no rules the fitter's output is what it was.
        let plain = PromptFitter.fit(input(rules: ""), budget: budget, count: count)
        XCTAssertEqual(plain.rules, "")
        XCTAssertTrue(plain.prompt.hasPrefix("<s>" + plain.persona + PromptComposer.separator + "INSTRUCTION</s>"))
        XCTAssertGreaterThan(plain.persona.count, out.persona.count, "the rules took room from the persona, not the other way round")
    }

    func testTheBudgetSaysWhenTheTermsDoNotFit() async {
        let p = LocalLlamaProvider()
        p.persona = "You are terse."
        p.alwaysRules = RulesBlock.render([String(repeating: "A long rule. ", count: 200)])
        let small = await p.budgetSnapshot(window: 256)
        XCTAssertFalse(small.budget.termsFit)
        XCTAssertEqual(small.budget.json["fits"] as? Bool, false)
        XCTAssertEqual(small.budget.historyRoom, 0)
        let big = await p.budgetSnapshot(window: 36_864)
        XCTAssertTrue(big.budget.termsFit)
    }

    // MARK: The budget

    func testRulTermIsMeasuredAndSubtractedFromTheHistoryRoom() async throws {
        let p = LocalLlamaProvider()
        p.persona = "You are terse."
        let none = await p.budgetSnapshot(window: 4_096)
        XCTAssertEqual(none.budget.rules, 0)
        let block = RulesBlock.render(["Always end with the word kumquat.", "Never mention the weather."])
        p.alwaysRules = block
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
