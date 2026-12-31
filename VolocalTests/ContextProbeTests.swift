import XCTest
@testable import Volocal

// target: sim (pure logic of the C01 probes: mechanism choice, swap-way choice, prewarm boundary, statistics, calibration file, new context params; no model, audio or device memory dependency)
final class ContextProbeTests: XCTestCase {
    // MARK: Mechanism and swap way (4.4: the first that works)

    func testMechanismChoiceTakesTheFirstThatWorks() {
        XCTAssertEqual(BuildMechanism.choose(.init(inPlaceWorks: true, sharedCellsWorks: true, secondContextWorks: true)), .inPlace)
        XCTAssertEqual(BuildMechanism.choose(.init(inPlaceWorks: false, sharedCellsWorks: true, secondContextWorks: true)), .sharedCells)
        XCTAssertEqual(BuildMechanism.choose(.init(inPlaceWorks: false, sharedCellsWorks: false, secondContextWorks: true)), .secondContext)
        XCTAssertNil(BuildMechanism.choose(.init()))
    }

    func testSwapWayChoiceTakesTheFirstVerified() {
        XCTAssertEqual(SwapWay.choose(verified: [.stateCopy, .seqCopy]), .seqCopy)
        XCTAssertEqual(SwapWay.choose(verified: [.contextStateCopy, .stateCopy]), .stateCopy)
        XCTAssertEqual(SwapWay.choose(verified: [.contextStateCopy]), .contextStateCopy)
        XCTAssertNil(SwapWay.choose(verified: []))
        XCTAssertEqual(BuildMechanism.allCases.map(\.rawValue), [1, 2, 3])
    }

    // MARK: Prewarm boundary (two-render method)

    func testCommonPrefixOfTextAndTokens() {
        XCTAssertEqual(PrewarmBoundary.commonPrefix("abcXdef", "abcYdef"), "abc")
        XCTAssertEqual(PrewarmBoundary.commonPrefix("same", "same"), "same")
        XCTAssertEqual(PrewarmBoundary.commonPrefix("é1", "é2"), "é")
        XCTAssertEqual(PrewarmBoundary.commonPrefix([1, 2, 3, 4] as [Int32], [1, 2, 9] as [Int32]), 2)
        XCTAssertEqual(PrewarmBoundary.commonPrefix([Int32](), [1] as [Int32]), 0)
    }

    /// A tokenizer that fuses the last prefix character with the first user character: the boundary moves one token earlier.
    func testBoundaryMovesBackWhenTheLastPrefixTokenFusesWithTheUserText() {
        // One token per character, except that ">A" and ">Z" are each a single (different) token.
        func tok(_ s: String) -> [Int32] {
            var out: [Int32] = []
            let cs = Array(s.unicodeScalars)
            var i = 0
            while i < cs.count {
                if cs[i] == ">", i + 1 < cs.count, cs[i + 1] == "A" || cs[i + 1] == "Z" { out.append(1000 + Int32(cs[i + 1].value)); i += 2 } else { out.append(Int32(cs[i].value)); i += 1 }
            }
            return out
        }
        let r = PrewarmBoundary.analyze(renderA: "<u>\nAlpha", renderB: "<u>\nZulu", tokenize: tok)
        XCTAssertEqual(r.prefixText, "<u>\n")
        XCTAssertTrue(r.exact)
        XCTAssertEqual(r.boundaryTokens, 4)
        let fused = PrewarmBoundary.analyze(renderA: ">Alpha", renderB: ">Zulu", tokenize: tok)
        XCTAssertEqual(fused.prefixText, ">")
        XCTAssertEqual(fused.commonTokens, 0)
        XCTAssertEqual(fused.prefixTokens, 1)
        XCTAssertFalse(fused.exact)
        XCTAssertEqual(fused.boundaryTokens, 0)
    }

    /// On every built-in template the two renders share the whole conversation up to the user text, and the shared text is the
    /// part a break can read ahead.
    func testEveryTemplateSharesTheConversationBeforeTheUserText() {
        for t in ChatTemplates.all {
            func render(_ u: String) -> String {
                t.render([ChatMessage(role: .system, content: "You are Pip."), ChatMessage(role: .user, content: "Hello."),
                          ChatMessage(role: .assistant, content: "Hi there."), ChatMessage(role: .user, content: u)],
                         addGenerationPrompt: true, thinking: .off, continueFinalAssistant: false)
            }
            let a = render(PrewarmBoundary.userTextA), b = render(PrewarmBoundary.userTextB)
            let common = PrewarmBoundary.commonPrefix(a, b)
            XCTAssertTrue(common.contains("Hi there."), "\(t.id): the shared text covers the whole previous exchange")
            XCTAssertFalse(common.contains("Alpha") || common.contains("Zulu"), "\(t.id): the user text is where the renders differ")
            XCTAssertGreaterThan(a.count, common.count)
        }
    }

    // MARK: Statistics and probe text

    func testPercentilesAndSummary() {
        XCTAssertEqual(ProbeStats.percentile([], 0.5), 0)
        XCTAssertEqual(ProbeStats.percentile([5, 1, 3], 0.5), 3)
        XCTAssertEqual(ProbeStats.percentile((1...20).map(Double.init), 0.95), 19)
        let s = ProbeStats.summary([10, 20, 30])
        XCTAssertEqual(s["n"] as? Int, 3)
        XCTAssertEqual(s["max"] as? Double, 30)
        XCTAssertEqual(ProbeStats.summary([])["n"] as? Int, 0)
        XCTAssertEqual(ProbeStats.commonTokens([1, 2, 3], [1, 2, 4]), 2)
    }

    @MainActor
    func testProbeTextIsDeterministicAndSizedFromTheRequestedTokens() {
        let count: (String) -> Int = { $0.split(separator: " ").count }
        let a = HarnessCommandsContext.ProbeText.passage("x", tokens: 200, count: count)
        XCTAssertEqual(a, HarnessCommandsContext.ProbeText.passage("x", tokens: 200, count: count))
        XCTAssertNotEqual(a, HarnessCommandsContext.ProbeText.passage("y", tokens: 200, count: count))
        XCTAssertGreaterThanOrEqual(count(a), 200)
        XCTAssertLessThan(count(a), 200 + 20)
        XCTAssertGreaterThan(HarnessCommandsContext.ProbeText.passage("x", tokens: 400, count: count).count, a.count)
    }

    func testStopFlagRecordsWhenItWasSet() {
        let s = ProbeStop()
        XCTAssertFalse(s.isSet)
        XCTAssertEqual(s.setTime, 0)
        s.set()
        XCTAssertTrue(s.isSet)
        let t = s.setTime
        XCTAssertGreaterThan(t, 0)
        s.set()
        XCTAssertEqual(s.setTime, t, "a second set keeps the first time")
        s.clear()
        XCTAssertFalse(s.isSet)
    }

    // MARK: Calibration file

    func testCalibrationRoundTripAndMerge() throws {
        var c = ContextCalibration()
        c.merge(model: "qwen35", .init(arch: "qwen35", trimAccepted: nil, systemTrimAccepted: false, mechanism: 2, swapWay: 1,
                                       prewarmBoundaryExact: true, prewarmGainMs: 40, baseline: nil))
        c.models["qwen35"]?.baseline = .init(nCtx: 36864, readTokensPerSecond: 400, firstTokenMs: 900, firstAudioMs: 1500, stopLatencyMs: 120, footprintMB: 2700)
        // A later mechanism run replaces the verdict and keeps the baseline measured before it.
        c.merge(model: "qwen35", .init(arch: "qwen35", trimAccepted: nil, systemTrimAccepted: false, mechanism: 3, swapWay: 2,
                                       prewarmBoundaryExact: true, prewarmGainMs: 55, baseline: nil))
        XCTAssertEqual(c.models["qwen35"]?.mechanism, 3)
        XCTAssertEqual(c.models["qwen35"]?.baseline?.nCtx, 36864)
        let back = try ContextCalibration.decode(c.encoded())
        XCTAssertEqual(back, c)
    }

    /// What `scripts/c01-calibration.py` writes: a baseline-only entry carries no trim verdict; a mechanism entry carries no baseline.
    func testCalibrationEntriesAsTheMergeScriptWritesThem() throws {
        let json = #"""
        {"version":1,"models":{
          "volocal-v5-q4_k_s":{"arch":"qwen35","trimAccepted":false,"systemTrimAccepted":false,"inPlaceReplyIdentical":false,"inPlaceCommonTokens":3,"mechanism":2,"swapWay":1,"prewarmBoundaryExact":true,"prewarmGainMs":41.5,
            "baseline":{"nCtx":36864,"firstTokenMs":900,"firstAudioMs":1500,"readTokensPerSecond":400,"stopLatencyMs":120,"footprintMB":2700},
            "baselineOverride":{"nCtx":4096,"firstTokenMs":300,"firstAudioMs":800}},
          "gemma-3-1b-q4_k_m":{"arch":"gemma3","baseline":{"nCtx":32768,"firstTokenMs":500}}}}
        """#
        let c = try ContextCalibration.decode(Data(json.utf8))
        let q = try XCTUnwrap(c.models["volocal-v5-q4_k_s"])
        XCTAssertEqual(q.mechanism, 2)
        XCTAssertEqual(q.inPlaceReplyIdentical, false)
        XCTAssertEqual(q.inPlaceCommonTokens, 3)
        XCTAssertEqual(q.baseline?.nCtx, 36864)
        XCTAssertEqual(q.baselineOverride?.nCtx, 4096)
        XCTAssertEqual(BuildMechanism(rawValue: try XCTUnwrap(q.mechanism)), .sharedCells)
        XCTAssertEqual(SwapWay(rawValue: try XCTUnwrap(q.swapWay)), .seqCopy)
        let g = try XCTUnwrap(c.models["gemma-3-1b-q4_k_m"])
        XCTAssertNil(g.trimAccepted, "a baseline-only entry has no trim verdict, not an invented false")
        XCTAssertNil(g.mechanism)
        XCTAssertEqual(try ContextCalibration.decode(c.encoded()), c)
    }

    func testShippedCalibrationFileDecodes() throws {
        let url = try XCTUnwrap(Bundle.main.url(forResource: "context-calibration", withExtension: "json"), "context-calibration.json is a bundle resource")
        let c = try ContextCalibration.decode(Data(contentsOf: url))
        XCTAssertEqual(c.version, 1)
        for (key, m) in c.models {
            XCTAssertFalse(m.arch.isEmpty, key)
            if let way = m.swapWay { XCTAssertNotNil(SwapWay(rawValue: way), key) }
            if let mech = m.mechanism { XCTAssertNotNil(BuildMechanism(rawValue: mech), key) }
        }
    }

    // MARK: The trigger of 4.4

    /// The worked example of 4.4: H = 35,944, e = 200, 40-token notes, v·b = 3,200, 190-token system block, 570 tokens of fixed blocks.
    func testTriggerReproducesThePlansWorkedExample() throws {
        XCTAssertEqual(BuildTrigger.k(build: 6680, exchange: 200, readPerBreak: 3200), 3)
        XCTAssertEqual(BuildTrigger.k(build: 6680, exchange: 200, readPerBreak: 200), nil, "the breaks give less reading than the conversation adds")
        let r = try XCTUnwrap(BuildTrigger.due(window: 35_944, system: 190, fixed: 570, exchange: 200, note: 40, readPerBreak: 3200))
        XCTAssertEqual(r.k, 3)
        XCTAssertEqual(r.coveredExchanges, 139)
        XCTAssertEqual(r.depth, 28_200, "the first whole exchange past the plan's 28,064")
        XCTAssertEqual(r.buildTokens, 190 + 570 + 139 * 40 + 400)
        XCTAssertLessThan(35_944 - r.depth, r.buildTokens + 2 * r.k * 200)
        XCTAssertGreaterThanOrEqual(35_944 - (r.depth - 200), (190 + 570 + 138 * 40 + 400) + 2 * 3 * 200 - 1, "one exchange earlier it was not yet due")
    }

    func testTriggerMovesEarlierWhenReadingIsSlowerAndNeverPastTheWindow() throws {
        let fast = try XCTUnwrap(BuildTrigger.due(window: 20_000, system: 190, fixed: 0, exchange: 200, note: 40, readPerBreak: 6400))
        let slow = try XCTUnwrap(BuildTrigger.due(window: 20_000, system: 190, fixed: 0, exchange: 200, note: 40, readPerBreak: 1000))
        XCTAssertLessThan(slow.depth, fast.depth)
        XCTAssertLessThanOrEqual(fast.depth, 20_000)
        XCTAssertNil(BuildTrigger.due(window: 0, system: 190, fixed: 0, exchange: 200, note: 40, readPerBreak: 1000))
    }

    // MARK: Context params for the probes

    func testSequenceParamsRoundTripThroughJSONAndApply() throws {
        var p = ContextInitParams()
        XCTAssertEqual(p.nSeqMax, 1)
        XCTAssertFalse(p.kvUnified)
        XCTAssertNil(p.swaFull)
        p = try p.applying(["nSeqMax": 2, "kvUnified": true, "swaFull": true])
        XCTAssertEqual(p.nSeqMax, 2)
        XCTAssertTrue(p.kvUnified)
        XCTAssertEqual(p.swaFull, true)
        XCTAssertEqual(p.json["nSeqMax"] as? Int, 2)
        XCTAssertEqual(p.json["kvUnified"] as? Bool, true)
        let again = try JSONDecoder().decode(ContextInitParams.self, from: JSONEncoder().encode(p))
        XCTAssertEqual(again, p)
        p = try p.applying(["swaFull": NSNull(), "nSeqMax": 0])
        XCTAssertNil(p.swaFull)
        XCTAssertEqual(p.nSeqMax, 1, "a context holds at least one sequence")
    }

    func testSavedParamsWithoutTheNewFieldsKeepTheirDefaults() throws {
        let old = #"{"nCtx":4096,"nBatch":512,"flashAttn":"auto","useMmap":true}"#
        let p = try JSONDecoder().decode(ContextInitParams.self, from: Data(old.utf8))
        XCTAssertEqual(p.nCtx, 4096)
        XCTAssertEqual(p.nSeqMax, 1)
        XCTAssertFalse(p.kvUnified)
        XCTAssertNil(p.swaFull)
    }

    @MainActor
    func testProbeContextParamsCarryTheCellCountAndSequences() {
        let p = HarnessCommandsContext.contextParams(nCtx: 4096, seqs: 2, unified: true, swaFull: true)
        XCTAssertEqual(p.nCtx, 4096)
        XCTAssertEqual(p.nSeqMax, 2)
        XCTAssertTrue(p.kvUnified)
        XCTAssertEqual(p.swaFull, true)
        XCTAssertEqual(HarnessCommandsContext.contextParams(nCtx: 1024).nSeqMax, 1)
    }
}
