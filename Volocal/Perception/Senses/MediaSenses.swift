import Foundation
import Intents
import MediaPlayer
import Photos

private let logger = VLog.logger("perception")

/// `focus`: whether a Focus (Do Not Disturb and the rest) is on (Intents' focus status).
@MainActor
final class FocusSense: PerceptionSense {
    let word = "focus"
    private(set) var access = SenseAccess()
    private var write: (@MainActor (String) -> Void)?

    func requestAccess() async {
        let center = INFocusStatusCenter.default
        let before = center.authorizationStatus.rawValue
        if center.authorizationStatus == .notDetermined {
            await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in center.requestAuthorization { _ in c.resume() } }
        }
        switch center.authorizationStatus {
        case .authorized: access = .granted
        case .denied: access = .denied("Focus status access is off for Volocal")
        case .restricted: access = .denied("Focus status access is restricted")
        default: access = SenseAccess()
        }
        access.detail = "status before the request \(before), after \(center.authorizationStatus.rawValue)"
    }
    func start(write: @escaping @MainActor (String) -> Void) { self.write = write; refresh() }
    func stop() { write = nil }
    /// There is no change notification for it.
    func refresh() {
        guard access.state == .granted, let on = INFocusStatusCenter.default.focusStatus.isFocused else { return }
        write?(SenseWording.focus(on: on))
    }
}

/// `playing`: what the phone's Music player plays (MediaPlayer). Other apps' playback is not visible to an app.
@MainActor
final class PlayingSense: PerceptionSense {
    let word = "playing"
    private(set) var access = SenseAccess()
    private var write: (@MainActor (String) -> Void)?
    private var observers: [NSObjectProtocol] = []

    func requestAccess() async {
        if MPMediaLibrary.authorizationStatus() == .notDetermined {
            await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in MPMediaLibrary.requestAuthorization { _ in c.resume() } }
        }
        switch MPMediaLibrary.authorizationStatus() {
        case .authorized: access = .granted
        case .denied: access = .denied("media access is off for Volocal")
        case .restricted: access = .denied("media access is restricted")
        default: access = SenseAccess()
        }
    }
    func start(write: @escaping @MainActor (String) -> Void) {
        self.write = write
        guard access.state == .granted else { return }
        let player = MPMusicPlayerController.systemMusicPlayer
        player.beginGeneratingPlaybackNotifications()
        for n in [Notification.Name.MPMusicPlayerControllerNowPlayingItemDidChange, .MPMusicPlayerControllerPlaybackStateDidChange] {
            observers.append(NotificationCenter.default.addObserver(forName: n, object: player, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.publish() }
            })
        }
        publish()
    }
    func stop() {
        guard !observers.isEmpty else { write = nil; return }
        observers.forEach { NotificationCenter.default.removeObserver($0) }
        observers = []; write = nil
        MPMusicPlayerController.systemMusicPlayer.endGeneratingPlaybackNotifications()
    }
    private func publish() {
        let p = MPMusicPlayerController.systemMusicPlayer
        let playing = p.playbackState == .playing
        let item = p.nowPlayingItem
        write?(SenseWording.playing(title: item?.title, artist: item?.artist, paused: !playing && item != nil))
    }
}

/// `photos`: a new photo in the library (PhotoKit).
@MainActor
final class PhotosSense: NSObject, PerceptionSense, PHPhotoLibraryChangeObserver {
    let word = "photos"
    private(set) var access = SenseAccess()
    private var write: (@MainActor (String) -> Void)?
    private var lastTaken: Date?
    private var known: Date?

    func requestAccess() async {
        var s = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        if s == .notDetermined { s = await PHPhotoLibrary.requestAuthorization(for: .readWrite) }
        switch s {
        case .authorized, .limited: access = .granted
        case .denied: access = .denied("photo access is off for Volocal")
        case .restricted: access = .denied("photo access is restricted")
        default: access = SenseAccess()
        }
    }
    func start(write: @escaping @MainActor (String) -> Void) {
        self.write = write
        guard access.state == .granted else { return }
        known = newestDate()
        lastTaken = known
        PHPhotoLibrary.shared().register(self)
        publish()
    }
    func stop() { PHPhotoLibrary.shared().unregisterChangeObserver(self); write = nil }
    /// The reading goes from `just taken` to the time as the minutes pass.
    func refresh() { publish() }

    nonisolated func photoLibraryDidChange(_ changeInstance: PHChange) {
        Task { @MainActor in
            guard let d = self.newestDate(), d > (self.known ?? .distantPast) else { return }
            self.known = d
            self.lastTaken = d
            self.publish()
        }
    }
    private func newestDate() -> Date? {
        let o = PHFetchOptions()
        o.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
        o.fetchLimit = 1
        return PHAsset.fetchAssets(with: .image, options: o).firstObject?.creationDate
    }
    private func publish() { write?(SenseWording.photos(lastTaken: lastTaken, now: Date())) }
}
