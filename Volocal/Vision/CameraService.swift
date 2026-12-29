import AVFoundation
import Combine
import CoreMedia
import ImageIO
import SwiftUI
import UIKit

private let logger = VLog.logger("camera")

enum CameraPermission: String, Sendable {
    case notDetermined, authorized, denied, restricted

    init(_ s: AVAuthorizationStatus) {
        switch s {
        case .authorized: self = .authorized
        case .denied: self = .denied
        case .restricted: self = .restricted
        default: self = .notDetermined
        }
    }
}

/// Why a camera mode cannot be used right now (nil = usable). `visionBlocker` is the reason the active model cannot
/// see (no projector), supplied by the vision engine; nil while unknown or fine.
enum CameraAvailability {
    static func reason(for mode: CameraMode, permission: CameraPermission, visionBlocker: String?) -> String? {
        guard mode != .off else { return nil }
        switch permission {
        case .denied: return "Camera access is off for Volocal. Turn it on in iOS Settings."
        case .restricted: return "Camera access is restricted on this device."
        case .notDetermined, .authorized: break
        }
        return visionBlocker
    }
}

/// The newest camera pixel buffer, written by the capture queue and read on demand. Holds one retained buffer (no copy)
/// and the sensor delivery rate.
final class CameraFrameSlot: @unchecked Sendable {
    private let lock = NSLock()
    private var buffer: CVPixelBuffer?
    private var stamp: TimeInterval = 0
    private var sequence = 0
    private var windowStart: TimeInterval = 0
    private var windowCount = 0
    private var rate = 0.0
    private var lastArrival: TimeInterval = 0

    func put(_ pb: CVPixelBuffer, stamp: TimeInterval) {
        let now = ProcessInfo.processInfo.systemUptime
        lock.lock()
        buffer = pb; self.stamp = stamp; sequence += 1; lastArrival = now
        if windowStart == 0 { windowStart = now }
        windowCount += 1
        if now - windowStart >= 1 { rate = Double(windowCount) / (now - windowStart); windowStart = now; windowCount = 0 }
        lock.unlock()
    }

    func latest() -> (buffer: CVPixelBuffer, stamp: TimeInterval, sequence: Int)? {
        lock.lock(); defer { lock.unlock() }
        guard let b = buffer else { return nil }
        return (b, stamp, sequence)
    }

    var currentSequence: Int { lock.lock(); defer { lock.unlock() }; return sequence }

    /// Frames per second the sensor delivered over the last full second; 0 when none arrived for 1.5 s.
    var framesPerSec: Double {
        lock.lock(); defer { lock.unlock() }
        return ProcessInfo.processInfo.systemUptime - lastArrival > 1.5 ? 0 : rate
    }

    func clear() {
        lock.lock(); buffer = nil; windowStart = 0; windowCount = 0; rate = 0; lastArrival = 0; lock.unlock()
    }
}

/// Owns the capture session on its own serial queue. Video input only: the session never touches the app's audio session.
private final class CaptureEngine: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, @unchecked Sendable {
    let session = AVCaptureSession()
    let slot = CameraFrameSlot()
    private let queue = DispatchQueue(label: "volocal.camera.session")
    private let frameQueue = DispatchQueue(label: "volocal.camera.frames")
    private let output = AVCaptureVideoDataOutput()
    private var position: AVCaptureDevice.Position?
    private var configured = false

    override init() {
        super.init()
        session.automaticallyConfiguresApplicationAudioSession = false
    }

    /// Sensor frames per second the session delivers: only as many as the consumers read (an on-request picture is the newest frame,
    /// a continuous frame is taken every interval). The sensor at its full rate keeps the ISP and the pixel-format conversion busy and
    /// slows the speech and the language model sharing the SoC.
    func setFrameRate(_ fps: Int) {
        queue.async { [self] in
            targetFPS = fps
            applyFrameRate()
        }
    }
    private var targetFPS = CaptureEngine.onRequestFPS
    static let onRequestFPS = 10
    /// The lowest sensor rate while continuous frames are delivered (an interval of 200 ms or more).
    static let continuousMinFPS = 5

    /// Runs on `queue`.
    private func applyFrameRate() {
        guard let device = (session.inputs.first as? AVCaptureDeviceInput)?.device else { return }
        let ranges = device.activeFormat.videoSupportedFrameRateRanges
        guard let lo = ranges.map(\.minFrameRate).min(), let hi = ranges.map(\.maxFrameRate).max() else { return }
        let fps = min(max(Double(targetFPS), lo), hi)
        guard (try? device.lockForConfiguration()) != nil else { return }
        let d = CMTime(value: 1, timescale: CMTimeScale(fps.rounded()))
        device.activeVideoMinFrameDuration = d
        device.activeVideoMaxFrameDuration = d
        device.unlockForConfiguration()
    }

    /// Starts (`run`) or stops the session; (re)points it at `position`. Calls `done(error)` on the session queue.
    func apply(run: Bool, position wanted: AVCaptureDevice.Position, done: @escaping @Sendable (String?) -> Void) {
        queue.async { [self] in
            guard run else {
                if session.isRunning { session.stopRunning() }
                slot.clear()
                return done(nil)
            }
            if !configured || position != wanted {
                if let err = configure(position: wanted) { return done(err) }
            }
            if !session.isRunning { session.startRunning() }
            applyFrameRate()   // after the configuration committed: the preset can reset the frame durations
            done(nil)
        }
    }

    private func configure(position wanted: AVCaptureDevice.Position) -> String? {
        guard let device = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: wanted)
                ?? AVCaptureDevice.default(for: .video) else { return "no camera available" }
        // The new input is made before the old one goes: a failed switch keeps the previous camera.
        guard let input = try? AVCaptureDeviceInput(device: device) else { return "cannot open the \(wanted == .front ? "front" : "back") camera" }
        session.beginConfiguration()
        defer { session.commitConfiguration() }
        let old = session.inputs
        for i in old { session.removeInput(i) }
        guard session.canAddInput(input) else {
            for i in old where session.canAddInput(i) { session.addInput(i) }
            return "cannot use the \(wanted == .front ? "front" : "back") camera"
        }
        session.addInput(input)
        if !configured {
            session.sessionPreset = session.canSetSessionPreset(.vga640x480) ? .vga640x480 : .medium
            output.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
            output.alwaysDiscardsLateVideoFrames = true
            output.setSampleBufferDelegate(self, queue: frameQueue)
            guard session.canAddOutput(output) else { return "cannot read camera frames" }
            session.addOutput(output)
            configured = true
        }
        position = wanted
        return nil
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard let pb = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        slot.put(pb, stamp: CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(sampleBuffer)))
    }
}

/// The newest sensor (or fixture) frame at one delivery, not yet converted.
struct CapturedFrame {
    let sequence: Int
    /// Scales, rotates and packs the frame to the delivery's `maxSide` off the main actor; nil when it cannot be converted.
    let convert: @MainActor () async -> VisionImage?
}

/// A pixel buffer handed to a detached conversion (the buffer is immutable once the sensor delivered it).
private struct PixelBufferBox: @unchecked Sendable {
    let buffer: CVPixelBuffer
    init(_ b: CVPixelBuffer) { buffer = b }
}

/// The camera (spec 4H "Camera capture"). Sensor orientation assumed: the buffers of both cameras arrive in the sensor's
/// native landscape-right orientation, not mirrored (no connection rotation or mirroring is set), so `rotationAngle`
/// turns them upright and text stays readable. Proven by the upright frames `validation/v03.sh` saves. One `AVCaptureSession`, video input only, so voice processing and echo
/// cancellation are untouched. It follows `SettingsStore.camera`: it runs only while the mode is not `off`, the app is
/// in the foreground and permission is granted; a request for permission is made by `requestPermission()` (Camera
/// settings, the debug launch argument), never implicitly.
///
/// API for the vision features (V04 `[look]`, V05 continuous frames):
/// - `newestFrameOffMain(maxSide:)`: the newest frame, upright for the current interface orientation, downscaled to `maxSide`.
/// - `onFrame` + `startFrames(intervalMs:maxSide:)` / `stopFrames()`: the newest captured frame every interval, converted only when the receiver takes it (`CapturedFrame.convert`).
/// - `framesPerSec`, `permission`, `mode`, `position`, `isRunning`.
@MainActor
final class CameraService: ObservableObject {
    static let shared = CameraService()

    @Published private(set) var permission: CameraPermission
    @Published private(set) var isRunning = false
    @Published private(set) var lastError: String?

    /// Called on the main actor with the newest captured frame every interval while `startFrames` is active. The frame is only a
    /// reference to the sensor buffer: the scale, rotate and pack happen when the receiver calls `convert()` (a frame nobody takes
    /// is never converted, so it costs no CPU or GPU).
    var onFrame: ((CapturedFrame) -> Void)?
    /// False while a reply is under way: a turn takes the frames captured after the previous reply ended, so frames captured during
    /// one are not the ones the next turn needs (after a barge-in the merged turn simply has no frames from the cut reply, and the
    /// frames captured while the user speaks again). The conversion (scale, rotate, pack) is then not done, since it competes with
    /// the speech for the CPU.
    var wantsFrame: () -> Bool = { true }
    /// A one-line state of the vision model ("Volocal v4 vision ready", "Projector downloading 40%"); nil hides the row
    /// in Camera settings. Installed by the vision engine.
    var visionStatus: () -> String? = { nil }
    /// Why the active model cannot see (nil when it can or is unknown); disables the modes in Camera settings.
    /// Until the vision engine installs the real gate the model is treated as unable to see, so the camera stays off.
    var visionBlocker: () -> String? = { "Vision model not loaded" }
    /// The action that downloads the active model's missing vision projector; nil when nothing can be downloaded.
    var visionDownload: () -> (() -> Void)? = { nil }

    var mode: CameraMode { config.mode }
    var position: CameraPosition { config.position }
    /// Frames per second the sensor delivers (0 when the camera is not running).
    var framesPerSec: Double { engine.slot.framesPerSec }
    /// Size of the newest sensor buffer (native, before upright rotation and downscale).
    var sensorSize: (width: Int, height: Int)? {
        engine.slot.latest().map { (CVPixelBufferGetWidth($0.buffer), CVPixelBufferGetHeight($0.buffer)) }
    }
    /// Size of the last image `newestFrameOffMain` returned.
    private(set) var lastFrameSize: (width: Int, height: Int)?
    /// Frames `newestFrameOffMain` has produced from the sensor or the fixtures.
    private(set) var framesProduced = 0

    private let engine = CaptureEngine()
    private let converter = PixelBufferConverter()
    private var config: CameraSettings
    private var foreground = true
    private var cancellables = Set<AnyCancellable>()
    private var frameTask: Task<Void, Never>?
    private var deliveredSequence = 0
    private var runningWanted = false
    private var restartAttempts = 0
    /// DEBUG harness override: run the sensor although the vision gate says the model cannot see.
    var forceRun = false {
        didSet { if forceRun != oldValue { reconcile() } }
    }
    #if DEBUG
    private var fixture: Fixture?
    #endif

    private static let isTestHost = ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
        || ProcessInfo.processInfo.arguments.contains("-VolocalTestHost")

    init(settings: SettingsStore? = nil, observeSystem: Bool = true) {
        // Hosted unit tests never build the shared settings store.
        let store = settings ?? (Self.isTestHost ? nil : SettingsStore.shared)
        config = store?.camera ?? CameraSettings()
        permission = CameraPermission(AVCaptureDevice.authorizationStatus(for: .video))
        store?.$camera.removeDuplicates().sink { [weak self] new in
            // `@Published` fires before the store holds the new value: use the delivered one.
            self?.config = new
            self?.reconcile()
        }.store(in: &cancellables)
        reconcile()
        guard observeSystem else { return }
        let nc = NotificationCenter.default
        nc.publisher(for: AVCaptureSession.runtimeErrorNotification, object: engine.session).sink { [weak self] n in
            let msg = (n.userInfo?[AVCaptureSessionErrorKey] as? NSError)?.localizedDescription ?? "capture error"
            logger.error("[camera] runtime error: \(msg)")
            self?.lastError = msg
            self?.restartAfterError()
        }.store(in: &cancellables)
        nc.publisher(for: AVCaptureSession.didStartRunningNotification, object: engine.session).sink { [weak self] _ in
            self?.isRunning = true
            self?.restartAttempts = 0
        }.store(in: &cancellables)
        nc.publisher(for: AVCaptureSession.didStopRunningNotification, object: engine.session).sink { [weak self] _ in
            self?.isRunning = false
        }.store(in: &cancellables)
        nc.publisher(for: AVCaptureSession.wasInterruptedNotification, object: engine.session).sink { notification in
            logger.warning("[camera] interrupted reason=\(String(describing: notification.userInfo?[AVCaptureSessionInterruptionReasonKey]))")
        }.store(in: &cancellables)
    }

    // MARK: Lifecycle

    /// The scene moved to the foreground (`true`) or background. The camera stops in the background and resumes on return.
    func setForeground(_ on: Bool) {
        guard foreground != on else { return }
        foreground = on
        if on { refreshPermission() }
        reconcile()
    }

    /// Test hook: shows `p` as the permission state without asking iOS.
    func seedPermissionForTests(_ p: CameraPermission) { permission = p; permissionSeeded = true }
    private var permissionSeeded = false

    /// Re-reads the system permission (the user may have changed it in iOS Settings).
    func refreshPermission() {
        guard !permissionSeeded else { return }
        let p = CameraPermission(AVCaptureDevice.authorizationStatus(for: .video))
        if p != permission { permission = p; logger.info("[camera] permission=\(p.rawValue)") }
    }

    /// Asks iOS for camera access (shows the system alert the first time). Returns the resulting state.
    @discardableResult
    func requestPermission() async -> CameraPermission {
        if permission == .notDetermined { _ = await AVCaptureDevice.requestAccess(for: .video) }
        refreshPermission()
        reconcile()
        return permission
    }

    /// Opens this app's page in iOS Settings (used when permission is denied).
    func openSystemSettings() {
        guard let url = URL(string: UIApplication.openSettingsURLString) else { return }
        UIApplication.shared.open(url)
    }

    /// Whether the session should be running right now.
    var shouldRun: Bool {
        !Self.isTestHost && config.mode != .off && foreground && permission == .authorized && (forceRun || visionBlocker() == nil)
    }

    /// Restarts the session after a runtime error: 1 s, 2 s, 4 s, 8 s, 8 s, then gives up (until a setting, the scene or
    /// the permission changes, or a start succeeds and resets the count).
    private func restartAfterError() {
        guard restartAttempts < 5 else { logger.error("[camera] giving up after \(restartAttempts) restarts"); return }
        let delay = min(8.0, pow(2.0, Double(restartAttempts)))
        restartAttempts += 1
        logger.info("[camera] restart attempt=\(restartAttempts) in \(delay)s")
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1e9))
            self?.reconcile(force: true)
        }
    }

    /// Re-evaluates whether the camera should run (call when `visionBlocker` changes).
    func reevaluate() { reconcile() }

    private func reconcile(force: Bool = false) {
        let want = shouldRun
        guard force || want != runningWanted || (want && engineHasDifferentPosition) else { return }
        runningWanted = want
        appliedPosition = config.position
        let pos: AVCaptureDevice.Position = config.position == .front ? .front : .back
        logger.info("[camera] \(want ? "start" : "stop") position=\(config.position.rawValue) mode=\(config.mode.rawValue) foreground=\(foreground) permission=\(permission.rawValue)")
        engine.apply(run: want, position: pos) { [weak self] err in
            Task { @MainActor in
                guard let self else { return }
                self.lastError = err
                if let err { logger.error("[camera] \(err)") }
                self.isRunning = self.engine.session.isRunning
            }
        }
    }

    private var appliedPosition: CameraPosition?
    private var engineHasDifferentPosition: Bool { appliedPosition != config.position }

    /// Waits until the session matches what the settings ask for (running when wanted, stopped otherwise), up to `timeoutMs`.
    func waitUntilSettled(timeoutMs: Int = 6000) async -> Bool {
        let deadline = ProcessInfo.processInfo.systemUptime + Double(timeoutMs) / 1000
        while ProcessInfo.processInfo.systemUptime < deadline {
            if isRunning == shouldRun || (shouldRun && lastError != nil) { break }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        if shouldRun { try? await Task.sleep(nanoseconds: 100_000_000) }
        return isRunning == shouldRun
    }

    // MARK: Frames

    /// Clockwise degrees that turn a native (landscape-right) sensor buffer upright for `orientation`.
    static func rotationAngle(for orientation: UIInterfaceOrientation) -> Int {
        switch orientation {
        case .portrait: return 90
        case .portraitUpsideDown: return 270
        case .landscapeLeft: return 180
        default: return 0
        }
    }

    private var interfaceOrientation: UIInterfaceOrientation {
        (UIApplication.shared.connectedScenes.first { $0 is UIWindowScene } as? UIWindowScene)?.interfaceOrientation ?? .portrait
    }

    /// The newest FIXTURE frame (DEBUG sources set by the harness); nil from the sensor. The real sensor is read by
    /// `newestFrameOffMain` only, so no caller can convert a sensor frame on the main actor.
    func newestFixtureFrame(maxSide: Int) -> VisionImage? {
        #if DEBUG
        if let f = fixture, let img = f.frame(maxSide: maxSide) { note(img); return img }
        #endif
        return nil
    }

    /// The newest frame, upright for the current interface orientation (portrait or landscape) and downscaled so its longest side
    /// is at most `maxSide` (`VisionImageSize.request` 512 for a capture, `.frame` 256 for video). Each call returns a new
    /// `VisionImage` (new id); nil while no frame has arrived (camera off, starting or denied). Converted OFF the main actor (the vImage scale, rotate and RGB pack of a 256-512 px frame is real work: it never
    /// runs on the UI thread). Only the orientation is read on main; the finished `VisionImage` comes back to the caller.
    /// The look tool and the continuous delivery use this one.
    func newestFrameOffMain(maxSide: Int) async -> VisionImage? { await newestFrameAndSequence(maxSide: maxSide)?.image }

    /// The converted frame with the sensor sequence it came from.
    func newestFrameAndSequence(maxSide: Int) async -> (image: VisionImage, sequence: Int)? {
        guard let frame = capturedFrame(maxSide: maxSide), let img = await frame.convert() else { return nil }
        return (img, frame.sequence)
    }

    /// A reference to the newest frame; its conversion runs only when `convert` is called.
    /// `delivery`: the continuous delivery's call; a per-frame fixture source moves to its next image only there.
    func capturedFrame(maxSide: Int, delivery: Bool = false) -> CapturedFrame? {
        #if DEBUG
        if let f = fixture {
            let seq = engine.slot.currentSequence
            let index = f.perFrame ? f.index(advancing: delivery) : nil
            return CapturedFrame(sequence: seq) { [weak self] in
                guard let img = await Task.detached(priority: .userInitiated, operation: { f.frame(maxSide: maxSide, index: index) }).value else { return nil }
                self?.note(img); return img
            }
        }
        #endif
        guard let latest = engine.slot.latest() else { return nil }
        let rotation = Self.rotationAngle(for: interfaceOrientation)
        let conv = converter
        let box = PixelBufferBox(latest.buffer)
        return CapturedFrame(sequence: latest.sequence) { [weak self] in
            let img = await Task.detached(priority: .userInitiated) {
                conv.convert(box.buffer, maxSide: maxSide, rotation: rotation, capturedAt: latest.stamp)
            }.value
            if let img { self?.note(img) }
            return img
        }
    }

    private func note(_ img: VisionImage) { lastFrameSize = (img.width, img.height); framesProduced += 1 }

    /// Delivers a converted frame to `onFrame` every `intervalMs` (frames the sensor has not refreshed since the last
    /// delivery are skipped). Replaces a running delivery. Does not start the camera: the mode does.
    func startFrames(intervalMs: Int, maxSide: Int) {
        stopFrames()
        engine.setFrameRate(min(30, max(CaptureEngine.continuousMinFPS, 1000 / max(1, intervalMs))))
        let interval = UInt64(max(10, intervalMs)) * 1_000_000
        deliveredSequence = engine.slot.currentSequence
        frameTask = Task { @MainActor [weak self] in
            var next = DispatchTime.now().uptimeNanoseconds + interval
            while !Task.isCancelled {
                let now = DispatchTime.now().uptimeNanoseconds
                if next > now { try? await Task.sleep(nanoseconds: next - now) }
                if Task.isCancelled { return }
                next += interval
                if next < DispatchTime.now().uptimeNanoseconds { next = DispatchTime.now().uptimeNanoseconds + interval }
                guard let self else { return }
                #if DEBUG
                let fromFixture = self.fixture != nil
                #else
                let fromFixture = false
                #endif
                guard self.wantsFrame() else { continue }
                guard fromFixture || self.engine.slot.currentSequence != self.deliveredSequence,
                      let frame = self.capturedFrame(maxSide: maxSide, delivery: true) else { continue }
                self.deliveredSequence = frame.sequence
                self.onFrame?(frame)
            }
        }
        logger.info("[camera] frames start intervalMs=\(intervalMs) maxSide=\(maxSide)")
    }

    func stopFrames() {
        guard frameTask != nil else { return }
        frameTask?.cancel(); frameTask = nil
        engine.setFrameRate(CaptureEngine.onRequestFPS)
        logger.info("[camera] frames stop")
    }

    var isDeliveringFrames: Bool { frameTask != nil }

    // MARK: Debug fixture source

    #if DEBUG
    /// The deliveries a per-frame fixture has made.
    final class FixtureCounter: @unchecked Sendable {
        private let lock = NSLock()
        private var n = 0
        /// The count before this delivery, which it then adds to.
        func advance() -> Int { lock.lock(); defer { lock.unlock() }; defer { n += 1 }; return n }
        /// The last delivery's number (0 before the first).
        var latest: Int { lock.lock(); defer { lock.unlock() }; return max(0, n - 1) }
    }

    private struct Fixture {
        let names: [String]
        let images: [CGImage]
        let cycleMs: Int
        /// One image per delivery, in order, instead of by time.
        var perFrame = false
        let counter = FixtureCounter()
        let started = ProcessInfo.processInfo.systemUptime

        /// The image number for a call: the next one on a delivery, the last delivered one otherwise.
        func index(advancing: Bool) -> Int { advancing ? counter.advance() : counter.latest }

        /// `index`: the delivery number of a per-frame source; nil picks by time.
        func frame(maxSide: Int, index: Int? = nil) -> VisionImage? {
            guard !images.isEmpty else { return nil }
            let i = index.map { $0 % images.count } ?? (cycleMs > 0 ? Int((ProcessInfo.processInfo.systemUptime - started) * 1000) / cycleMs % images.count : 0)
            return VisionImage(cgImage: images[i], maxSide: maxSide)
        }
    }

    /// Frames come from image files instead of the sensor (content checks). Empty restores the sensor. Relative paths
    /// resolve in `Documents/harness/vision/`. With several files they cycle every `cycleMs` (0 = the first only), or with `perFrame` one image per delivered frame.
    func useFixtureFrames(_ urls: [URL], cycleMs: Int, perFrame: Bool = false) throws {
        guard !urls.isEmpty else { fixture = nil; logger.info("[camera] source=sensor"); return }
        var images: [CGImage] = []
        for u in urls {
            guard let src = CGImageSourceCreateWithURL(u as CFURL, nil), let img = CGImageSourceCreateImageAtIndex(src, 0, nil) else {
                throw HarnessError("cannot read image \(u.lastPathComponent)")
            }
            images.append(img)
        }
        fixture = Fixture(names: urls.map(\.lastPathComponent), images: images, cycleMs: cycleMs, perFrame: perFrame)
        logger.info("[camera] source=files files=\(urls.map(\.lastPathComponent).joined(separator: ",")) cycleMs=\(cycleMs) perFrame=\(perFrame)")
    }

    var fixtureNames: [String]? { fixture?.names }
    #endif
}
