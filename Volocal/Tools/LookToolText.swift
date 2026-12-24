import Foundation

/// The wording the model decides `look` with (shared by `LookTool` and the remote tests). Short and concrete beat
/// long lists of cases: tuned on a calibration set and accepted on a held-out set (V04c).
enum LookToolText {
    static let description = "Take a picture with the phone camera and look at what is in front of it."
    /// Said to a server model (its prompt begins with "begin every reply with a mood tag", which otherwise wins over calling
    /// the tool): what needs a look, and that the call comes first. The local model decides from its own first-token scores.
    static let remoteLead = "If the user asks about anything in front of you or that you would have to see (\"what do you see\", \"what color is this\", \"what am I holding\", \"look at this\"), you cannot know without looking: call look first, with no text before it. For everything else, reply normally."
    /// The wording the on-device model decides with (tuned on the calibration set, accepted on the held-out set by `validation/v04.sh`;
    /// the remote server keeps the short wording above, which a longer one made miss on that path).
    static let localDescription = "Look through the phone camera at what is in front of the user right now, and read any text there. Call it when the user asks what you see, asks you to look at, read aloud, describe or identify something, or asks about something they hold, show or point at. Do not call it for facts, searches, or sayings like see you later."
    /// The note in the result that carries the picture (the system prompt has no camera line).
    static let resultNote = "Here is the picture the camera just took. Answer the user from it; the picture is the result, so do not call the tool again."
}
