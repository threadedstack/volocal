import XCTest
@testable import Volocal

/// A01: LlamaContext correctness. These run ON the iPhone against the real Volocal v4 GGUF that the app
/// already downloaded into its container (hosted tests share the app container).
@MainActor
final class LlamaContextTests: XCTestCase {
    private func modelPath() throws -> String {
        try XCTUnwrap(ModelRegistry.llmModelPath, "Volocal v4 GGUF missing from the app container (run download_models)")
    }

    private func makeContext(contextSize: UInt32 = 2048, seed: UInt32? = nil) throws -> LlamaContext {
        var o = LlamaLoadOptions()
        o.contextSize = contextSize
        o.seed = seed
        return try LlamaContext.create(path: modelPath(), options: o)
    }

    /// Text that tokenizes to at least `tokens` tokens with the loaded tokenizer.
    private func filler(_ ctx: LlamaContext, tokens: Int, seedWord: String = "lorem ipsum dolor sit amet consectetur adipiscing elit") async -> String {
        var text = ""
        while await ctx.tokenCount(text) < tokens { text += seedWord + " " }
        return text
    }

    private func chatML(_ user: String) -> String {
        "<|im_start|>system\nYou are terse.<|im_end|>\n<|im_start|>user\n\(user)<|im_end|>\n<|im_start|>assistant\n<think>\n</think>\n"
    }

    private func drain(_ ctx: LlamaContext, _ id: UInt64, limit: Int = 1000) async -> String {
        var dec = Utf8StreamDecoder()
        var out = ""
        var n = 0
        while n < limit, let t = await ctx.completionLoop(id: id) { out += dec.append(t); n += 1 }
        return out + dec.flush()
    }

    // (1) prompt of 1500 tokens does not crash and returns a first token (chunked prefill, n_batch = 512)
    func testLongPromptChunkedReturnsFirstToken() async throws {
        let ctx = try makeContext()
        let body = await filler(ctx, tokens: 1500)
        let stats = try await ctx.completionInit(text: chatML(body), maxTokens: 8)
        XCTAssertFalse(stats.cancelled)
        XCTAssertGreaterThanOrEqual(stats.tokens, 1500)
        XCTAssertEqual(stats.chunks, Int((Double(stats.tokens) / 128).rounded(.up)), "prefill chunked at n_ubatch=128")
        let first = await ctx.completionLoop(id: stats.id)
        XCTAssertNotNil(first)
    }

    // Acceptance: no crash with an 1800-token prompt
    func test1800TokenPromptDoesNotCrash() async throws {
        let ctx = try makeContext()
        let body = await filler(ctx, tokens: 1800)
        let stats = try await ctx.completionInit(text: chatML(body), maxTokens: 8)
        XCTAssertGreaterThanOrEqual(stats.tokens, 1800)
        let text = await drain(ctx, stats.id)
        XCTAssertFalse(text.isEmpty)
    }

    func testPromptLargerThanContextThrowsInsteadOfCrashing() async throws {
        let ctx = try makeContext(contextSize: 1024)
        let body = await filler(ctx, tokens: 1200)
        do {
            _ = try await ctx.completionInit(text: chatML(body), maxTokens: 8)
            XCTFail("expected promptTooLong")
        } catch LlamaContextError.promptTooLong {
        }
    }

    // (3) maxTokens = 8 stops at 8
    func testMaxTokensStopsAtEight() async throws {
        let ctx = try makeContext()
        let stats = try await ctx.completionInit(text: chatML("Write a very long story about a dragon."), maxTokens: 8)
        var n = 0
        while await ctx.completionLoop(id: stats.id) != nil { n += 1 }
        XCTAssertEqual(n, 8)
        let reason = await ctx.lastReason
        XCTAssertEqual(reason, .max)
        let done = await ctx.generationDone
        XCTAssertTrue(done)
    }

    // generation guard: a loop holding a stale id yields nothing after a newer init
    func testStaleGenerationIDYieldsNothing() async throws {
        let ctx = try makeContext()
        let a = try await ctx.completionInit(text: chatML("Count to ten."), maxTokens: 16)
        let first = await ctx.completionLoop(id: a.id)
        XCTAssertNotNil(first)
        let b = try await ctx.completionInit(text: chatML("Name a color."), maxTokens: 16)
        XCTAssertNotEqual(a.id, b.id)
        let stale = await ctx.completionLoop(id: a.id)
        XCTAssertNil(stale, "stale id must not produce tokens or touch the new generation's KV")
        let fresh = await ctx.completionLoop(id: b.id)
        XCTAssertNotNil(fresh)
    }

    // (2) two overlapping generate calls: the second stream has no tokens from the first.
    // A fixed seed makes the second turn reproducible, so we compare it to a solo run of the same prompt.
    func testOverlappingGenerateSecondStreamHasNoTokensFromFirst() async throws {
        let mgr = LocalLlamaProvider()
        var o = LlamaLoadOptions(); o.seed = 4242
        try await mgr.loadModel(path: modelPath(), options: o)
        mgr.maxTokens = 24
        let historyB = [ConversationMessage(role: .user, text: "Say the word banana three times.")]
        let historyA = [ConversationMessage(role: .user, text: "Tell me a long story about a dragon named ZORBLAX.")]

        var solo = ""
        for await t in mgr.generate(history: historyB) { solo += t }
        XCTAssertFalse(solo.isEmpty)

        mgr.maxTokens = 200
        let streamA = mgr.generate(history: historyA)
        var aText = ""
        var bText = ""
        let aTask = Task { @MainActor in
            for await t in streamA { aText += t }
        }
        // wait until A is really generating
        let deadline = Date().addingTimeInterval(30)
        while mgr.response.isEmpty && Date() < deadline { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertFalse(mgr.response.isEmpty, "A should have started")
        mgr.maxTokens = 24
        let streamB = mgr.generate(history: historyB)
        for await t in streamB { bText += t }
        await aTask.value

        XCTAssertEqual(bText, solo, "second stream must equal its solo (same seed) run: no tokens from the first")
        XCTAssertLessThan(aText.count, 200 * 3, "first stream was aborted early")
        XCTAssertFalse(bText.contains("ZORBLAX"))
        XCTAssertFalse(mgr.isGenerating)
        XCTAssertEqual(mgr.response, bText)
    }

    // (4) a stream dropped without stopGeneration terminates the producer
    func testDroppedStreamTerminatesProducer() async throws {
        let mgr = LocalLlamaProvider()
        try await mgr.loadModel(path: modelPath())
        mgr.maxTokens = 400
        let ctx = try XCTUnwrap(mgr.context)
        do {
            var it = mgr.generate(history: [ConversationMessage(role: .user, text: "Write a very long essay about the ocean.")]).makeAsyncIterator()
            var got = 0
            while got < 2, await it.next() != nil { got += 1 }
            XCTAssertEqual(got, 2)
        }  // iterator and stream released here without stopGeneration()
        let deadline = Date().addingTimeInterval(10)
        var done = false
        while Date() < deadline {
            let g = await ctx.generationDone
            if g && !mgr.isGenerating { done = true; break }
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertTrue(done, "producer must stop when the consumer drops the stream")
        XCTAssertLessThan(mgr.response.count, 400, "did not run to the token cap")
    }

    // R3-23: cancel during a 1500-token prefill returns within 1.5 x measured chunk ms + 100 ms.
    func testCancelDuringPrefillReturnsWithinOneChunk() async throws {
        let ctx = try makeContext()
        let body = await filler(ctx, tokens: 1500)
        let text = chatML(body)
        // Cancel at several offsets (including right after a chunk starts) and check every one against its bound.
        var worstRatio = 0.0
        var lines: [String] = []
        for offset in [30, 90, 200, 330, 470, 700] {
            let task = Task { try await ctx.completionInit(text: text, maxTokens: 8) }
            try await Task.sleep(for: .milliseconds(offset))
            let t0 = ContinuousClock.now
            ctx.cancel()
            let stats = try await task.value
            let d = ContinuousClock.now - t0
            let cancelMs = Double(d.components.attoseconds) / 1e15 + Double(d.components.seconds) * 1000
            XCTAssertTrue(stats.cancelled, "offset \(offset): prefill should have been cancelled (took \(stats.ms) ms, \(stats.chunks) chunks)")
            XCTAssertLessThan(stats.chunks, Int((Double(stats.tokens) / 128).rounded(.up)))
            let bound = 1.5 * stats.maxChunkMs + 100
            worstRatio = max(worstRatio, cancelMs / bound)
            lines.append("[A01-test] offset_ms=\(offset) cancel_ms=\(String(format: "%.1f", cancelMs)) max_chunk_ms=\(String(format: "%.1f", stats.maxChunkMs)) bound_ms=\(String(format: "%.1f", bound)) chunks_done=\(stats.chunks)")
            XCTAssertLessThanOrEqual(cancelMs, bound, "offset \(offset)")
            let valid = await ctx.prefixValid
            XCTAssertFalse(valid, "KV is dirty after an abort (R3-14)")
            let none = await ctx.completionLoop(id: stats.id)
            XCTAssertNil(none)
        }
        lines.append("[A01-test] cancel_bound worst_ratio=\(String(format: "%.3f", worstRatio)) (cold first chunk included, not excluded)")
        lines.forEach { print($0) }
        // Evidence for the device harness (`scripts/device.sh pull Documents/a01-cancel-bound.txt ...`).
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        try? lines.joined(separator: "\n").write(to: docs.appendingPathComponent("a01-cancel-bound.txt"), atomically: true, encoding: .utf8)
    }

    // Review: a suspended abort survives rearm() (a queued completionInit cannot erase resign-active) and
    // the prefill then refuses to start.
    func testSuspendedAbortSurvivesRearmAndBlocksPrefill() async throws {
        let ctx = try makeContext()
        ctx.cancelState.suspend()
        let stats = try await ctx.completionInit(text: chatML("hello"), maxTokens: 8)
        XCTAssertTrue(stats.cancelled)
        XCTAssertEqual(stats.chunks, 0, "no decode may start while suspended")
        XCTAssertTrue(ctx.cancelState.isAborted)
        ctx.cancelState.resume()
        XCTAssertFalse(ctx.cancelState.isAborted)
        let ok = try await ctx.completionInit(text: chatML("hello"), maxTokens: 4)
        XCTAssertFalse(ok.cancelled)
    }

    // Review: resign-active fired immediately after generate() (before fitPrompt/completionInit finish) must
    // not let the turn prefill; a generate while inactive does not start; becoming active restores service.
    func testResignBetweenGenerateAndPrefillBlocksTurn() async throws {
        let llm = LocalLlamaProvider()
        try await llm.loadModel(path: modelPath(), contextSize: 2048)
        let stream = llm.generate(history: [ConversationMessage(role: .user, text: "Name a fruit.")])
        llm.willResignActive()
        var text = ""
        for await t in stream { text += t }
        XCTAssertEqual(text, "")
        XCTAssertFalse(llm.isGenerating)
        var blocked = ""
        for await t in llm.generate(history: [ConversationMessage(role: .user, text: "Name a fruit.")]) { blocked += t }
        XCTAssertEqual(blocked, "")
        llm.didBecomeActive()
        var ok = ""
        llm.maxTokens = 8
        for await t in llm.generate(history: [ConversationMessage(role: .user, text: "Name a fruit.")]) { ok += t }
        XCTAssertFalse(ok.isEmpty)
    }

    // Review: stopGeneration() ends the stream with no further tokens and the old run cannot publish its outcome.
    func testStopGenerationPublishesNoStaleOutcome() async throws {
        let llm = LocalLlamaProvider()
        try await llm.loadModel(path: modelPath(), contextSize: 2048)
        llm.maxTokens = 256
        let stream = llm.generate(history: [ConversationMessage(role: .user, text: "Tell a long story.")])
        var n = 0
        for await _ in stream { n += 1; if n == 3 { llm.stopGeneration(); break } }
        try await Task.sleep(for: .milliseconds(1500))
        XCTAssertFalse(llm.isGenerating)
        let seqBefore = llm.lastTurnID
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertEqual(llm.lastTurnID, seqBefore)
        llm.maxTokens = 6
        var out = ""
        for await t in llm.generate(history: [ConversationMessage(role: .user, text: "Say hi.")]) { out += t }
        XCTAssertFalse(out.isEmpty)
    }

    // R3-14: after an abort, the next normal turn equals a fresh-context run (same seed).
    func testTurnAfterAbortEqualsFreshRun() async throws {
        let ctx = try makeContext(seed: 7)
        let prompt = chatML("Name three fruits.")
        let s1 = try await ctx.completionInit(text: prompt, maxTokens: 20)
        let fresh = await drain(ctx, s1.id)
        XCTAssertFalse(fresh.isEmpty)

        let body = await filler(ctx, tokens: 1500)
        let long = chatML(body)
        let t = Task { try await ctx.completionInit(text: long, maxTokens: 8) }
        try await Task.sleep(for: .milliseconds(500))
        ctx.cancel()
        let aborted = try await t.value
        XCTAssertTrue(aborted.cancelled)

        let s2 = try await ctx.completionInit(text: prompt, maxTokens: 20)
        let again = await drain(ctx, s2.id)
        XCTAssertEqual(again, fresh)
        let valid = await ctx.prefixValid
        XCTAssertTrue(valid)
    }

    // R2: oversized system prompt fails soft: 10k-token persona at n_ctx 1024.
    func testTenKTokenPersonaAtCtx1024FailsSoft() async throws {
        let ctx = try makeContext(contextSize: 1024, seed: 1)
        let persona = await filler(ctx, tokens: 10_000, seedWord: "You are a pirate who loves treasure and the open sea.")
        let ntok = await ctx.tokenCount(persona)
        XCTAssertGreaterThanOrEqual(ntok, 10_000)
        let instruction = "\nEnd every reply with a mood tag like [happy]."
        let fit = await ctx.fitPrompt(
            PromptFitter.Input(
                systemHead: "<|im_start|>system\n", persona: persona, protectedSuffix: instruction,
                systemTail: "<|im_end|>\n",
                turns: [.init(head: "<|im_start|>user\n", body: "Hello there!", tail: "<|im_end|>\n")],
                generationPrefix: "<|im_start|>assistant\n<think>\n</think>\n"),
            reserve: 160)
        XCTAssertTrue(fit.personaTruncated)
        XCTAssertLessThanOrEqual(fit.tokens, 1024 - 160)
        XCTAssertTrue(fit.prompt.contains(instruction), "mood instruction kept")
        XCTAssertTrue(fit.prompt.contains("Hello there!"))
        XCTAssertTrue(fit.prompt.hasSuffix("<|im_start|>assistant\n<think>\n</think>\n"))
        let stats = try await ctx.completionInit(text: fit.prompt, maxTokens: 160)
        XCTAssertFalse(stats.cancelled)
        let first = await ctx.completionLoop(id: stats.id)
        XCTAssertNotNil(first)
    }

    // End to end through LLMManager: an oversized history is trimmed (oldest first), never decode-errors.
    func testManagerTruncatesOldHistoryInsteadOfFailing() async throws {
        let mgr = LocalLlamaProvider()
        try await mgr.loadModel(path: modelPath(), contextSize: 1024)
        mgr.maxTokens = 8
        let ctx = try XCTUnwrap(mgr.context)
        let big = await filler(ctx, tokens: 700)
        let history = [
            ConversationMessage(role: .user, text: big),
            ConversationMessage(role: .assistant, text: big),
            ConversationMessage(role: .user, text: "What is two plus two?"),
        ]
        var out = ""
        for await t in mgr.generate(history: history) { out += t }
        XCTAssertNil(mgr.error)
        XCTAssertFalse(out.isEmpty)
    }

    // The abort gate: once aborted no decode may start, and waitIdle sees in-flight decodes drain.
    func testCancelStateRefusesDecodeAfterAbortAndWaitIdleDrains() {
        let st = LlamaCancelState()
        XCTAssertTrue(st.enterDecode())
        XCTAssertFalse(st.waitIdle(timeout: 0.05), "a decode is in flight")
        st.abort()
        XCTAssertFalse(st.enterDecode(), "no new decode after abort")
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.1) { st.exitDecode() }
        XCTAssertTrue(st.waitIdle(timeout: 2))
        XCTAssertTrue(st.isAborted)
        st.rearm()
        XCTAssertFalse(st.isAborted)
        XCTAssertTrue(st.enterDecode())
        st.exitDecode()
        st.suspend()
        st.rearm()
        XCTAssertTrue(st.isAborted, "rearm is a no-op while suspended")
        XCTAssertFalse(st.enterDecode())
        st.resume()
        XCTAssertFalse(st.isAborted)
    }

    // MARK: G1 #10 - multi-byte pieces and the token-piece buffer retry (real vocabulary, on device)

    /// Appends a line to Documents/g1-10-results.txt in the app container (pulled by the evidence run).
    private func g1log(_ line: String) {
        let url = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("g1-10-results.txt")
        let data = Data((line + "\n").utf8)
        if let h = try? FileHandle(forWritingTo: url) { h.seekToEndOfFile(); h.write(data); try? h.close() }
        else { try? data.write(to: url) }
    }

    private let multiByteSample = "Hi 😀❤️ café — 你好，世界 🧑🏽‍🚀 naïve 한국어 ∑"

    /// Real tokenizer splits multi-byte scalars across tokens; the decoder must reassemble them exactly.
    func testRealTokenPiecesSplitMultiByteAndReassemble() async throws {
        let ctx = try makeContext()
        let r = await ctx.pieces(of: multiByteSample)
        XCTAssertEqual(r.pieces.flatMap { $0 }, Array(multiByteSample.utf8), "pieces concatenate to the original bytes")
        let split = r.pieces.filter { String(validatingUTF8: $0.map { CChar(bitPattern: $0) } + [0]) == nil }
        XCTAssertGreaterThan(split.count, 0, "at least one real token piece is an incomplete UTF-8 sequence")
        var dec = Utf8StreamDecoder()
        var out = ""
        for p in r.pieces { out += dec.append(p) }
        out += dec.flush()
        XCTAssertEqual(out, multiByteSample)
        XCTAssertFalse(out.unicodeScalars.contains("\u{FFFD}"))
        for chunking in [[1], [2], [3], [1000]] {
            let d = Utf8StreamDecoder.decode(r.pieces.flatMap { $0 }, chunking: chunking)
            XCTAssertEqual(d.text, multiByteSample); XCTAssertEqual(d.replacements, 0)
        }
        g1log("[g1-10] tokens=\(r.pieces.count) splitPieces=\(split.count)")
    }

    /// Forces the 128-byte retry branch: a 1-byte first buffer makes every piece (>1 byte) retry.
    func testPieceRetryBranchForcedAndIdentical() async throws {
        let ctx = try makeContext()
        let small = await ctx.pieces(of: multiByteSample, initialCapacity: 1)
        let normal = await ctx.pieces(of: multiByteSample, initialCapacity: 128)
        XCTAssertGreaterThan(small.retries, 0, "retry branch executed")
        XCTAssertEqual(normal.retries, 0)
        XCTAssertEqual(small.pieces, normal.pieces)
        var dec = Utf8StreamDecoder()
        var out = ""
        for p in small.pieces { out += dec.append(p) }
        XCTAssertEqual(out + dec.flush(), multiByteSample)
        g1log("[g1-10] retries=\(small.retries) of \(small.pieces.count)")
    }

    /// Every token in the real vocabulary yields identical bytes with and without the retry.
    func testWholeVocabularyPiecesIdenticalWithRetry() async throws {
        let ctx = try makeContext()
        let s = await ctx.scanVocabPieces()
        XCTAssertGreaterThan(s.tokens, 1000)
        XCTAssertEqual(s.mismatches, 0)
        g1log("[g1-10] vocab tokens=\(s.tokens) maxPieceBytes=\(s.maxLen) over128=\(s.over128) mismatches=\(s.mismatches)")
    }

    /// The live model continues a repeated line of multi-byte text through the real sampling loop (a raw continuation, so the
    /// model's reply format does not decide whether multi-byte text comes out).
    func testModelReplyWithEmojiAndCJKHasNoReplacementChars() async throws {
        let ctx = try makeContext(seed: 1)
        let line = "😀 café 你好 🧑🏽‍🚀"
        let prompt = "\(line)\n\(line)\n\(line)\n\(line)\n😀"
        let stats = try await ctx.completionInit(text: prompt, maxTokens: 48)
        var dec = Utf8StreamDecoder()
        var out = ""
        var splitPieces = 0
        var n = 0
        while n < 48, let t = await ctx.completionLoop(id: stats.id) {
            if String(validatingUTF8: t.map { CChar(bitPattern: $0) } + [0]) == nil { splitPieces += 1 }
            out += dec.append(t); n += 1
        }
        out += dec.flush()
        g1log("[g1-10] reply=\(out) pieces=\(n) splitPieces=\(splitPieces)")
        XCTAssertFalse(out.unicodeScalars.contains("\u{FFFD}"))
        XCTAssertTrue(out.contains("😀") || out.contains("你好"), "model produced multi-byte text: \(out)")
    }
}
