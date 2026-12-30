import Foundation
import Network

private let logger = VLog.logger("voice")

/// The Voice tab's brain (S05): which voices are on disk, downloads on request, select, preview, and the live
/// speed / end-of-utterance settings. The view and the harness (`set_voice`, `set_eou`) both go through here, so the
/// harness drives the same code the taps run.
@MainActor
final class VoiceController: ObservableObject {
    static let shared = VoiceController()

    private(set) weak var tts: TTSManager?
    private(set) weak var stt: STTManager?

    /// Voices whose file is on disk (refreshed after every download/removal).
    /// Which voices are on disk (a test seam: the unit tests inject a fixed list).
    var onDiskProvider: () -> [String] = { VoiceLibrary.onDisk() }
    @Published private(set) var onDisk: [String] = VoiceLibrary.onDisk()
    @Published private(set) var downloading: Set<String> = []
    @Published private(set) var previewing: String?
    /// The voice synthesis actually uses (differs from the persisted choice only when that file is missing).
    @Published private(set) var effective = SettingsStore.shared.voice.voiceName
    @Published var message: String?
    /// Network reachability (passive path monitor: sends no packets); offline voices that are not on disk are disabled.
    @Published private(set) var online = true

    static let sample = "Hello, this is how I sound."
    private var monitor: NWPathMonitor?

    func attach(tts: TTSManager, stt: STTManager) {
        self.tts = tts
        self.stt = stt
        refresh()
    }

    func startMonitoring() {
        guard monitor == nil else { return }
        let m = NWPathMonitor()
        m.pathUpdateHandler = { [weak self] path in
            let ok = path.status == .satisfied
            Task { @MainActor in self?.online = ok }
        }
        m.start(queue: DispatchQueue(label: "voice.path"))
        monitor = m
    }

    func refresh() {
        onDisk = onDiskProvider()
        effective = tts?.selectedVoice ?? VoiceLibrary.effective(persisted: SettingsStore.shared.voice.voiceName, onDisk: onDisk)
    }

    func disabledReason(for voice: String) -> String? {
        VoiceLibrary.disabledReason(voice: voice, onDisk: onDisk.contains(voice), online: online)
    }

    /// Selects `voice` (persisted + live). Unknown names and not-downloaded voices throw without any network use
    /// unless `download` is true.
    func select(_ voice: String, download: Bool = false) async throws {
        guard let tts else { throw HarnessableError("speech is not loaded yet") }
        if download && !onDisk.contains(voice) { downloading.insert(voice) }
        defer { downloading.remove(voice); refresh() }
        try await tts.selectVoice(voice, download: download)
        try SettingsStore.shared.set(key: "voice.voiceName", value: voice)
        message = nil
    }

    func download(_ voice: String) async {
        do { try await select(voice, download: true) } catch {
            message = "\(voice): \(error.localizedDescription)"
            logger.error("[voice] download \(voice) failed: \(error.localizedDescription)")
        }
    }

    func choose(_ voice: String) async {
        do { try await select(voice) } catch { message = "\(voice): \(error.localizedDescription)" }
    }

    /// Speaks the sample in `voice` without changing the selection.
    func preview(_ voice: String) async {
        guard let tts else { message = "Speech is not loaded yet"; return }
        guard onDisk.contains(voice) else { message = "\(voice) is not downloaded"; return }
        previewing = voice
        defer { previewing = nil }
        do { try await tts.ensureLoaded(voice) } catch { message = "\(voice): \(error.localizedDescription)"; return }
        logger.info("[voice] preview \(voice)")
        tts.sharedAudio?.beginReply()
        await tts.speak(Self.sample, voice: voice)
    }

    func setSpeed(_ v: Double) { try? SettingsStore.shared.set(key: "voice.speed", value: v) }
    func setCompanionEffect(_ on: Bool) { try? SettingsStore.shared.set(key: "voice.companionEffect", value: on) }
    func setBreathing(_ on: Bool) { try? SettingsStore.shared.set(key: "voice.breathing", value: on) }
    func setEou(_ ms: Int) { try? SettingsStore.shared.set(key: "voice.eouDebounceMs", value: ms) }
}

struct HarnessableError: LocalizedError {
    let errorDescription: String?
    init(_ s: String) { errorDescription = s }
}
