import Foundation

/// The wording the model decides `look` with (shared by `LookTool` and the remote tests). Short and concrete beat
/// long lists of cases: tuned on a calibration set and accepted on a held-out set (V04c).
enum LookToolText {
    static let description = "Take a picture with the phone camera and look at what is in front of it."
    /// The line of the system prompt that goes with it.
    static let systemLine = "You are a friendly voice companion on a phone with a camera. Keep answers short. Facts and general questions need no camera."
}
