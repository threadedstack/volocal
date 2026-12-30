import XCTest
@testable import Volocal

// target: sim (pure logic: voice file checks, fallback, settings ranges and migration; no model, audio or network)
@MainActor
final class VoiceSettingsTests: XCTestCase {
    private func tempRepo(voices: [String]) throws -> URL {
        let repo = FileManager.default.temporaryDirectory.appendingPathComponent("voices-\(UUID().uuidString)")
        let dir = repo.appendingPathComponent("constants_bin")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        for v in voices { try Data([1]).write(to: dir.appendingPathComponent("\(v)_audio_prompt.bin")) }
        return repo
    }

    func testOnDiskIsPerVoiceFileAndIgnoresUnknownNames() throws {
        let repo = try tempRepo(voices: ["alba", "marius", "george"])
        defer { try? FileManager.default.removeItem(at: repo) }
        XCTAssertEqual(VoiceLibrary.onDisk(repo: repo), ["alba", "marius"], "george is not a PocketTTS voice, even with a file")
        XCTAssertFalse(VoiceLibrary.isOnDisk("fantine", repo: repo))
    }

    func testFallbackToDefaultCachedVoiceWhenPersistedIsMissing() {
        XCTAssertEqual(VoiceLibrary.effective(persisted: "marius", onDisk: ["alba", "marius"]), "marius")
        XCTAssertEqual(VoiceLibrary.effective(persisted: "fantine", onDisk: ["alba", "marius"]), "alba")
        XCTAssertEqual(VoiceLibrary.effective(persisted: "fantine", onDisk: ["jean", "marius"]), "jean")
    }

    func testOfflineDisablesOnlyVoicesNotOnDisk() {
        XCTAssertNil(VoiceLibrary.disabledReason(voice: "jean", onDisk: true, online: false))
        XCTAssertNotNil(VoiceLibrary.disabledReason(voice: "jean", onDisk: false, online: false))
        XCTAssertNil(VoiceLibrary.disabledReason(voice: "jean", onDisk: false, online: true))
    }

    func testUnknownVoiceIsRejectedBeforeAnyDownload() async {
        let tts = TTSManager()
        for call in [{ try await tts.selectVoice("george", download: true) }, { try await tts.downloadVoice("george") }] {
            do { try await call(); XCTFail("george must be rejected") } catch let e as TTSError {
                guard case .unknownVoice("george") = e else { return XCTFail("wrong error \(e)") }
            } catch { XCTFail("wrong error \(error)") }
        }
        do { try await tts.selectVoice("marius") } catch {}   // known: reaches the engine/disk check, never "unknown"
        XCTAssertEqual(tts.selectedVoice, "alba")
    }

    func testEouRangeAndDefault() throws {
        let f = FileManager.default.temporaryDirectory.appendingPathComponent("eou-\(UUID().uuidString)/settings.json")
        let s = SettingsStore(fileURL: f, keychain: Keychain(service: "com.threadedstack.volocal.tests.\(UUID().uuidString)"))
        XCTAssertEqual(s.voice.eouDebounceMs, 300)
        try s.set(key: "voice.eouDebounceMs", value: 900)
        XCTAssertEqual(s.voice.eouDebounceMs, 900)
        XCTAssertThrowsError(try s.set(key: "voice.eouDebounceMs", value: 100))
        XCTAssertThrowsError(try s.set(key: "voice.eouDebounceMs", value: 1300))
        XCTAssertThrowsError(try s.set(key: "voice.speed", value: 1.6))
        XCTAssertThrowsError(try s.set(key: "voice.voiceName", value: "george"))
    }

    func testCompanionSwitchesDefaultOnAndLegacyBlobDecodesOn() throws {
        XCTAssertTrue(VoiceSettings().companionEffect)
        XCTAssertTrue(VoiceSettings().breathing)
        let legacy = Data(#"{"voiceName":"marius","speed":1.2,"eouDebounceMs":400}"#.utf8)
        let v = try JSONDecoder().decode(VoiceSettings.self, from: legacy)
        XCTAssertTrue(v.companionEffect)
        XCTAssertTrue(v.breathing)
        XCTAssertEqual(v.voiceName, "marius")
    }

    func testCompanionKeysAreAllowedAndFollowSetForTheHarnessState() throws {
        let f = FileManager.default.temporaryDirectory.appendingPathComponent("comp-\(UUID().uuidString)/settings.json")
        let s = SettingsStore(fileURL: f, keychain: Keychain(service: "com.threadedstack.volocal.tests.\(UUID().uuidString)"))
        XCTAssertTrue(SettingsStore.keys.contains("voice.companionEffect"))
        XCTAssertTrue(SettingsStore.keys.contains("voice.breathing"))
        try s.set(key: "voice.companionEffect", value: false)
        try s.set(key: "voice.breathing", value: "false")
        XCTAssertFalse(s.voice.companionEffect)   // the harness `voice` state reads these fields
        XCTAssertFalse(s.voice.breathing)
        try s.set(key: "voice.companionEffect", value: true)
        XCTAssertTrue(s.voice.companionEffect)
        XCTAssertFalse(s.voice.breathing)
        XCTAssertThrowsError(try s.set(key: "voice.companionEfect", value: true))
        XCTAssertThrowsError(try s.set(key: "voice.breathing", value: 3))
    }

    func testV1UnappliedEouDefaultMigratesTo300ButChosenValuesStay() {
        let old: [String: Any] = ["schemaVersion": 1, "voice": ["eouDebounceMs": 640]]
        XCTAssertEqual(((SettingsMigration.migrate(old).json["voice"]) as? [String: Any])?["eouDebounceMs"] as? Int, 300)
        let chosen: [String: Any] = ["schemaVersion": 1, "voice": ["eouDebounceMs": 900]]
        XCTAssertEqual(((SettingsMigration.migrate(chosen).json["voice"]) as? [String: Any])?["eouDebounceMs"] as? Int, 900)
    }

    func testV2OldNearEndDefaultMigratesTo50ButChosenValuesStay() {
        func nearEnd(_ v: Any) -> Double? {
            let out = SettingsMigration.migrate(["schemaVersion": 2, "audio": ["bargeNearEndMs": v]])
            return (out.json["audio"] as? [String: Any])?["bargeNearEndMs"] as? Double
        }
        XCTAssertEqual(nearEnd(100.0), 50)
        XCTAssertEqual(nearEnd(100), 50, "JSON whole numbers decode as integers too")
        XCTAssertEqual(nearEnd(75.0), 75, "a value the user chose stays")
        XCTAssertEqual(nearEnd(50.0), 50)
        let migrated = SettingsMigration.migrate(["schemaVersion": 2, "audio": ["bargeNearEndMs": 100.0]])
        XCTAssertEqual(migrated.json["schemaVersion"] as? Int, SettingsDocument.currentSchemaVersion)
        let data = try! JSONSerialization.data(withJSONObject: migrated.json)
        XCTAssertEqual(try! JSONDecoder().decode(SettingsDocument.self, from: data).audio.bargeNearEndMs, 50)
    }
}
