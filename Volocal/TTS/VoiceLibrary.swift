import Foundation
import FluidAudio

/// The PocketTTS voices and which of them are on disk. A voice is one `<name>_audio_prompt.bin` in the model
/// repo's `constants_bin`. Nothing here touches the network: synthesis with a voice that is not on disk would make
/// FluidAudio download it, so every caller checks `isOnDisk` first and downloads only on an explicit request.
enum VoiceLibrary {
    static let defaultVoice = "alba"
    static let names = TTSManager.voiceNames

    /// FluidAudio's repo directory for PocketTTS (`Caches/fluidaudio/Models/<repo>`), nil if Caches is unavailable.
    static func repoDirectory() -> URL? {
        guard let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first else { return nil }
        return caches.appendingPathComponent("fluidaudio", isDirectory: true)
            .appendingPathComponent(PocketTtsConstants.defaultModelsSubdirectory, isDirectory: true)
            .appendingPathComponent(Repo.pocketTts.folderName, isDirectory: true)
    }

    static func isKnown(_ voice: String) -> Bool { names.contains(voice) }

    static func fileURL(_ voice: String, repo: URL) -> URL {
        repo.appendingPathComponent(ModelNames.PocketTTS.constantsBinDir, isDirectory: true)
            .appendingPathComponent("\(voice)_audio_prompt.bin")
    }

    static func isOnDisk(_ voice: String, repo: URL? = repoDirectory()) -> Bool {
        guard isKnown(voice), let repo else { return false }
        return FileManager.default.fileExists(atPath: fileURL(voice, repo: repo).path)
    }

    static func onDisk(repo: URL? = repoDirectory()) -> [String] { names.filter { isOnDisk($0, repo: repo) } }

    /// The voice to synthesize with: the persisted choice if its file is on disk, else the default cached voice
    /// (`alba`, always shipped with the models), else the first voice that is on disk.
    static func effective(persisted: String, onDisk: [String]) -> String {
        if onDisk.contains(persisted) { return persisted }
        if onDisk.contains(defaultVoice) { return defaultVoice }
        return onDisk.first ?? defaultVoice
    }

    /// Why a voice row cannot be used right now, nil when it can (selectable, or downloadable while online).
    static func disabledReason(voice: String, onDisk: Bool, online: Bool) -> String? {
        if onDisk { return nil }
        return online ? nil : "Offline: this voice is not downloaded"
    }
}
