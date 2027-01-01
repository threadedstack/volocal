import AVFoundation
import SoundAnalysis

private let logger = VLog.logger("perception")

/// What the microphone hears besides the words, in words (spec section K, sense `sound`): `dishes, voices`, `doorbell`, `silence`. The
/// classifier is Apple's built-in sound classifier (version 1, 303 classes) run on the same microphone audio the recogniser reads.
/// It has no television or radio class (the scene never says `TV`), and it cannot count voices: its `chatter` and `crowd` classes are the
/// several voices a scene can name.
enum SoundScene {
    /// The classifier labels that matter to a companion and the words they are reported as. Everything else the classifier knows (a car passing,
    /// wind) is not reported.
    static let words: [String: String] = [
        "speech": "voices", "chatter": "several voices", "crowd": "several voices", "whispering": "whispering",
        "door_bell": "doorbell", "knock": "knock", "door_slam": "door slam",
        "dog": "dog", "dog_bark": "dog", "dog_howl": "dog", "dog_bow_wow": "dog", "dog_growl": "dog", "dog_whimper": "dog",
        "baby_crying": "baby crying", "crying_sobbing": "crying", "baby_laughter": "baby laughing",
        "laughter": "laughter", "belly_laugh": "laughter", "cough": "cough", "sneeze": "sneeze", "snoring": "snoring",
        "clapping": "clapping", "cheering": "cheering", "singing": "singing", "music": "music",
        "water_tap_faucet": "running water", "water": "running water", "liquid_pouring": "pouring",
        "dishes_pots_pans": "dishes", "frying_food": "frying", "microwave_oven": "microwave", "vacuum_cleaner": "vacuum",
        "toilet_flush": "toilet flush", "typing": "typing", "typing_computer_keyboard": "typing",
        "alarm_clock": "alarm", "telephone_bell_ringing": "phone ringing", "ringtone": "phone ringing", "telephone": "phone ringing",
        "siren": "siren", "police_siren": "siren", "ambulance_siren": "siren", "fire_engine_siren": "siren", "civil_defense_siren": "siren",
        "car_horn": "car horn",
    ]
    static let silence = "silence"
    /// What the window is when it holds sound the classifier is sure of but none that is reported (a fan, wind, traffic).
    static let nothingNotable = "nothing notable"
    /// A label counts when the classifier is at least this sure of it in a window.
    static let confidence = 0.5
    /// The most things one reading names.
    static let maxWords = 3

    /// One window's classification as the reading: the reported words, most sure first, or `silence` when silence is what the window is.
    /// `nothing notable` when it holds nothing that is reported.
    static func text(_ classes: [(label: String, confidence: Double)]) -> String {
        let sure = classes.filter { $0.confidence >= confidence }.sorted { $0.confidence > $1.confidence }
        var out: [String] = []
        for c in sure {
            guard let w = words[c.label], !out.contains(w) else { continue }
            out.append(w)
            if out.count == maxWords { break }
        }
        if !out.isEmpty { return out.joined(separator: ", ") }
        return sure.contains { $0.label == silence } ? silence : nothingNotable
    }
}

/// A scene is written once it has held for two windows in a row, so one odd window does not rewrite the reading.
struct SoundSceneSmoother: Equatable, Sendable {
    private(set) var candidate: String?
    private(set) var written: String?
    /// The text to write now, or nil.
    mutating func feed(_ text: String?) -> String? {
        guard let text else { candidate = nil; return nil }
        if text == candidate, text != written { written = text; return text }
        candidate = text
        return nil
    }
}

/// Runs the classifier on microphone buffers. `analyze` may be called from any thread; results come back on the main actor.
final class SoundSceneAnalyzer: NSObject, SNResultsObserving, @unchecked Sendable {
    private let queue = DispatchQueue(label: "volocal.soundscene")
    private var analyzer: SNAudioStreamAnalyzer?
    private var format: AVAudioFormat?
    private var framePosition: AVAudioFramePosition = 0
    private var smoother = SoundSceneSmoother()
    private let lock = NSLock()
    private let onScene: @Sendable (String) -> Void

    init(onScene: @escaping @Sendable (String) -> Void) { self.onScene = onScene }

    func analyze(_ pooled: AVAudioPCMBuffer) {
        // The recogniser's buffer is recycled when it has been read: the analysis works on its own copy.
        guard let buffer = AVAudioPCMBuffer(pcmFormat: pooled.format, frameCapacity: pooled.frameLength) else { return }
        buffer.frameLength = pooled.frameLength
        let src = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: pooled.audioBufferList))
        let dst = UnsafeMutableAudioBufferListPointer(buffer.mutableAudioBufferList)
        for i in 0..<min(src.count, dst.count) {
            guard let s = src[i].mData, let d = dst[i].mData else { continue }
            memcpy(d, s, Int(min(src[i].mDataByteSize, dst[i].mDataByteSize)))
        }
        queue.async { [self] in
            if analyzer == nil || format != buffer.format { rebuild(buffer.format) }
            analyzer?.analyze(buffer, atAudioFramePosition: framePosition)
            framePosition += AVAudioFramePosition(buffer.frameLength)
        }
    }
    func stop() {
        queue.async { [self] in
            analyzer?.removeAllRequests(); analyzer = nil; format = nil; framePosition = 0
            lock.lock(); smoother = SoundSceneSmoother(); lock.unlock()
        }
    }

    private func rebuild(_ f: AVAudioFormat) {
        analyzer?.removeAllRequests()
        let a = SNAudioStreamAnalyzer(format: f)
        do {
            let request = try SNClassifySoundRequest(classifierIdentifier: .version1)
            try a.add(request, withObserver: self)
            analyzer = a; format = f; framePosition = 0
        } catch {
            logger.error("[perception] sound classifier failed: \(error.localizedDescription)")
            analyzer = nil
        }
    }

    func request(_ request: SNRequest, didProduce result: SNResult) {
        guard let r = result as? SNClassificationResult else { return }
        let classes = r.classifications.map { (label: $0.identifier, confidence: $0.confidence) }
        lock.lock(); let text = smoother.feed(SoundScene.text(classes)); lock.unlock()
        if let text { onScene(text) }
    }
    func request(_ request: SNRequest, didFailWithError error: Error) { logger.error("[perception] sound analysis failed: \(error.localizedDescription)") }
}

/// Where the recogniser's audio is also given to the sound classifier: set while perception mode runs, nil otherwise.
final class SenseAudioTap: @unchecked Sendable {
    static let shared = SenseAudioTap()
    private let lock = NSLock()
    private var analyzer: SoundSceneAnalyzer?
    func set(_ a: SoundSceneAnalyzer?) { lock.lock(); let old = analyzer; analyzer = a; lock.unlock(); old?.stop() }
    func feed(_ buffer: AVAudioPCMBuffer) { lock.lock(); let a = analyzer; lock.unlock(); a?.analyze(buffer) }
    var isOn: Bool { lock.lock(); defer { lock.unlock() }; return analyzer != nil }
}
