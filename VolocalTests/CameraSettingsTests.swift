import CoreVideo
import XCTest
@testable import Volocal

// target: sim (settings, conversion and fixture logic: no sensor, model, audio, thermal, lock or performance dependency)
@MainActor
final class CameraSettingsTests: XCTestCase {
    private var dirs: [URL] = []

    override func tearDown() {
        for d in dirs { try? FileManager.default.removeItem(at: d) }
        dirs = []
        super.tearDown()
    }

    private func store(at file: URL? = nil) -> (SettingsStore, URL) {
        let d = FileManager.default.temporaryDirectory.appendingPathComponent("camera-tests-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        dirs.append(d)
        let f = file ?? d.appendingPathComponent("settings.json")
        return (SettingsStore(fileURL: f, keychain: Keychain(service: "com.threadedstack.volocal.tests.\(UUID().uuidString)")), f)
    }

    func testDefaults() {
        let c = CameraSettings()
        XCTAssertEqual(c.mode, .onRequest)
        XCTAssertEqual(c.position, .front)
        XCTAssertEqual(c.intervalMs, CameraSettings.defaultIntervalMs)
        XCTAssertEqual(store().0.camera, c)
    }

    func testSetKeysPersistAcrossReload() throws {
        let (a, file) = store()
        try a.set(key: "camera.mode", value: "continuous")
        try a.set(key: "camera.position", value: "back")
        try a.set(key: "camera.intervalMs", value: 350)
        let (b, _) = store(at: file)
        XCTAssertEqual(b.camera.mode, .continuous)
        XCTAssertEqual(b.camera.position, .back)
        XCTAssertEqual(b.camera.intervalMs, 350)
    }

    func testSetKeysRejectBadValues() {
        let (s, _) = store()
        XCTAssertThrowsError(try s.set(key: "camera.mode", value: "always"))
        XCTAssertThrowsError(try s.set(key: "camera.position", value: "side"))
        XCTAssertThrowsError(try s.set(key: "camera.intervalMs", value: 10))
        XCTAssertThrowsError(try s.set(key: "camera.intervalMs", value: 6000))
        XCTAssertEqual(s.camera, CameraSettings())
    }

    func testLenientDecodeKeepsGoodFieldsAndClampsInterval() throws {
        let json = #"{"mode":"nonsense","position":"back","intervalMs":99999}"#
        let c = try JSONDecoder().decode(CameraSettings.self, from: Data(json.utf8))
        XCTAssertEqual(c.mode, .onRequest, "an unknown mode falls back to the default")
        XCTAssertEqual(c.position, .back)
        XCTAssertEqual(c.intervalMs, 5000)
        XCTAssertEqual(try JSONDecoder().decode(CameraSettings.self, from: Data(#"{"intervalMs":1}"#.utf8)).intervalMs, 50)
        XCTAssertEqual(try JSONDecoder().decode(CameraSettings.self, from: Data("{}".utf8)), CameraSettings())
    }

    func testDocumentWithoutCameraGroupLoadsDefaults() throws {
        let (_, file) = store()
        try Data(#"{"schemaVersion":2,"voice":{"voiceName":"alba"}}"#.utf8).write(to: file)
        let (s, _) = store(at: file)
        XCTAssertEqual(s.camera, CameraSettings())
    }

    func testDisabledReasons() {
        for p in [CameraPermission.notDetermined, .authorized] {
            XCTAssertNil(CameraAvailability.reason(for: .onRequest, permission: p, visionBlocker: nil))
        }
        XCTAssertNotNil(CameraAvailability.reason(for: .onRequest, permission: .denied, visionBlocker: nil))
        XCTAssertNotNil(CameraAvailability.reason(for: .continuous, permission: .restricted, visionBlocker: nil))
        XCTAssertEqual(CameraAvailability.reason(for: .continuous, permission: .authorized, visionBlocker: "No projector"), "No projector")
        XCTAssertNil(CameraAvailability.reason(for: .off, permission: .denied, visionBlocker: "No projector"), "Off is always available")
    }

    func testServiceStaysStoppedWithoutPermissionOrWhenOff() async {
        let (s, _) = store()
        let cam = CameraService(settings: s, observeSystem: false)
        XCTAssertFalse(cam.shouldRun, "the test host never starts a capture session")
        let none = await cam.newestFrameOffMain(maxSide: 512)
        XCTAssertNil(none, "no sensor frame before the camera runs")
    }

    func testDefaultGateKeepsTheCameraOffUntilVisionInstallsIt() {
        let (s, _) = store()
        let cam = CameraService(settings: s, observeSystem: false)
        XCTAssertNotNil(cam.visionBlocker(), "no vision gate yet: the model is treated as unable to see")
        XCTAssertNotNil(CameraAvailability.reason(for: .onRequest, permission: .authorized, visionBlocker: cam.visionBlocker()))
    }

    func testRotationAngles() {
        XCTAssertEqual(CameraService.rotationAngle(for: .portrait), 90)
        XCTAssertEqual(CameraService.rotationAngle(for: .portraitUpsideDown), 270)
        XCTAssertEqual(CameraService.rotationAngle(for: .landscapeRight), 0)
        XCTAssertEqual(CameraService.rotationAngle(for: .landscapeLeft), 180)
    }

    // MARK: conversion

    /// 40x20 BGRA: left half pure red, right half pure blue.
    private func redBluePixelBuffer() throws -> CVPixelBuffer {
        var pb: CVPixelBuffer?
        CVPixelBufferCreate(nil, 40, 20, kCVPixelFormatType_32BGRA, nil, &pb)
        let buf = try XCTUnwrap(pb)
        CVPixelBufferLockBaseAddress(buf, [])
        let base = try XCTUnwrap(CVPixelBufferGetBaseAddress(buf)).assumingMemoryBound(to: UInt8.self)
        let stride = CVPixelBufferGetBytesPerRow(buf)
        for y in 0..<20 { for x in 0..<40 {
            let o = y * stride + x * 4
            let red = x < 20
            base[o] = red ? 0 : 255; base[o + 1] = 0; base[o + 2] = red ? 255 : 0; base[o + 3] = 255
        } }
        CVPixelBufferUnlockBaseAddress(buf, [])
        return buf
    }

    private struct BufferBox: @unchecked Sendable { let b: CVPixelBuffer }
    /// The converter traps on the main thread (DEBUG precondition), so the tests convert off it like the app does.
    private func convert(_ conv: PixelBufferConverter, maxSide: Int, rotation: Int = 0) async throws -> VisionImage? {
        let box = BufferBox(b: try redBluePixelBuffer())
        return await Task.detached { conv.convert(box.b, maxSide: maxSide, rotation: rotation) }.value
    }

    private func mustConvert(_ conv: PixelBufferConverter, maxSide: Int, rotation: Int = 0) async throws -> VisionImage {
        let img = try await convert(conv, maxSide: maxSide, rotation: rotation)
        return try XCTUnwrap(img)
    }

    private func pixel(_ i: VisionImage, _ x: Int, _ y: Int) -> [UInt8] {
        let o = (y * i.width + x) * 3
        return Array(i.rgb[o..<(o + 3)])
    }

    func testConvertDownscalesAndKeepsRGBOrder() async throws {
        let conv = PixelBufferConverter()
        let img = try await mustConvert(conv, maxSide: 20)
        XCTAssertEqual([img.width, img.height], [20, 10])
        XCTAssertEqual(img.rgb.count, 20 * 10 * 3)
        XCTAssertEqual(pixel(img, 3, 5), [255, 0, 0], "left half is red as R,G,B")
        XCTAssertEqual(pixel(img, 16, 5), [0, 0, 255])
        let full = try await mustConvert(conv, maxSide: 512)
        XCTAssertEqual([full.width, full.height], [40, 20], "never upscaled")
        XCTAssertNotEqual(img.id, full.id)
    }

    func testConvertRotatesUpright() async throws {
        let conv = PixelBufferConverter()
        let cw = try await mustConvert(conv, maxSide: 20, rotation: 90)
        XCTAssertEqual([cw.width, cw.height], [10, 20])
        XCTAssertEqual(pixel(cw, 5, 3), [255, 0, 0], "90 degrees clockwise: the left half ends on top")
        XCTAssertEqual(pixel(cw, 5, 16), [0, 0, 255])
        let ccw = try await mustConvert(conv, maxSide: 20, rotation: 270)
        XCTAssertEqual(pixel(ccw, 5, 3), [0, 0, 255])
        let half = try await mustConvert(conv, maxSide: 20, rotation: 180)
        XCTAssertEqual([half.width, half.height], [20, 10])
        XCTAssertEqual(pixel(half, 3, 5), [0, 0, 255])
    }

    func testStatsDistinguishFlatFromRealImages() async throws {
        let flat = VisionImage(width: 4, height: 4, rgb: Data(repeating: 90, count: 48))
        XCTAssertEqual(ImageEncoding.stats(flat).stddev, 0)
        XCTAssertEqual(ImageEncoding.stats(flat).distinctRed, 1)
        let img = try await mustConvert(PixelBufferConverter(), maxSide: 40)
        XCTAssertGreaterThan(ImageEncoding.stats(img).stddev, 50)
    }

    // MARK: fixture source

    func testFixtureFramesAreServedThroughNewestFrame() throws {
        let (s, _) = store()
        let cam = CameraService(settings: s, observeSystem: false)
        let bundle = Bundle(for: Self.self)
        let urls = try ["red-circle", "blue-square"].map { name in
            try XCTUnwrap(bundle.url(forResource: name, withExtension: "png") ?? bundle.url(forResource: name, withExtension: "png", subdirectory: "vision"))
        }
        try cam.useFixtureFrames(urls, cycleMs: 0)
        let a = try XCTUnwrap(cam.newestFixtureFrame(maxSide: 256))
        let b = try XCTUnwrap(cam.newestFixtureFrame(maxSide: 256))
        XCTAssertLessThanOrEqual(max(a.width, a.height), 256)
        XCTAssertNotEqual(a.id, b.id, "each call is a new image")
        XCTAssertEqual(cam.lastFrameSize?.width, b.width)
        XCTAssertGreaterThan(ImageEncoding.stats(a).stddev, 10)
        try cam.useFixtureFrames([], cycleMs: 0)
        XCTAssertNil(cam.fixtureNames)
        XCTAssertNil(cam.newestFixtureFrame(maxSide: 256), "back on the (stopped) sensor: no frame")
    }

    func testAPerFrameFixtureAdvancesOnlyOnDelivery() async throws {
        let (s, _) = store()
        let cam = CameraService(settings: s, observeSystem: false)
        let bundle = Bundle(for: Self.self)
        let urls = try ["red-circle", "blue-square"].map { name in
            try XCTUnwrap(bundle.url(forResource: name, withExtension: "png") ?? bundle.url(forResource: name, withExtension: "png", subdirectory: "vision"))
        }
        try cam.useFixtureFrames(urls, cycleMs: 0, perFrame: true)
        func pixels(_ f: CapturedFrame?) async throws -> Data {
            let frame = try XCTUnwrap(f)
            let image = await frame.convert()
            return try XCTUnwrap(image).rgb
        }
        let d0 = try await pixels(cam.capturedFrame(maxSide: 64, delivery: true))
        let look = try await pixels(cam.capturedFrame(maxSide: 64))
        let d1 = try await pixels(cam.capturedFrame(maxSide: 64, delivery: true))
        let d2 = try await pixels(cam.capturedFrame(maxSide: 64, delivery: true))
        XCTAssertEqual(look, d0, "a look reads the last delivered image and does not advance")
        XCTAssertNotEqual(d0, d1, "the next delivery is the next image")
        XCTAssertEqual(d0, d2, "the images repeat in order")
    }

    func testNewestFrameOffMainServesFixtureFramesAndNeverBlocksMain() async throws {
        let (s, _) = store()
        let cam = CameraService(settings: s, observeSystem: false)
        let bundle = Bundle(for: Self.self)
        let url = try XCTUnwrap(bundle.url(forResource: "red-circle", withExtension: "png") ?? bundle.url(forResource: "red-circle", withExtension: "png", subdirectory: "vision"))
        try cam.useFixtureFrames([url], cycleMs: 0)
        let fa = await cam.newestFrameOffMain(maxSide: 256), fb = await cam.newestFrameOffMain(maxSide: 256)
        let a = try XCTUnwrap(fa), b = try XCTUnwrap(fb)
        XCTAssertLessThanOrEqual(max(a.width, a.height), 256)
        XCTAssertNotEqual(a.id, b.id)
        try cam.useFixtureFrames([], cycleMs: 0)
        let none = await cam.newestFrameOffMain(maxSide: 256)
        XCTAssertNil(none)
    }

    func testStartFramesDeliversFixtureFramesEveryInterval() async throws {
        let (s, _) = store()
        let cam = CameraService(settings: s, observeSystem: false)
        let bundle = Bundle(for: Self.self)
        let url = try XCTUnwrap(bundle.url(forResource: "red-circle", withExtension: "png") ?? bundle.url(forResource: "red-circle", withExtension: "png", subdirectory: "vision"))
        try cam.useFixtureFrames([url], cycleMs: 0)
        var got: [VisionImage] = []
        cam.onFrame = { f in Task { @MainActor in if let i = await f.convert() { got.append(i) } } }
        cam.startFrames(intervalMs: 50, maxSide: 256)
        try await Task.sleep(nanoseconds: 600_000_000)
        cam.stopFrames()
        try await Task.sleep(nanoseconds: 100_000_000)   // conversions already started finish
        let n = got.count
        XCTAssertGreaterThanOrEqual(n, 5)
        XCTAssertLessThanOrEqual(n, 13)
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(got.count, n, "stopFrames stops the delivery")
        XCTAssertEqual(Set(got.map(\.id)).count, n)
    }

    // MARK: vision projector download action

    func testDownloadActionIsOfferedOnlyWhileTheProjectorCanBeDownloaded() {
        let r = ModelRecord(id: "a/b/m.gguf", origin: .hf, displayName: "M", relativePath: "hf/a/b/m.gguf", sizeBytes: 1, params: nil,
                            chatTemplateID: nil, ggufMeta: nil, addedAt: Date(), mmprojRelativePath: "hf/a/b/mmproj.gguf")
        for (status, can) in [(LocalModelStore.ProjectorStatus.missing, true), (.failed, true), (.downloading, false), (.downloaded, false), (.notNeeded, false)] {
            XCTAssertEqual(VisionCoordinator.gate(llmMode: .localOnly, record: r, projector: status).canDownload, can, "\(status)")
        }
        XCTAssertFalse(VisionCoordinator.gate(llmMode: .remoteOnly, record: r, projector: .missing).canDownload)
        // Wired: the coordinator installs the action on the camera while the active model's projector is missing.
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("vis-dl-\(UUID().uuidString)")
        dirs.append(root)
        let store = LocalModelStore(files: ModelFileStore(root: root.appendingPathComponent("models")), file: root.appendingPathComponent("m.json"),
                                    readMeta: { _, _ in throw GGUFError.badMagic }, cachedMeta: { _ in nil }, forgetActive: { _ in })
        store.seedForTests(r)
        let (settings, _) = self.store()
        settings.llm.mode = .localOnly
        settings.activeModelID = r.fileName
        let cam = CameraService(settings: settings, observeSystem: false)
        let coordinator = VisionCoordinator(llm: LLMManager(), camera: cam, store: store, settings: settings)
        XCTAssertNotNil(cam.visionDownload(), "missing projector: the Download vision projector action exists")
        XCTAssertEqual(coordinator.currentGate.canDownload, true)
        settings.llm.mode = .remoteOnly
        XCTAssertNil(cam.visionDownload(), "remote only: nothing to download")
    }
}
