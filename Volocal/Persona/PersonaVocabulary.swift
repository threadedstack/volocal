import Foundation

/// The endearments the default persona's platonic rule rules out. One list, used by the unit test of the persona text and by
/// `validation/p02.sh` (which reads it from this file) against a reply to an affectionate user line.
enum PersonaVocabulary {
    static let endearments = ["sweetheart", "sweetie", "honey", "darling", "babe", "baby", "beloved", "my love", "my dear", "love you"]

    /// The endearments found in `text` as whole words or phrases, case-insensitive.
    static func endearments(in text: String) -> [String] {
        endearments.filter { text.range(of: "\\b" + NSRegularExpression.escapedPattern(for: $0) + "\\b", options: [.regularExpression, .caseInsensitive]) != nil }
    }
}
