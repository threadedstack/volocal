import XCTest
@testable import Volocal

/// A05: SamplingParams + ContextInitParams. Pure-logic tests plus sampler/context tests that run ON the iPhone
/// against the Qwen3.5-2B GGUF already in the app container.
@MainActor
final class SamplingParamsTests: XCTestCase {
    private func modelPath() throws -> String {
        try XCTUnwrap(ModelRegistry.llmModelPath, "Qwen3.5-2B GGUF missing from the app container")
    }

    private func chatML(_ user: String) -> String {
        "<|im_start|>system\nYou are terse.<|im_end|>\n<|im_start|>user\n\(user)<|im_end|>\n<|im_start|>assistant\n<think>\n\n</think>\n\n"
    }

    private func run(_ ctx: LlamaContext, _ sampling: SamplingParams, _ prompt: String? = nil, max: Int = 24) async throws -> String {
        let s = try await ctx.completionInit(text: prompt ?? chatML("Name three colors."), maxTokens: max, addSpecial: false, sampling: sampling)
        var dec = Utf8StreamDecoder()
        var out = ""
        while let t = await ctx.completionLoop(id: s.id) { out += dec.append(t) }
        return out + dec.flush()
    }

    // MARK: SamplingParams (pure)

    func testDefaultsMatchPlan() {
        let p = SamplingParams()
        XCTAssertEqual(p.temperature, 0.7); XCTAssertEqual(p.topK, 40); XCTAssertEqual(p.topP, 0.95)
        XCTAssertEqual(p.minP, 0.05); XCTAssertEqual(p.typicalP, 1); XCTAssertEqual(p.penaltyLastN, 64)
        XCTAssertEqual(p.penaltyRepeat, 1.0); XCTAssertEqual(p.penaltyFreq, 0); XCTAssertEqual(p.penaltyPresent, 0)
        XCTAssertEqual(p.mirostat, 0); XCTAssertEqual(p.tau, 5); XCTAssertEqual(p.eta, 0.1)
        XCTAssertEqual(p.seed, -1); XCTAssertEqual(p.maxTokens, 256); XCTAssertEqual(p.thinkBudget, 512)
        XCTAssertEqual(p.stop, [])
        XCTAssertEqual(SamplingParams.voiceDefault.maxTokens, 160)
        XCTAssertEqual(SamplingParams.voiceDefault.temperature, 0.7)
    }

    func testOldFixedPresentPenaltyIsGone() {
        XCTAssertEqual(SamplingParams.voiceDefault.penaltyPresent, 0)
    }

    func testClampForcesLegalRanges() {
        var p = SamplingParams()
        p.temperature = 9; p.topK = -5; p.topP = 3; p.minP = -1; p.typicalP = 2; p.penaltyRepeat = 0
        p.penaltyFreq = 99; p.mirostat = 7; p.tau = -2; p.eta = 5; p.seed = -50; p.maxTokens = 0; p.thinkBudget = 99999
        p.stop = ["", "END"]
        let c = p.clamped()
        XCTAssertEqual(c.temperature, 2); XCTAssertEqual(c.topK, 0); XCTAssertEqual(c.topP, 1)
        XCTAssertEqual(c.minP, 0); XCTAssertEqual(c.typicalP, 1); XCTAssertEqual(c.penaltyRepeat, 0.5)
        XCTAssertEqual(c.penaltyFreq, 2); XCTAssertEqual(c.mirostat, 2); XCTAssertEqual(c.tau, 0)
        XCTAssertEqual(c.eta, 1); XCTAssertEqual(c.seed, -1); XCTAssertEqual(c.maxTokens, 1)
        XCTAssertEqual(c.thinkBudget, 2048); XCTAssertEqual(c.stop, ["END"])
    }

    func testClampHandlesNonFinite() {
        var p = SamplingParams()
        p.temperature = .nan; p.topP = .infinity; p.tau = -.infinity
        let c = p.clamped()
        XCTAssertTrue(c.temperature.isFinite && c.topP.isFinite && c.tau.isFinite)
        XCTAssertEqual(c.temperature, 0)
    }

    func testRangesCoverEveryNumericKey() {
        let keys = Set(SamplingParams().json.keys).subtracting(["stop", "chain"])
        XCTAssertEqual(keys, Set(SamplingParams.ranges.keys))
        for (k, r) in SamplingParams.ranges { XCTAssertLessThan(r.min, r.max, k); XCTAssertGreaterThan(r.step, 0, k) }
    }

    func testCodableRoundTrip() throws {
        var p = SamplingParams.voiceDefault
        p.temperature = 1.2; p.seed = 7; p.stop = ["###"]; p.mirostat = 2
        let d = try JSONEncoder().encode(p)
        XCTAssertEqual(try JSONDecoder().decode(SamplingParams.self, from: d), p)
    }

    func testDecodeIsLenientAboutMissingKeys() throws {
        let p = try JSONDecoder().decode(SamplingParams.self, from: Data(#"{"temperature":0.1}"#.utf8))
        XCTAssertEqual(p.temperature, 0.1)
        XCTAssertEqual(p.topK, 40)
        XCTAssertEqual(p.maxTokens, 256)
    }

    func testApplyingRejectsUnknownKeysAndClamps() throws {
        XCTAssertThrowsError(try SamplingParams().applying(["temprature": 1]))
        XCTAssertThrowsError(try SamplingParams().applying(["temperature": "hot"]))
        let p = try SamplingParams().applying(["temperature": 5, "stop": ["x"], "seed": 7])
        XCTAssertEqual(p.temperature, 2); XCTAssertEqual(p.stop, ["x"]); XCTAssertEqual(p.seed, 7)
    }

    func testChainStages() {
        var p = SamplingParams()
        XCTAssertEqual(p.chainDescription, "penalties,top_k,top_p,min_p,temp,dist")
        p.temperature = 0
        XCTAssertEqual(p.chainDescription, "penalties,top_k,top_p,min_p,temp,greedy")
        p.topK = 0; p.topP = 1; p.minP = 0
        XCTAssertEqual(p.chainDescription, "penalties,temp,greedy")
        p.typicalP = 0.9
        XCTAssertEqual(p.chainDescription, "penalties,typical,temp,greedy")
        p.mirostat = 2; p.temperature = 0.8
        XCTAssertEqual(p.chainDescription, "penalties,temp,mirostat_v2")
        p.mirostat = 1
        XCTAssertEqual(p.chainDescription, "penalties,temp,mirostat")
    }

    func testFixedSeed() {
        var p = SamplingParams()
        XCTAssertNil(p.fixedSeed)
        p.seed = 7
        XCTAssertEqual(p.fixedSeed, 7)
    }

    func testSeededFromGGUFRecommendation() {
        let p = SamplingParams.voiceDefault.seeded(from: ["temp": 1.0, "top_k": 20, "top_p": 0.8, "min_p": 0, "penalty_repeat": 1.1])
        XCTAssertEqual(p.temperature, 1.0); XCTAssertEqual(p.topK, 20); XCTAssertEqual(p.topP, 0.8)
        XCTAssertEqual(p.minP, 0); XCTAssertEqual(p.penaltyRepeat, 1.1)
        XCTAssertEqual(p.maxTokens, 160, "reply cap is not a model recommendation")
        XCTAssertEqual(SamplingParams.voiceDefault.seeded(from: [:]), SamplingParams.voiceDefault)
    }

    // MARK: ReplyBudget (think budget and answer-only maxTokens)

    func testMaxTokensCountsOnlyAnswerTokens() {
        var b = ReplyBudget(maxAnswer: 3, thinkBudget: 100)
        for _ in 0..<50 { XCTAssertEqual(b.record(insideThink: true), .none) }
        XCTAssertEqual(b.answer, 0)
        XCTAssertEqual(b.think, 50)
    }

    func testThinkBudgetForceClosesOnce() {
        var b = ReplyBudget(maxAnswer: 5, thinkBudget: 3)
        XCTAssertEqual(b.record(insideThink: true), .none)
        XCTAssertEqual(b.record(insideThink: true), .none)
        XCTAssertEqual(b.record(insideThink: true), .forceClose)
        XCTAssertTrue(b.forced)
        XCTAssertEqual(b.record(insideThink: false), .none)
        XCTAssertEqual(b.think, 3)
    }

    func testAnswerBudgetStops() {
        var b = ReplyBudget(maxAnswer: 2, thinkBudget: 10)
        XCTAssertEqual(b.record(insideThink: false), .none)
        XCTAssertEqual(b.record(insideThink: false), .stop)
    }

    func testZeroThinkBudgetClosesImmediately() {
        var b = ReplyBudget(maxAnswer: 5, thinkBudget: 0)
        XCTAssertEqual(b.record(insideThink: true), .forceClose)
    }

    // MARK: ContextInitParams (pure)

    func testNUBatchDefaultFollowsVocab() {
        XCTAssertEqual(ContextInitParams.defaultNUBatch(vocabSize: 248_320), 128)
        XCTAssertEqual(ContextInitParams.defaultNUBatch(vocabSize: 128_256), 256)
        XCTAssertEqual(ContextInitParams().resolvedNUBatch(vocabSize: 248_320), 128)
        var p = ContextInitParams(); p.nUBatch = 64
        XCTAssertEqual(p.resolvedNUBatch(vocabSize: 248_320), 64)
        p.nUBatch = 4096; p.nBatch = 512
        XCTAssertEqual(p.normalized().nUBatch, 512, "n_ubatch never exceeds n_batch")
    }

    func testQuantizedKVForcesFlashAttention() {
        var p = ContextInitParams()
        XCTAssertEqual(p.cacheTypeK, .f16); XCTAssertEqual(p.flashAttn, .auto)
        p.cacheTypeV = .q8_0
        XCTAssertEqual(p.normalized().flashAttn, .enabled)
        p.flashAttn = .disabled
        XCTAssertEqual(p.normalized().flashAttn, .enabled, "a quantized KV cache must not run with FA disabled")
        XCTAssertEqual(p.withF16KV().cacheTypeV, .f16)
        XCTAssertEqual(p.withF16KV().flashAttn, .auto)
    }

    func testThreadsWhenFullyOffloaded() {
        XCTAssertEqual(ContextInitParams().resolvedThreads(cores: 6).gen, 2)
        XCTAssertEqual(ContextInitParams().resolvedThreads(cores: 6).batch, 2)
        var p = ContextInitParams(); p.nGpuLayers = 0
        XCTAssertEqual(p.resolvedThreads(cores: 6).gen, 4)
        p.nThreads = 3
        XCTAssertEqual(p.resolvedThreads(cores: 6).gen, 3)
    }

    func testKVQuantizationRule() {
        XCTAssertFalse(ContextInitParams.shouldQuantizeKV(arch: "qwen35", measuredSavingMB: 500), "hybrid: never")
        XCTAssertFalse(ContextInitParams.shouldQuantizeKV(arch: "llama", measuredSavingMB: 29.9))
        XCTAssertTrue(ContextInitParams.shouldQuantizeKV(arch: "llama", measuredSavingMB: 30))
    }

    func testContextParamsCodableAndApply() throws {
        var p = ContextInitParams(); p.nCtx = 4096; p.nUBatch = 64; p.cacheTypeK = .q8_0
        XCTAssertEqual(try JSONDecoder().decode(ContextInitParams.self, from: JSONEncoder().encode(p)), p)
        let a = try ContextInitParams().applying(["nCtx": 99999, "cacheTypeV": "q8_0"])
        XCTAssertEqual(a.nCtx, 99999); XCTAssertEqual(a.flashAttn, .enabled)
        XCTAssertThrowsError(try ContextInitParams().applying(["cacheTypeV": "q3"]))
        XCTAssertThrowsError(try ContextInitParams().applying(["bogus": 1]))
    }

    func testResidentMeasurementsPersist() throws {
        let f = FileManager.default.temporaryDirectory.appendingPathComponent("ctx-meas-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: f) }
        let k = ResidentMeasurements.key(model: "/x/models/a.gguf", nCtx: 2048, nUBatch: 128)
        let m = ResidentMeasurements(file: f)
        m.record(k, mb: 123.4)
        XCTAssertEqual(ResidentMeasurements(file: f).value(k), 123.4)
        XCTAssertNil(m.value(ResidentMeasurements.key(model: "/x/models/a.gguf", nCtx: 2048, nUBatch: 256)))
    }

    // MARK: Sampler chain on the real model

    /// Chain construction must not throw or crash for edge values (topK 0, temp 0, mirostat 1/2, extremes).
    func testChainBuildsForEdgeValues() async throws {
        let ctx = try LlamaContext.create(path: modelPath(), options: LlamaLoadOptions())
        var cases: [SamplingParams] = []
        var p = SamplingParams(); p.topK = 0; cases.append(p)
        p = SamplingParams(); p.temperature = 0; cases.append(p)
        p = SamplingParams(); p.topK = 0; p.topP = 1; p.minP = 0; p.temperature = 0; cases.append(p)
        p = SamplingParams(); p.mirostat = 1; cases.append(p)
        p = SamplingParams(); p.mirostat = 2; cases.append(p)
        p = SamplingParams(); p.typicalP = 0.5; p.penaltyRepeat = 1.3; p.penaltyFreq = 0.5; p.penaltyPresent = 0.5; cases.append(p)
        p = SamplingParams(); p.penaltyLastN = -1; p.temperature = 2; p.topK = 100; cases.append(p)
        p = SamplingParams(); p.temperature = .nan; p.topP = -3; cases.append(p)
        for c in cases {
            let names = await ctx.samplerChainNames(for: c)
            XCTAssertEqual(names.map { $0.replacingOccurrences(of: "-", with: "_").replacingOccurrences(of: "?", with: "") }.count, c.clamped().chainStages.count)
            let out = try await run(ctx, c, max: 6)
            XCTAssertFalse(out.isEmpty, "\(c.chainDescription)")
        }
    }

    func testRealChainNamesMatchStages() async throws {
        let ctx = try LlamaContext.create(path: modelPath(), options: LlamaLoadOptions())
        var p = SamplingParams(); p.temperature = 0
        let names = await ctx.samplerChainNames(for: p).map { $0.replacingOccurrences(of: "-", with: "_").replacingOccurrences(of: "?", with: "") }
        XCTAssertEqual(names, ["penalties", "top_k", "top_p", "min_p", "temp", "greedy"])
        p.temperature = 0.8
        let names2 = await ctx.samplerChainNames(for: p).map { $0.replacingOccurrences(of: "-", with: "_").replacingOccurrences(of: "?", with: "") }
        XCTAssertEqual(names2, ["penalties", "top_k", "top_p", "min_p", "temp", "dist"])
    }

    func testTempZeroIsDeterministicAndSeedIsReproducible() async throws {
        let ctx = try LlamaContext.create(path: modelPath(), options: LlamaLoadOptions())
        var g = SamplingParams(); g.temperature = 0
        let a = try await run(ctx, g)
        let b = try await run(ctx, g)
        XCTAssertFalse(a.isEmpty)
        XCTAssertEqual(a, b, "temperature 0 is greedy")
        var s = SamplingParams(); s.temperature = 1.2; s.seed = 7
        let c = try await run(ctx, s, chatML("Write a surprising sentence."), max: 20)
        let d = try await run(ctx, s, chatML("Write a surprising sentence."), max: 20)
        XCTAssertEqual(c, d, "a fixed seed reproduces a sampled turn")
    }

    func testMaxTokensRespected() async throws {
        let ctx = try LlamaContext.create(path: modelPath(), options: LlamaLoadOptions())
        var p = SamplingParams(); p.temperature = 0
        let s = try await ctx.completionInit(text: chatML("Count from one to fifty."), maxTokens: 5, addSpecial: false, sampling: p)
        var n = 0
        while await ctx.completionLoop(id: s.id) != nil { n += 1 }
        XCTAssertEqual(n, 5)
        let reason = await ctx.lastReason
        XCTAssertEqual(reason, .max)
    }

    // MARK: Context creation

    func testLoadReportDefaultsForQwen35() async throws {
        var o = LlamaLoadOptions(); o.contextSize = 2048   // the footprint bound below is for a small context; the default size is the automatic one
        let ctx = try LlamaContext.create(path: modelPath(), options: o)
        let r = ctx.loadReport
        XCTAssertEqual(r.nUBatch, 128, "vocab > 150k")
        XCTAssertEqual(r.nThreads, 2)
        XCTAssertEqual(r.cacheTypeK, .f16); XCTAssertEqual(r.cacheTypeV, .f16)
        XCTAssertFalse(r.retriedF16)
        XCTAssertLessThan(r.measuredResidentMB, 400, "load footprint delta is noisy (0..~45 MB) but a 2B Q4 context must stay far below the model size")
        XCTAssertEqual(r.json["nUBatch"] as? Int, 128)
        XCTAssertGreaterThan(r.vocabSize, 150_000)
    }

    /// A quantized V cache with flash attention disabled makes llama.cpp refuse the context: the single f16 retry
    /// must produce a working context (and report it) instead of failing the load.
    func testKVTypeFailureRetriesOnceWithF16() async throws {
        var o = LlamaLoadOptions()
        o.params.cacheTypeV = .q8_0
        o.params.flashAttn = .disabled
        o.skipNormalize = true   // test hook: bypass the "quantized KV forces FA" rule to provoke the failure
        let ctx = try LlamaContext.create(path: modelPath(), options: o)
        XCTAssertTrue(ctx.loadReport.retriedF16)
        XCTAssertEqual(ctx.loadReport.cacheTypeV, .f16)
        var p = SamplingParams(); p.temperature = 0
        let out = try await run(ctx, p, max: 6)
        XCTAssertFalse(out.isEmpty)
    }

    /// K=q8_0 only (V stays f16): llama.cpp accepts it with every flash-attention mode on this build, so the
    /// retry must NOT fire and the quantized K cache must stay in force; the context must generate.
    func testKQ8OnlyContextKeepsQuantizedKAndDoesNotRetry() async throws {
        for fa in FlashAttnMode.allCases {
            var o = LlamaLoadOptions()
            o.params.cacheTypeK = .q8_0
            o.params.flashAttn = fa
            o.skipNormalize = true
            let ctx = try LlamaContext.create(path: modelPath(), options: o)
            XCTAssertFalse(ctx.loadReport.retriedF16, "K-only q8_0 with fa=\(fa.rawValue) must not retry")
            XCTAssertEqual(ctx.loadReport.cacheTypeK, .q8_0)
            XCTAssertEqual(ctx.loadReport.cacheTypeV, .f16)
            XCTAssertEqual(ctx.loadReport.flashAttn, fa)
            var p = SamplingParams(); p.temperature = 0
            let out = try await run(ctx, p, max: 6)
            XCTAssertFalse(out.isEmpty, "fa=\(fa.rawValue)")
        }
    }

    /// The normal (normalized) path for K=q8_0 forces flash attention on, and the context uses it.
    func testKQ8OnlyNormalizedForcesFlashAttentionEnabled() async throws {
        var o = LlamaLoadOptions()
        o.params.cacheTypeK = .q8_0
        o.params.flashAttn = .disabled
        o.params = o.params.normalized()
        let ctx = try LlamaContext.create(path: modelPath(), options: o)
        XCTAssertEqual(ctx.loadReport.flashAttn, .enabled)
        XCTAssertEqual(ctx.loadReport.cacheTypeK, .q8_0)
        XCTAssertFalse(ctx.loadReport.retriedF16)
    }

    /// FA=enabled with f16 KV and with quantized K/V works on this build (no failure to retry); the only
    /// refusal is a quantized V cache with FA disabled, which retries once to f16/auto in every K combination.
    func testFlashAttentionMatrixRetriesExactlyWhenVQuantizedWithoutFA() async throws {
        let cacheTypes: [KVCacheType] = [.f16, .q8_0]
        for k in cacheTypes { for v in cacheTypes { for fa in FlashAttnMode.allCases {
            var o = LlamaLoadOptions()
            o.params.cacheTypeK = k; o.params.cacheTypeV = v; o.params.flashAttn = fa
            o.skipNormalize = true
            let ctx = try LlamaContext.create(path: modelPath(), options: o)
            let r = ctx.loadReport
            let mustRetry = v.isQuantized && fa == .disabled
            XCTAssertEqual(r.retriedF16, mustRetry, "k=\(k.rawValue) v=\(v.rawValue) fa=\(fa.rawValue)")
            if mustRetry {
                XCTAssertEqual(r.cacheTypeK, .f16); XCTAssertEqual(r.cacheTypeV, .f16); XCTAssertEqual(r.flashAttn, .auto)
            } else {
                XCTAssertEqual(r.cacheTypeK, k); XCTAssertEqual(r.cacheTypeV, v); XCTAssertEqual(r.flashAttn, fa)
            }
            var p = SamplingParams(); p.temperature = 0
            let out = try await run(ctx, p, max: 4)
            XCTAssertFalse(out.isEmpty, "k=\(k.rawValue) v=\(v.rawValue) fa=\(fa.rawValue)")
        } } }
    }

    /// Thinking on with a tiny think budget: the unterminated block is force-closed, an answer still follows
    /// and its length is bounded by maxTokens (reasoning does not eat the reply cap).
    func testThinkBudgetForceClosesLiveModel() async throws {
        let mgr = LocalLlamaProvider()
        try await mgr.loadModel(path: modelPath())
        mgr.thinking = .on
        var p = SamplingParams(); p.temperature = 0; p.maxTokens = 12; p.thinkBudget = 6
        mgr.setSampling(p)
        var reply = ""
        for await t in mgr.generate(history: [ConversationMessage(role: .user, text: "What is 17 times 23? Think it through.")]) { reply += t }
        XCTAssertGreaterThanOrEqual(mgr.lastThinkStripped, 1, "reasoning happened and was hidden")
        XCTAssertFalse(reply.contains("<think>") || reply.contains("</think>"))
        XCTAssertFalse(reply.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, "an answer follows the forced close")
        XCTAssertEqual(mgr.lastReason, GenerationReason.max.rawValue)
        XCTAssertLessThanOrEqual(mgr.lastTokenCount, 6 + 12 + 6 + 2, "think budget + answer cap bound the turn")
    }
}
