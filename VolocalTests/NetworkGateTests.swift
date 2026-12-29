import XCTest
@testable import Volocal

// target: sim
final class NetworkGateTests: XCTestCase {
    func testDecisionTable() {
        for kind in [NetworkKind.download, .remote, .search] {
            XCTAssertNil(NetworkGate.decide(kind, path: .satisfied, mode: nil))
            XCTAssertNil(NetworkGate.decide(kind, path: .unknown, mode: nil), "an unreported path must not refuse")
            XCTAssertEqual(NetworkGate.decide(kind, path: .unsatisfied, mode: nil), .offline(kind))
        }
        XCTAssertEqual(NetworkGate.decide(.remote, path: .satisfied, mode: .localOnly), .localOnly, "localOnly never calls the remote")
        XCTAssertNil(NetworkGate.decide(.download, path: .satisfied, mode: .localOnly), "localOnly does not block model downloads")
        XCTAssertNil(NetworkGate.decide(.remote, path: .satisfied, mode: .remoteOnly))
    }

    func testAllowCountsAndUnderTheKillRecordsABlockedAttempt() throws {
        let g = OfflineGuard.shared
        g.setEnabled(false); g.reset()
        defer { g.setEnabled(false); g.reset() }
        let before = NetworkGate.shared.checks["download", default: 0]
        try NetworkGate.allow(.download)
        XCTAssertEqual(NetworkGate.shared.checks["download"], before + 1)
        XCTAssertEqual(g.blockedAttempts, 0)

        g.setEnabled(true)
        XCTAssertThrowsError(try NetworkGate.allow(.download)) { XCTAssertEqual($0 as? NetworkGateError, .offline(.download)) }
        XCTAssertEqual(g.blockedAttempts, 1, "a gate call under the offline kill is a caught attempt")
        XCTAssertEqual(g.blockedHosts["gate-download"], 1)
        XCTAssertTrue(NetworkGate.shared.isOffline)
    }

    func testMissingSpeechModelFilesAreAllReported() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("x01-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let fm = FileManager.default

        // STT: every file counts, an empty compiled-model folder does not.
        XCTAssertEqual(Set(ModelRegistry.missingSTTFiles(in: root)),
                       ["streaming_encoder.mlmodelc", "decoder.mlmodelc", "joint_decision.mlmodelc", "vocab.json"])
        func put(_ url: URL) throws {
            try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data([1, 2, 3]).write(to: url)
        }
        for m in ModelRegistry.sttRequiredFiles { try put(root.appendingPathComponent(m).appendingPathComponent("coremldata.bin")) }
        XCTAssertEqual(ModelRegistry.missingSTTFiles(in: root), ["vocab.json"])
        try put(root.appendingPathComponent("vocab.json"))
        XCTAssertTrue(ModelRegistry.missingSTTFiles(in: root).isEmpty)
        try fm.removeItem(at: root.appendingPathComponent("decoder.mlmodelc/coremldata.bin"))
        XCTAssertEqual(ModelRegistry.missingSTTFiles(in: root), ["decoder.mlmodelc"])

        // TTS: the four models, the constants and the boot voice.
        let repo = ModelRegistry.ttsRepoDirectory(base: root.appendingPathComponent("tts"))
        XCTAssertEqual(ModelRegistry.missingTTSFiles(repo: repo).count, 8)
        for m in ["cond_step", "flowlm_step", "flow_decoder", "mimi_decoder_v2"] {
            try put(repo.appendingPathComponent("\(m).mlmodelc/coremldata.bin"))
        }
        for f in ["bos_emb.bin", "text_embed_table.bin", "tokenizer.model"] { try put(repo.appendingPathComponent("constants_bin/\(f)")) }
        XCTAssertEqual(ModelRegistry.missingTTSFiles(repo: repo), ["constants_bin/alba_audio_prompt.bin"])
        try put(repo.appendingPathComponent("constants_bin/alba_audio_prompt.bin"))
        XCTAssertTrue(ModelRegistry.missingTTSFiles(repo: repo).isEmpty)
    }
}
