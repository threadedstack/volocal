import XCTest
@testable import Volocal

/// `phone_reset`: settings, a seeded window, notes, rules, a persona and the debug toggles are all back to a fresh install's, and what the phone is installed with stays.
// target: sim (no model, audio, thermal, lock or performance dependency)
@MainActor
final class PhoneResetTests: XCTestCase {
    func testResetPutsEverythingBackAndKeepsTheSelectedModel() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("phone-reset-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let svc = "com.threadedstack.volocal.tests.\(UUID().uuidString)"
        defer { try? Keychain(service: svc).delete(account: SettingsStore.accountAPIKey) }
        let settings = SettingsStore(fileURL: dir.appendingPathComponent("settings.json"), keychain: Keychain(service: svc))
        let pipeline = VoicePipeline()
        let personas = PersonaStore(fileURL: dir.appendingPathComponent("personas.json"), settings: settings)
        personas.llm = pipeline.llmManager
        let rules = RuleStore(fileURL: dir.appendingPathComponent("rules.json"))
        let rec = TimelineRecorder(store: TimelineStore(url: dir.appendingPathComponent("timeline.sqlite")))
        await rec.open()

        // Dirty it.
        settings.activeModelID = "keep-me.gguf"
        try settings.set(key: "camera.mode", value: "continuous")
        try settings.set(key: "camera.position", value: "back")
        try settings.set(key: "memory.autoRecall", value: false)
        try settings.set(key: "memory.longestWaitSeconds", value: 12)
        try settings.set(key: "llm.mode", value: "remoteOnly")
        try settings.set(key: "llm.remote.modelName", value: "some-model")
        try settings.set(key: "debug.sleepScale", value: 50)
        try settings.set(key: "face.transcript", value: true)
        settings.setContextParams(try ContextInitParams().applying(["nCtx": 4096]), forModelID: "keep-me.gguf")
        let custom = try await personas.create(name: "Pirate", prompt: "Talk like a pirate.")
        _ = try await personas.select(id: custom.id)
        _ = try rules.add(text: "Always say arr.")
        let user = try XCTUnwrap(rec.recordUser("a seeded turn"))
        let stored = try await rec.store.putEntry(MemoryEntry(id: UUID(), level: .note, startTs: user.ts, endTs: user.ts, firstSeq: user.seq, lastSeq: user.seq, text: "a seeded note", model: "seed", sourceLevel: 0))
        XCTAssertTrue(stored)
        await rec.refreshStats()
        XCTAssertGreaterThan(rec.stats.turns + rec.stats.notes, 1)
        let llm = pipeline.llmManager.local
        llm.maxTokens = 7
        NativeToolCalling.openerThreshold = 0.9
        PromptComposer.debugLead = "Start with"
        FaceDebugPause.shared.paused = true
        pipeline.sharedAudio.bridge.micIsolated = true
        pipeline.idle.debugHeld = ["compact"]
        rec.debugSavingOff = true
        llm.toolFormatOverride = "qwen"

        let out = await HarnessCommandsReset.reset(pipeline: pipeline, settings: settings, recorder: rec, personas: personas, rules: rules)

        XCTAssertEqual(out["dirty"] as? [String], [])
        XCTAssertEqual(out["memoryRows"] as? Int, 0)
        XCTAssertEqual(out["turns"] as? Int, 0)
        XCTAssertEqual(out["rules"] as? Int, 0)
        XCTAssertEqual(out["personaName"] as? String, personas.defaultPersona.name)
        XCTAssertEqual(personas.personas.map(\.id), [Persona.defaultID], "the persona made for the test is gone")
        XCTAssertEqual(settings.document.camera, CameraSettings())
        XCTAssertEqual(settings.document.memory, MemorySettings())
        XCTAssertEqual(settings.document.debug, DebugSettings())
        XCTAssertEqual(settings.document.face, FaceSettings())
        XCTAssertEqual(settings.llm.mode, LLMConfig().mode)
        XCTAssertEqual(settings.llm.remote, RemoteServerConfig())
        XCTAssertNil(settings.contextParams(forModelID: "keep-me.gguf"), "the context-size override is gone")
        XCTAssertEqual(settings.activeModelID, "keep-me.gguf", "the selected model stays")
        XCTAssertEqual(settings.llm.localModelID, "keep-me.gguf")
        XCTAssertEqual(out["maxTokens"] as? Int, SamplingParams.voiceDefault.maxTokens)
        XCTAssertEqual(NativeToolCalling.openerThreshold, NativeToolCalling.calibratedThreshold)
        XCTAssertNil(PromptComposer.debugLead)
        XCTAssertFalse(FaceDebugPause.shared.paused)
        XCTAssertFalse(pipeline.sharedAudio.bridge.micIsolated)
        XCTAssertTrue(pipeline.idle.debugHeld.isEmpty)
        XCTAssertFalse(rec.debugSavingOff)
        XCTAssertEqual(llm.toolFormatOverride, "")
        XCTAssertEqual(pipeline.conversationHistory.count, 0)
    }
}
