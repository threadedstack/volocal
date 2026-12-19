import Foundation
import UIKit
import os

private let logger = VLog.logger("llm")

/// Manages LLM inference using llama.cpp via the LlamaContext actor.
@MainActor
final class LLMManager: ObservableObject {
    @Published var response: String = ""
    @Published var isGenerating: Bool = false
    @Published var error: String?
    @Published var tokensPerSecond: Double = 0

    private var llamaContext: LlamaContext?
    private var generationTask: Task<Void, Never>?
    /// Monotonic id of the newest `generate` call. Everything a task publishes is gated on it, so a
    /// superseded task can never touch `response`/`isGenerating` or yield into the new stream.
    private var turnSeq: UInt64 = 0
    private var activeSeq: UInt64 = 0
    private var isBackgrounded = false
    /// True between willResignActive and didBecomeActive: no turn may start (or keep prefilling) then.
    private(set) var isInactive = false
    private var observers: [NSObjectProtocol] = []

    /// Outcome of the most recent turn (harness `state.llm`; also logged as `[llm.gen] done`).
    private(set) var lastReason: String = ""
    private(set) var lastTokenCount = 0
    private(set) var supersededCount = 0
    private(set) var lastTurnID: UInt64 = 0
    /// Last resign-active abort: wait for the in-flight decode (ms) and whether it was idle (harness/tests).
    private(set) var lastResignWaitMs = 0.0
    private(set) var lastResignIdle = true
    private(set) var resignCount = 0

    /// Called (on the MainActor) after the app resigned active and any in-flight decode was aborted.
    var onInterrupted: (() -> Void)?

    /// Reply cap per turn (plan A01 default 512; A05 makes it a sampling param).
    var maxTokens = 512

    /// Persona text. Truncated first when the system prompt cannot fit the window (R2). P01 replaces this.
    var persona = """
    You are Volocal, a helpful voice assistant running entirely on-device. \
    Keep responses concise and conversational — typically 1-3 sentences. \
    You're speaking out loud, so avoid markdown, code blocks, or lists. \
    Be friendly, direct, and natural.
    """
    /// Always-kept tail of the system prompt (the mood instruction, M01). Never truncated.
    var protectedSuffix = ""

    init() {
        let nc = NotificationCenter.default
        observers.append(nc.addObserver(forName: UIApplication.willResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.willResignActive() }
        })
        observers.append(nc.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.isBackgrounded = true }
        })
        observers.append(nc.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.didBecomeActive() }
        })
    }

    deinit {
        observers.forEach(NotificationCenter.default.removeObserver)
    }

    func loadModel(path: String, contextSize: UInt32 = 2048) async throws {
        llamaContext = try LlamaContext.create(path: path, contextSize: contextSize)
    }

    func loadModel(path: String, options: LlamaLoadOptions) async throws {
        llamaContext = try LlamaContext.create(path: path, options: options)
    }

    func unloadModel() {
        stopGeneration()
        llamaContext = nil
    }

    /// `llama_model_size` of the loaded model in bytes (0 when none is loaded).
    var modelSizeBytes: UInt64 { llamaContext?.modelSizeBytes ?? 0 }

    /// The loaded context (tests and later items that need direct access).
    var context: LlamaContext? { llamaContext }

    // MARK: - Lifecycle (R2: backgrounding while generating)

    /// Synchronously aborts any in-flight prefill/decode, waits for the decode that is already on the GPU to
    /// return (Metal command buffers submitted after resign-active fail), then reports `.interrupted`.
    func willResignActive() {
        isInactive = true
        guard let ctx = llamaContext else { return }
        let wasGenerating = isGenerating
        let t0 = CFAbsoluteTimeGetCurrent()
        // Sticky abort: a turn still between `fitPrompt` and `completionInit` cannot re-arm it away.
        ctx.cancelState.suspend()
        generationTask?.cancel()
        let idle = ctx.cancelState.waitIdle(timeout: 2.0)
        let ms = (CFAbsoluteTimeGetCurrent() - t0) * 1000
        lastResignWaitMs = ms
        lastResignIdle = idle
        resignCount += 1
        logger.info("[llm.gen] resign_active abort_wait_ms=\(String(format: "%.1f", ms)) idle=\(idle) generating=\(wasGenerating) id=\(activeSeq)")
        if wasGenerating { onInterrupted?() }
    }

    func didBecomeActive() {
        isInactive = false
        llamaContext?.cancelState.resume()
        guard isBackgrounded else { return }
        isBackgrounded = false
        // The model stays resident until D05 adds unload-on-background, so "reload" costs nothing.
        logger.info("[llm.local] reload ms=0 resident=true")
    }

    // MARK: - Generation

    /// Generate response from conversation history.
    /// History should already contain the latest user message.
    /// A new call supersedes the previous one: the old stream is aborted and finishes without
    /// yielding another token, and the new stream only ever contains its own tokens.
    func generate(history: [ConversationMessage] = []) -> AsyncStream<String> {
        turnSeq += 1
        let seq = turnSeq
        let previous = generationTask
        if previous != nil, isGenerating {
            logger.info("[llm.gen] superseded id=\(activeSeq) by id=\(seq)")
            supersededCount += 1
            llamaContext?.cancel()
        }
        previous?.cancel()
        let limit = maxTokens

        return AsyncStream { continuation in
            let task = Task { [weak self] in
                // Let the aborted predecessor unwind (the context actor serializes anyway; this keeps
                // ordering deterministic without blocking the caller).
                await previous?.value
                guard let self else { continuation.finish(); return }
                await self.run(seq: seq, history: history, maxTokens: limit, continuation: continuation)
            }
            generationTask = task
            continuation.onTermination = { [weak self] _ in
                task.cancel()
                // Consumer dropped the stream without stopGeneration(): stop producing for THIS turn only.
                Task { @MainActor in self?.streamTerminated(seq: seq) }
            }
        }
    }

    private func streamTerminated(seq: UInt64) {
        guard seq == activeSeq, isGenerating else { return }
        llamaContext?.cancel()
    }

    private func run(seq: UInt64, history: [ConversationMessage], maxTokens: Int,
                     continuation: AsyncStream<String>.Continuation) async {
        defer { continuation.finish() }
        guard seq == turnSeq else { return }   // superseded before it started
        guard let ctx = llamaContext else { return }
        guard !isBackgrounded, !isInactive else {
            logger.warning("[llm.gen] skipped id=\(seq) reason=\(isInactive ? "inactive" : "backgrounded")")
            return
        }

        activeSeq = seq
        isGenerating = true
        response = ""
        tokensPerSecond = 0
        error = nil

        // Build multi-turn ChatML prompt from history, fitted to the window (oldest history dropped,
        // persona tail truncated, never the protected suffix).
        var turns = history.map { m in
            PromptFitter.Turn(head: "<|im_start|>\(m.role == .user ? "user" : "assistant")\n", body: m.text, tail: "<|im_end|>\n")
        }
        if turns.isEmpty { turns = [PromptFitter.Turn(head: "<|im_start|>user\n", body: "", tail: "<|im_end|>\n")] }
        let fit = await ctx.fitPrompt(
            PromptFitter.Input(
                systemHead: "<|im_start|>system\n", persona: persona, protectedSuffix: protectedSuffix,
                systemTail: "<|im_end|>\n", turns: turns,
                // Pre-fill past <think> block to force non-thinking mode (removed by A04)
                generationPrefix: "<|im_start|>assistant\n<think>\n</think>\n"),
            maxTokens: maxTokens)
        if fit.droppedTurns > 0 || fit.personaTruncated || fit.newestTurnTruncated || fit.suffixTruncated {
            logger.warning("[llm.prefill] truncated dropped_turns=\(fit.droppedTurns) persona_truncated=\(fit.personaTruncated) newest_truncated=\(fit.newestTurnTruncated) suffix_truncated=\(fit.suffixTruncated) tokens=\(fit.tokens) n_ctx=\(ctx.contextSize)")
        }

        // Resigned while fitting: do not start (the sticky abort would also refuse the prefill).
        guard !isInactive, !Task.isCancelled, seq == turnSeq else {
            logger.info("[llm.gen] aborted_before_prefill id=\(seq) inactive=\(isInactive)")
            if seq == turnSeq { isGenerating = false; lastReason = GenerationReason.cancel.rawValue; lastTokenCount = 0; lastTurnID = seq }
            return
        }
        let startTime = CFAbsoluteTimeGetCurrent()
        var tokenCount = 0
        var reason: GenerationReason = .cancel
        do {
            // The context clears the KV, seeds a fresh sampler and re-arms the abort flag for this turn.
            let stats = try await ctx.completionInit(text: fit.prompt, maxTokens: maxTokens)
            if !stats.cancelled {
                var decoder = Utf8StreamDecoder()
                while !Task.isCancelled, seq == turnSeq {
                    guard let token = await ctx.completionLoop(id: stats.id) else { break }
                    guard seq == turnSeq, !Task.isCancelled else { break }

                    tokenCount += 1
                    let elapsed = CFAbsoluteTimeGetCurrent() - startTime
                    let tps = elapsed > 0 ? Double(tokenCount) / elapsed : 0

                    // Byte-accurate (A03): only complete UTF-8 scalars are emitted; a scalar split across
                    // tokens waits in the decoder for its remaining bytes.
                    tokensPerSecond = tps
                    let text = decoder.append(token)
                    guard !text.isEmpty else { continue }

                    continuation.yield(text)
                    response += text
                }
                // A trailing partial scalar (model stopped mid-sequence) becomes one U+FFFD, never silence.
                if !Task.isCancelled, seq == turnSeq {
                    let tail = decoder.flush()
                    if !tail.isEmpty { continuation.yield(tail); response += tail }
                }
            }
            reason = await ctx.lastReason ?? .cancel
            if Task.isCancelled || seq != turnSeq { reason = .cancel }
        } catch {
            reason = .error
            if seq == turnSeq { self.error = error.localizedDescription }
            logger.error("[llm.gen] failed id=\(seq) error=\(error.localizedDescription)")
        }

        let elapsed = CFAbsoluteTimeGetCurrent() - startTime
        let tps = elapsed > 0 ? Double(tokenCount) / elapsed : 0
        logger.info("[llm.gen] done id=\(seq) tokens=\(tokenCount) tps=\(String(format: "%.2f", tps)) reason=\(reason.rawValue)")
        if seq == turnSeq {
            isGenerating = false
            lastReason = reason.rawValue
            lastTokenCount = tokenCount
            lastTurnID = seq
        }
    }

    func stopGeneration() {
        // New epoch: the cancelled run can no longer publish tokens or its outcome. The task is kept so a
        // following `generate` still awaits it before starting.
        turnSeq += 1
        llamaContext?.cancel()
        generationTask?.cancel()
        isGenerating = false
    }

    var isModelLoaded: Bool {
        llamaContext != nil
    }
}
