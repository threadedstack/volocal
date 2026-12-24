import XCTest
@testable import Volocal

/// A06: SettingsStore persistence. Every test uses its own temp file and Keychain service.
@MainActor
final class SettingsStoreTests: XCTestCase {
    private var dirs: [URL] = []
    private var services: [String] = []

    override func tearDown() {
        for d in dirs { try? FileManager.default.removeItem(at: d) }
        for s in services { for a in [SettingsStore.accountAPIKey] { try? Keychain(service: s).delete(account: a) } }
        dirs = []; services = []
        super.tearDown()
    }

    private func fresh() -> (file: URL, kc: Keychain) {
        let d = FileManager.default.temporaryDirectory.appendingPathComponent("settings-tests-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        dirs.append(d)
        let svc = "com.threadedstack.volocal.tests.\(UUID().uuidString)"
        services.append(svc)
        return (d.appendingPathComponent("settings.json"), Keychain(service: svc))
    }

    private func store(_ f: (file: URL, kc: Keychain)) -> SettingsStore { SettingsStore(fileURL: f.file, keychain: f.kc) }

    func testDefaults() {
        XCTAssertEqual(AudioSettings().bargeConfig, BargeGateConfig(), "the settings defaults are the gate's own tuning")
        let s = store(fresh())
        XCTAssertEqual(s.llm.mode, .localOnly)
        XCTAssertEqual(s.llm.remote.baseURL, "http://100.119.72.125:8080/v1")
        XCTAssertEqual(s.llm.remote.timeoutSeconds, 2.5)
        XCTAssertEqual(s.face.accentHex, "#4FC3F7")
        XCTAssertTrue(s.face.idleMotion)
        XCTAssertEqual(s.face.orientation, .auto)
        XCTAssertNil(s.loadedVersion)
        XCTAssertTrue(FileManager.default.fileExists(atPath: s.fileURL.path), "first launch writes the defaults file")
    }

    func testRoundTrip() throws {
        let f = fresh()
        let a = store(f)
        try a.set(key: "face.accentHex", value: "#ff8800")
        try a.set(key: "voice.speed", value: 1.25)
        try a.set(key: "voice.voiceName", value: "marius")
        try a.set(key: "llm.mode", value: "remotePreferredWithLocalFallback")
        try a.set(key: "llm.remote.baseURL", value: "http://100.1.2.3:9000/v1")
        try a.set(key: "face.sleepAfterSec", value: "off")
        try a.set(key: "face.orientation", value: "landscape")
        XCTAssertThrowsError(try a.set(key: "face.orientation", value: "sideways"))
        try a.set(key: "activeModelID", value: "m1.gguf")
        try a.set(key: "activePersonaID", value: "p1")
        try a.set(key: "templateOverrideID", value: "gemma")
        try a.set(key: "debug.moodPrefill", value: false)
        try a.set(key: "audio.preferredIOBufferMs", value: 20)
        try a.set(key: "samplingByModelID.m1.gguf", value: ["temperature": 0.2, "topK": 10])
        try a.set(key: "ctxByModelID.m1.gguf", value: ["nCtx": 4096])
        let b = store(f)
        XCTAssertEqual(b.face.accentHex, "#FF8800")
        XCTAssertEqual(b.voice.speed, 1.25)
        XCTAssertEqual(b.voice.voiceName, "marius")
        XCTAssertEqual(b.llm.mode, .remotePreferredWithLocalFallback)
        XCTAssertEqual(b.llm.remote.baseURL, "http://100.1.2.3:9000/v1")
        XCTAssertEqual(b.face.sleepAfterSec, 0)
        XCTAssertEqual(b.face.orientation, .landscape)
        XCTAssertEqual(OrientationLock.auto.mask, .allButUpsideDown)
        XCTAssertEqual(OrientationLock.portrait.mask, .portrait)
        XCTAssertEqual(OrientationLock.landscape.mask, .landscape)
        XCTAssertEqual(b.activeModelID, "m1.gguf")
        XCTAssertEqual(b.llm.localModelID, "m1.gguf")
        XCTAssertEqual(b.activePersonaID, "p1")
        XCTAssertEqual(b.templateOverrideID, "gemma")
        XCTAssertFalse(b.debug.moodPrefill)
        XCTAssertEqual(b.audio.preferredIOBufferMs, 20)
        XCTAssertEqual(b.sampling(forModelID: "m1.gguf")?.temperature, 0.2)
        XCTAssertEqual(b.sampling(forModelID: "m1.gguf")?.topK, 10)
        XCTAssertEqual(b.contextParams(forModelID: "m1.gguf")?.nCtx, 4096)
        XCTAssertNil(b.sampling(forModelID: "other"))
        XCTAssertEqual(b.loadedVersion, SettingsDocument.currentSchemaVersion)
        XCTAssertEqual(b.document, a.document)
    }

    func testPerModelSamplingIsIndependent() {
        let s = store(fresh())
        var p = SamplingParams.voiceDefault; p.temperature = 0.1
        var q = SamplingParams.voiceDefault; q.temperature = 1.5
        s.setSampling(p, forModelID: "a"); s.setSampling(q, forModelID: "b")
        XCTAssertEqual(s.sampling(forModelID: "a")?.temperature, 0.1)
        XCTAssertEqual(s.sampling(forModelID: "b")?.temperature, 1.5)
        s.setSampling(nil, forModelID: "a")
        XCTAssertNil(s.sampling(forModelID: "a"))
        XCTAssertNotNil(s.sampling(forModelID: "b"))
    }

    func testMigrationFromV0() throws {
        let f = fresh()
        let legacy: [String: Any] = ["accent": "#112233", "voice": "jean", "speed": 1.5, "model": "old.gguf", "persona": "p9"]
        try JSONSerialization.data(withJSONObject: legacy).write(to: f.file)
        let s = store(f)
        XCTAssertEqual(s.migratedFrom, 0)
        XCTAssertEqual(s.face.accentHex, "#112233")
        XCTAssertEqual(s.voice.voiceName, "jean")
        XCTAssertEqual(s.voice.speed, 1.5)
        XCTAssertEqual(s.activeModelID, "old.gguf")
        XCTAssertEqual(s.activePersonaID, "p9")
        // The upgraded document was written back at the current version.
        let onDisk = try JSONSerialization.jsonObject(with: Data(contentsOf: f.file)) as? [String: Any]
        XCTAssertEqual(onDisk?["schemaVersion"] as? Int, SettingsDocument.currentSchemaVersion)
        XCTAssertNil(onDisk?["accent"])
    }

    func testV1FileMissingNewFieldsKeepsExistingValues() throws {
        let f = fresh()
        let v1: [String: Any] = ["schemaVersion": 1, "face": ["accentHex": "#00FF00"], "voice": ["speed": 0.8]]
        try JSONSerialization.data(withJSONObject: v1).write(to: f.file)
        let s = store(f)
        XCTAssertEqual(s.migratedFrom, 1)   // v1 to v2 (S05: unapplied eou default)
        XCTAssertEqual(s.face.accentHex, "#00FF00")
        XCTAssertTrue(s.face.idleMotion, "missing field takes its default")
        XCTAssertEqual(s.voice.speed, 0.8)
        XCTAssertEqual(s.voice.voiceName, "alba")
    }

    func testFutureVersionIsReadBestEffort() throws {
        let f = fresh()
        let v: [String: Any] = ["schemaVersion": 99, "face": ["accentHex": "#ABCDEF", "newThing": 1], "brandNew": [1, 2]]
        try JSONSerialization.data(withJSONObject: v).write(to: f.file)
        let s = store(f)
        XCTAssertFalse(s.recoveredFromCorruption)
        XCTAssertEqual(s.face.accentHex, "#ABCDEF")
        XCTAssertEqual(s.loadedVersion, 99)
    }

    func testCorruptFileFallsBackToDefaultsAndKeepsAside() throws {
        let f = fresh()
        try Data("{ not json ".utf8).write(to: f.file)
        let s = store(f)
        XCTAssertTrue(s.recoveredFromCorruption)
        XCTAssertEqual(s.face, FaceSettings())
        XCTAssertEqual(s.llm.mode, .localOnly)
        XCTAssertTrue(FileManager.default.fileExists(atPath: f.file.deletingLastPathComponent().appendingPathComponent("settings.corrupt.json").path))
        // And the store is usable afterwards.
        try s.set(key: "face.transcript", value: true)
        XCTAssertTrue(store(f).face.transcript)
    }

    func testWrongTypeInOneSectionOnlyResetsThatSection() throws {
        let f = fresh()
        let v: [String: Any] = ["schemaVersion": 1, "face": "oops", "voice": ["voiceName": "jean"]]
        try JSONSerialization.data(withJSONObject: v).write(to: f.file)
        let s = store(f)
        XCTAssertEqual(s.face, FaceSettings())
        XCTAssertEqual(s.voice.voiceName, "jean")
    }

    func testAPIKeyGoesToKeychainNotFile() throws {
        let f = fresh()
        let a = store(f)
        let secret = "sk-test-SECRET-1234567890"
        try a.set(key: "llm.remote.apiKey", value: secret)
        XCTAssertEqual(try f.kc.get(account: SettingsStore.accountAPIKey), secret)
        let raw = try String(contentsOf: f.file, encoding: .utf8)
        XCTAssertFalse(raw.contains(secret))
        XCTAssertFalse(raw.lowercased().contains("apikey"))
        // A relaunch gets it back from the Keychain.
        XCTAssertEqual(store(f).llm.remote.apiKey, secret)
        XCTAssertEqual(a.json()["apiKeySet"] as? Bool, true)
        XCTAssertFalse("\(a.json())".contains(secret))
        // Clearing removes it.
        try a.set(key: "llm.remote.apiKey", value: "")
        XCTAssertNil(try f.kc.get(account: SettingsStore.accountAPIKey))
        XCTAssertEqual(store(f).llm.remote.apiKey, "")
    }

    func testValidationRejectsBadValuesAndKeepsState() {
        let s = store(fresh())
        XCTAssertThrowsError(try s.set(key: "face.accentHex", value: "orange"))
        XCTAssertThrowsError(try s.set(key: "face.accentHex", value: "#FFF"))
        XCTAssertThrowsError(try s.set(key: "voice.speed", value: 9))
        XCTAssertThrowsError(try s.set(key: "voice.voiceName", value: "nobody"))
        XCTAssertThrowsError(try s.set(key: "llm.mode", value: "sideways"))
        XCTAssertThrowsError(try s.set(key: "llm.remote.baseURL", value: "ftp://x"))
        XCTAssertThrowsError(try s.set(key: "face.idleMotion", value: 3))
        XCTAssertThrowsError(try s.set(key: "nope.key", value: 1)) { XCTAssertEqual($0 as? SettingsError, .unknownKey("nope.key")) }
        XCTAssertThrowsError(try s.set(key: "samplingByModelID.m", value: ["bogus": 1]))
        XCTAssertEqual(s.face, FaceSettings())
        XCTAssertEqual(s.voice, VoiceSettings())
    }

    func testSleepAfterAcceptsOffAndNumber() throws {
        let s = store(fresh())
        try s.set(key: "face.sleepAfterSec", value: 30)
        XCTAssertEqual(s.face.sleepAfterSec, 30)
        try s.set(key: "face.sleepAfterSec", value: "off")
        XCTAssertEqual(s.face.sleepAfterSec, 0)
    }

    func testLoadingSentinelPersistsAndCountsStaleLaunches() {
        let f = fresh()
        let a = store(f)
        a.beginLoading(modelID: "m.gguf")
        XCTAssertNotNil(a.loadingModelSentinel)
        // Simulated crash: no endLoading. Next launches see it and count.
        let b = store(f)
        XCTAssertEqual(b.staleSentinelAtLaunch?.modelID, "m.gguf")
        XCTAssertEqual(b.staleSentinelAtLaunch?.staleLaunches, 1)
        let c = store(f)
        XCTAssertEqual(c.staleSentinelAtLaunch?.staleLaunches, 2)
        // A new attempt on the same model keeps the count; a clean finish clears it.
        c.beginLoading(modelID: "m.gguf")
        XCTAssertEqual(c.loadingModelSentinel?.staleLaunches, 2)
        c.endLoading()
        XCTAssertNil(store(f).staleSentinelAtLaunch)
    }

    func testEveryMutationIsOnDiskImmediately() throws {
        let f = fresh()
        let s = store(f)
        try s.set(key: "face.metricsOverlay", value: true)
        let raw = try JSONSerialization.jsonObject(with: Data(contentsOf: f.file)) as? [String: Any]
        XCTAssertEqual((raw?["face"] as? [String: Any])?["metricsOverlay"] as? Bool, true)
    }

    func testDirectPropertyMutationPersists() {
        let f = fresh()
        let s = store(f)
        s.face.accentHex = "#010203"
        s.llm.mode = .remoteOnly
        let b = store(f)
        XCTAssertEqual(b.face.accentHex, "#010203")
        XCTAssertEqual(b.llm.mode, .remoteOnly)
    }

    func testKeychainRoundTripAndOverwrite() throws {
        let kc = fresh().kc
        XCTAssertNil(try kc.get(account: "x"))
        try kc.set("one", account: "x")
        try kc.set("two", account: "x")
        XCTAssertEqual(try kc.get(account: "x"), "two")
        try kc.delete(account: "x")
        XCTAssertNil(try kc.get(account: "x"))
        try kc.delete(account: "x")   // deleting a missing item is not an error
    }

    /// Row 13: a Keychain read that fails with a real Security status must surface, not read as an empty key.
    func testFailedKeychainReadSurfacesAnError() throws {
        let f = fresh()
        try f.kc.set("sekret", account: SettingsStore.accountAPIKey)
        var bad = f.kc
        bad.accessGroup = "ZZZZZZZZZZ.not.entitled"
        XCTAssertThrowsError(try bad.get(account: SettingsStore.accountAPIKey)) { err in
            guard case Keychain.KeychainError.status(let st) = err else { return XCTFail("wrong error \(err)") }
            XCTAssertNotEqual(st, errSecItemNotFound)
            XCTAssertNotEqual(st, errSecSuccess)
        }
        // Missing item is still plain nil (not an error).
        XCTAssertNil(try f.kc.get(account: "never-set"))

        let s = SettingsStore(fileURL: f.file, keychain: bad)
        XCTAssertNotNil(s.keychainReadError)
        XCTAssertEqual(s.json()["apiKeySet"] as? Bool, false)
        XCTAssertNotNil(s.json()["apiKeyError"] as? String)
        // A healthy store has no error and sees the key.
        let ok = store(f)
        XCTAssertNil(ok.keychainReadError)
        XCTAssertEqual(ok.llm.remote.apiKey, "sekret")
        XCTAssertTrue(ok.json()["apiKeyError"] is NSNull)
        // The failed read did not delete the stored secret.
        XCTAssertEqual(try f.kc.get(account: SettingsStore.accountAPIKey), "sekret")
    }

    // MARK: Review fixes

    func testNumbersZeroAndOneAreNumbersNotBools() throws {
        let s = store(fresh())
        try s.set(key: "voice.speed", value: NSNumber(value: 1))
        XCTAssertEqual(s.voice.speed, 1)
        try s.set(key: "face.sleepAfterSec", value: NSNumber(value: 0))
        XCTAssertEqual(s.face.sleepAfterSec, 0)
        try s.set(key: "face.sleepAfterSec", value: NSNumber(value: 1))
        XCTAssertEqual(s.face.sleepAfterSec, 1)
        try s.set(key: "face.transcript", value: NSNumber(value: true))
        XCTAssertTrue(s.face.transcript)
        XCTAssertThrowsError(try s.set(key: "face.transcript", value: NSNumber(value: 3)))
        XCTAssertThrowsError(try s.set(key: "voice.speed", value: NSNumber(value: true)))
    }

    func testBadPerModelEntryDropsOnlyThatEntry() throws {
        let f = fresh()
        let v: [String: Any] = [
            "schemaVersion": SettingsDocument.currentSchemaVersion,
            "ctxByModelID": ["good": ["nCtx": 4096], "partial": ["nCtx": 1024], "bad": ["nCtx": "x"]],
            "samplingByModelID": ["a": ["temperature": 0.33], "b": ["temperature": "hot"]],
        ]
        try JSONSerialization.data(withJSONObject: v).write(to: f.file)
        let s = store(f)
        XCTAssertEqual(s.contextParams(forModelID: "good")?.nCtx, 4096)
        XCTAssertEqual(s.contextParams(forModelID: "partial")?.nBatch, 512)
        XCTAssertEqual(s.contextParams(forModelID: "bad")?.nCtx, 0)   // bad field -> default (automatic), entry kept
        XCTAssertEqual(s.sampling(forModelID: "a")?.temperature, 0.33)
        XCTAssertNil(s.sampling(forModelID: "b"))
    }

    func testPersistedContextParamsAreNormalized() throws {
        let f = fresh()
        let v: [String: Any] = ["schemaVersion": SettingsDocument.currentSchemaVersion, "ctxByModelID": ["m": ["nCtx": 100, "nBatch": 1_000_000_000]]]
        try JSONSerialization.data(withJSONObject: v).write(to: f.file)
        let p = store(f).contextParams(forModelID: "m")
        XCTAssertEqual(p?.nCtx, 256)
        XCTAssertEqual(p?.nBatch, 4096)
    }

    func testStoredContextSizesBecomeAutomaticInV4() throws {
        let f = fresh()
        let v: [String: Any] = ["schemaVersion": 3, "ctxByModelID": ["m": ["nCtx": 2048, "nBatch": 256], "k": ["nCtx": 4096]]]
        try JSONSerialization.data(withJSONObject: v).write(to: f.file)
        let p = store(f).contextParams(forModelID: "m")
        XCTAssertEqual(p?.nCtx, 0, "the old fixed default is not a choice of the user")
        XCTAssertEqual(p?.nBatch, 256)
        XCTAssertEqual(store(f).contextParams(forModelID: "k")?.nCtx, 4096, "a size the user chose stays")
    }

    func testOverrideMarkerLeftByADeadLaunchResetsTheSizeToAutomatic() throws {
        let f = fresh()
        let v: [String: Any] = ["schemaVersion": SettingsDocument.currentSchemaVersion,
                                "ctxByModelID": ["m": ["nCtx": 262_144, "nBatch": 256], "k": ["nCtx": 4096]],
                                "loadingOverride": ["modelID": "m", "value": 262_144]]
        try JSONSerialization.data(withJSONObject: v).write(to: f.file)
        let s = store(f)
        XCTAssertEqual(s.recoveredOverride, OverrideMarker(modelID: "m", value: 262_144))
        XCTAssertEqual(s.contextParams(forModelID: "m")?.nCtx, 0, "automatic again")
        XCTAssertEqual(s.contextParams(forModelID: "m")?.nBatch, 256, "the model's other load settings stay")
        XCTAssertEqual(s.contextParams(forModelID: "k")?.nCtx, 4096, "another model's size stays")
        XCTAssertNil(s.loadingOverride)
        XCTAssertNil(store(f).recoveredOverride, "the notice is for one launch only")
    }

    func testOverrideMarkerIsWrittenBeforeALoadAndClearedAfterTheFirstReply() throws {
        let f = fresh()
        let s = store(f)
        s.setContextParams({ var p = ContextInitParams(); p.nCtx = 8192; return p }(), forModelID: "m")
        s.beginOverrideLoad(modelID: "other")
        XCTAssertNil(s.loadingOverride, "no marker for a model on automatic")
        s.beginOverrideLoad(modelID: "m")
        func onDisk() throws -> [String: Any]? {
            (try JSONSerialization.jsonObject(with: Data(contentsOf: f.file)) as? [String: Any])?["loadingOverride"] as? [String: Any]
        }
        XCTAssertEqual(try onDisk()?["modelID"] as? String, "m", "on disk before the load")
        XCTAssertEqual(try onDisk()?["value"] as? Int, 8192)
        s.endOverrideLoad()
        XCTAssertNil(try onDisk())
    }

    func testUnreadableFileIsNotOverwritten() throws {
        let f = fresh()
        try FileManager.default.createDirectory(at: f.file, withIntermediateDirectories: true)   // a directory: read fails, not "missing"
        let s = store(f)
        s.face.accentHex = "#123456"
        var isDir: ObjCBool = false
        XCTAssertTrue(FileManager.default.fileExists(atPath: f.file.path, isDirectory: &isDir))
        XCTAssertTrue(isDir.boolValue)
        XCTAssertEqual(s.saveCount, 0)
    }

    func testSavingOverFutureVersionBacksItUp() throws {
        let f = fresh()
        let v: [String: Any] = ["schemaVersion": 99, "brandNew": [1, 2]]
        try JSONSerialization.data(withJSONObject: v).write(to: f.file)
        let s = store(f)
        s.face.accentHex = "#010203"
        let backup = f.file.deletingLastPathComponent().appendingPathComponent("settings.v99.json")
        let obj = try JSONSerialization.jsonObject(with: Data(contentsOf: backup)) as? [String: Any]
        XCTAssertEqual(obj?["schemaVersion"] as? Int, 99)
        XCTAssertNotNil(obj?["brandNew"])
    }
}
