import XCTest
@testable import Volocal

/// X05: the per-architecture golden renders of `validation/x05.sh`, checked against the REAL chat templates of the
/// four architectures (read from the GGUF headers, `Resources/x05-templates.json`) through the app's Jinja path,
/// so the goldens the device matrix compares against are known to be what the renderer produces.
// target: sim (no model, audio, thermal, lock or performance dependency)
final class X05MatrixTests: XCTestCase {
    private struct Golden: Decodable { let bos: String; let prompt: String }
    private struct Fixture: Decodable { let chatTemplate: String; let bosToken: String?; let eosToken: String? }

    private func goldens() throws -> [String: Golden] {
        // The golden is bundled into the test bundle (validation/golden/x05-render.json): a source path only exists on the Mac.
        let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "x05-render", withExtension: "json"))
        let data = try Data(contentsOf: url)
        struct Doc: Decodable { let archs: [String: Golden] }
        return try JSONDecoder().decode(Doc.self, from: data).archs
    }

    private func template(_ arch: String) throws -> ChatTemplate {
        let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "x05-templates", withExtension: "json"))
        let all = try JSONDecoder().decode([String: Fixture].self, from: Data(contentsOf: url).strippingComment())
        let f = try XCTUnwrap(all[arch])
        let meta = GGUFMetadata(name: arch, arch: arch, nParams: 1, sizeBytes: 1, nCtxTrain: 4096, chatTemplate: f.chatTemplate,
                                bosToken: f.bosToken, eosToken: f.eosToken, recommendedSampling: [:], tensorCount: 0, version: 3)
        return try XCTUnwrap(GGUFTemplateRenderer.makeTemplate(meta: meta, engine: .jinja))
    }

    private func normalise(_ s: String, bos: String) -> String {
        var s = s.replacingOccurrences(of: #"Today Date: \d{1,2} \w{3} \d{4}"#, with: "Today Date: {DATE}", options: .regularExpression)
        if !bos.isEmpty, s.hasPrefix(bos) { s.removeFirst(bos.count) }
        return s
    }

    func testEveryArchitectureRendersItsGolden() throws {
        for (arch, g) in try goldens() {
            let t = try template(arch)
            let out = t.render(GGUFTemplateRenderer.sampleConversation, addGenerationPrompt: true, thinking: .off)
            XCTAssertEqual(normalise(out, bos: g.bos), g.prompt, arch)
        }
    }

    /// R3-21: continuing a final assistant message with the mood prefill yields the generation prompt plus the prefill and
    /// nothing after it, on every architecture's template.
    func testMoodPrefillContinuesTheGenerationPromptOnEveryArchitecture() throws {
        for (arch, g) in try goldens() {
            let t = try template(arch)
            let user: [ChatMessage] = [.init(role: .user, content: "U1")]
            let base = normalise(t.render(user, addGenerationPrompt: true, thinking: .off), bos: g.bos)
            let cont = normalise(t.render(user + [.init(role: .assistant, content: "<mood:happy>")], addGenerationPrompt: false, thinking: .off, continueFinalAssistant: true), bos: g.bos)
            XCTAssertEqual(cont, base + "<mood:happy>", arch)
        }
    }
}

private extension Data {
    /// The fixture file carries a `_comment` string next to the arch objects; drop it so it decodes as [String: Fixture].
    func strippingComment() throws -> Data {
        var o = try XCTUnwrap(JSONSerialization.jsonObject(with: self) as? [String: Any])
        o["_comment"] = nil
        return try JSONSerialization.data(withJSONObject: o)
    }
}
