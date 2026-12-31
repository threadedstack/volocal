import XCTest
@testable import Volocal

// target: sim (pure text, no model, audio, thermal, lock or performance dependency)
final class PlatonicPersonaTests: XCTestCase {
    func testDefaultPersonaStatesThePlatonicRule() {
        let t = PromptComposer.defaultPersonaText.lowercased()
        XCTAssertTrue(t.contains("strictly platonic"))
        XCTAssertTrue(t.contains("never flirt"))
        XCTAssertTrue(t.contains("pet names"))
        XCTAssertTrue(t.contains("endearment"))
    }

    func testDefaultPersonaHasNoEndearmentVocabulary() {
        XCTAssertEqual(PersonaVocabulary.endearments(in: PromptComposer.defaultPersonaText), [])
        XCTAssertEqual(PersonaVocabulary.endearments(in: Persona.builtInDefault.systemPrompt), [])
    }

    func testTheFinderSeesEachEndearmentAsAWholeWord() {
        for w in PersonaVocabulary.endearments { XCTAssertEqual(PersonaVocabulary.endearments(in: "Well, \(w.uppercased())!"), [w]) }
        XCTAssertEqual(PersonaVocabulary.endearments(in: "I like honeybees and a good friend."), [])
    }

    func testResetOfTheBuiltInDefaultYieldsTheShippedText() {
        XCTAssertEqual(Persona.builtInDefault.originalPrompt, PromptComposer.defaultPersonaText)
    }
}
