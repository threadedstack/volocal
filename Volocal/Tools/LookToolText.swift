import Foundation

/// The wording the model decides `look` with (shared by `LookTool` and the remote tests). Short and concrete beat
/// long lists of cases: tuned on a calibration set and accepted on a held-out set (V04c).
enum LookToolText {
    static let description = "Take a picture with the phone camera and look at what is in front of it."
    /// Said to a server model (its prompt begins with "begin every reply with a mood tag", which otherwise wins over calling
    /// the tool): what needs a look, and that the call comes first. The local model decides from its own first-token scores.
    static let remoteLead = "If the user asks about anything in front of you or that you would have to see (\"what do you see\", \"what color is this\", \"what am I holding\", \"look at this\"), you cannot know without looking: call look first, with no text before it. For everything else, reply normally."
    /// The note in the result that carries the picture (the system prompt has no camera line).
    static let resultNote = "Camera image taken just now when you looked."
}
