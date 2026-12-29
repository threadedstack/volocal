import Foundation

private let logger = VLog.logger("tool")

/// `look`: takes one picture with the camera and returns it as the result image (not `final`: the model may call another tool, such as `knowledge_search`, about what it saw before it speaks).
final class LookTool: Tool {
    let name = "look"
    let description = LookToolText.description
    let localDescription: String? = LookToolText.localDescription
    /// Camera mode `onRequest` and the active path can see (set by the pipeline).
    @MainActor var enabledProvider: () -> Bool = { false }
    @MainActor var enabled: Bool { enabledProvider() }
    let final = false

    func run(_ call: ToolCall, context: ToolContext) async -> ToolResult {
        guard let (img, source) = await context.capture(VisionImageSize.request) else {
            logger.warning("[tool] look: no frame (camera not running)")
            return ToolResult(callID: call.id, name: name, kind: .error, text: "the camera has no picture right now", final: false)
        }
        logger.info("[tool] look source=\(source) image=\(img.id.uuidString) size=\(img.width)x\(img.height)")
        return ToolResult(callID: call.id, name: name, kind: .ok, text: LookToolText.resultNote, images: [img], final: false)
    }
}
