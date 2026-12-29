import XCTest
@testable import Volocal

/// C02 engine jobs on the real model (the iPhone: the Simulator has none): the build lane, the second context and the swap guards (4.4).
@MainActor
final class ContextJobTests: XCTestCase {
    private func modelPath() throws -> String {
        try XCTUnwrap(ModelRegistry.llmModelPath, "Volocal v4 GGUF missing from the app container (run download_models)")
    }

    private func make(_ mechanism: BuildMechanism, way: SwapWay = .seqCopy, seqs: Int = 1) throws -> LlamaContext {
        var o = LlamaLoadOptions()
        o.contextSize = 2048
        o.buildMechanism = mechanism; o.swapWay = way
        if mechanism == .sharedCells || mechanism == .secondContext { o.params.nSeqMax = 2; o.params.kvUnified = true }
        return try LlamaContext.create(path: modelPath(), options: o)
    }

    /// A prompt of `n` filler sentences: both renders end where the user's text begins.
    private func target(_ n: Int) -> JobTarget {
        let head = "<|im_start|>system\nYou are terse.<|im_end|>\n" + (0..<n).map { "<|im_start|>user\nQuestion \($0)?<|im_end|>\n<|im_start|>assistant\nAnswer \($0).<|im_end|>\n" }.joined() + "<|im_start|>user\n"
        return JobTarget(renderA: head + "Alpha<|im_end|>\n<|im_start|>assistant\n", renderB: head + "Zulu<|im_end|>\n<|im_start|>assistant\n", prefixText: head,
                         addSpecial: false, images: [], hints: PrefixHints())
    }

    private func build(_ ctx: LlamaContext, _ t: JobTarget) async throws {
        while true { let p = try await ctx.jobAdvance(.build, target: t, maxChunks: 8); if p.complete { return }; XCTAssertFalse(p.stopped || p.noRoom) }
    }

    func testRegrowingTheSecondContextDropsWhatTheBuildHeld() async throws {
        let ctx = try make(.secondContext)
        _ = try await ctx.jobEnsureSecondContext(cells: 256)
        try await build(ctx, target(6))
        let held = await ctx.jobResident(.build)
        XCTAssertGreaterThan(held, 0)
        _ = try await ctx.jobEnsureSecondContext(cells: 1024)   // regrown: the old context, and what the build held in it, are gone
        let after = await ctx.jobResident(.build)
        XCTAssertEqual(after, 0, "the build never claims entries resident in an empty context")
        try await build(ctx, target(6))
        let swap = try await ctx.jobSwap(target: target(6))
        XCTAssertNotNil(swap)
        XCTAssertEqual(swap?.way, .contextStateCopy)
    }

    func testASecondContextRefusedAtTheTriggerBuildsInSharedCellsAndSwaps() async throws {
        let ctx = try make(.secondContext)   // the provider never calls jobEnsureSecondContext when the fit check refuses it
        let t = target(6)
        try await build(ctx, t)
        let held = await ctx.jobResident(.build)
        XCTAssertGreaterThan(held, 0, "the build is read in the second sequence of the same context")
        let hasSecond = await ctx.jobHasSecondContext
        XCTAssertFalse(hasSecond)
        let swap = try await ctx.jobSwap(target: t)
        XCTAssertEqual(swap?.way, .stateCopy)
        let live = await ctx.jobResident(.live)
        XCTAssertEqual(live, held)
    }

    func testASwapNeverReplacesSequenceZeroAfterAStopOrASuspend() async throws {
        let ctx = try make(.sharedCells)
        let t = target(6)
        try await build(ctx, t)
        ctx.jobStop.set()   // a turn started
        let refused = try await ctx.jobSwap(target: t)
        XCTAssertNil(refused)
        let live = await ctx.jobResident(.live)
        XCTAssertEqual(live, 0, "sequence 0 is as the turn was fitted on it")
        ctx.jobStop.clear()
        ctx.cancelState.suspend()
        let suspended = try await ctx.jobSwap(target: t)
        XCTAssertNil(suspended)
        ctx.cancelState.resume()
        let done = try await ctx.jobSwap(target: t)
        XCTAssertNotNil(done)
        let after = await ctx.jobResident(.live)
        XCTAssertGreaterThan(after, 0)
    }

    func testAnInPlaceRewriteAlsoRefusesAfterAStop() async throws {
        let ctx = try make(.inPlace)
        ctx.jobStop.set()
        let r = try await ctx.jobRewriteInPlace(target: target(4))
        XCTAssertNil(r)
    }

    func testTheShedEntryStopsTheJobAndDropsTheBuild() async throws {
        let ctx = try make(.secondContext)
        _ = try await ctx.jobEnsureSecondContext(cells: 512)
        try await build(ctx, target(4))
        let before = await ctx.buildSheddableBytes
        XCTAssertGreaterThan(before, 0, "the second context's memory is a shed candidate")
        await ctx.shedBuild()
        XCTAssertTrue(ctx.jobStop.isSet)
        let held = await ctx.jobResident(.build)
        let bytes = await ctx.buildSheddableBytes
        XCTAssertEqual(held, 0)
        XCTAssertEqual(bytes, 0)
    }

    /// A note job samples only from its own logits: another decode between two of its steps (the prewarm reads the next prompt with no
    /// output row) used to leave the job nothing to sample from (`get_logits_ith: invalid logits id -1`, an abort in ggml).
    func testANoteJobResumesAfterAnotherDecodeWithTheSameTextAsAnUninterruptedRun() async throws {
        let ctx = try make(.sharedCells)
        var greedy = SamplingParams(); greedy.temperature = 0; greedy.seed = 1
        let prompt = "<|im_start|>user\nName three fruits.<|im_end|>\n<|im_start|>assistant\n<think>\n</think>\n"
        func run(interrupt: Bool) async throws -> String {
            var text = "", wiped = false
            for _ in 0..<200 {
                let step = try await ctx.jobWriteStep(prompt: prompt, addSpecial: false, maxTokens: 12, sampling: greedy)
                XCTAssertFalse(step.noRoom || step.stopped)
                text = step.text
                if step.finished || step.boundReached { return text }
                if interrupt, !wiped, step.generatedTokens >= 3 {
                    wiped = true
                    let p = try await ctx.jobAdvance(.live, target: target(3), maxChunks: 8)   // a decode with no output row, in sequence 0
                    XCTAssertFalse(p.noRoom || p.stopped)
                }
            }
            XCTFail("the note job did not finish"); return text
        }
        let plain = try await run(interrupt: false)
        let after = try await run(interrupt: true)
        XCTAssertFalse(plain.isEmpty)
        XCTAssertEqual(after, plain)
    }
}
