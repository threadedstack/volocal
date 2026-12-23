import Foundation

/// The wording the model decides `look` with (shared by `LookTool` and the remote tests). Short and concrete beat
/// long lists of cases: tuned on a calibration set and accepted on a held-out set (V04c).
enum LookToolText {
    static let description = "Take a picture with the phone camera and look at what is in front of it."
    /// The note in the result that carries the picture (the system prompt has no camera line).
    static let resultNote = "Camera image taken just now when you looked."
}
