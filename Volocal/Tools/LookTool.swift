import Foundation

private let logger = VLog.logger("tool")

/// `look`: takes one picture with the camera and returns it as the result image (`final`: the spoken reply follows).
final class LookTool: Tool {
    let name = "look"
    let description = "See through the camera. Use it when the user asks you to look at, see, read or identify something in front of them, or asks what they are holding or showing you."
    /// Camera mode `onRequest` and the active path can see (set by the pipeline).
    @MainActor var enabledProvider: () -> Bool = { false }
    @MainActor var enabled: Bool { enabledProvider() }
    let timeout: TimeInterval = 5
    let final = true

    func run(_ call: ToolCall, context: ToolContext) async -> ToolResult {
        guard let (img, source) = await context.capture(VisionImageSize.request) else {
            logger.warning("[tool] look: no frame (camera not running)")
            return ToolResult(callID: call.id, name: name, kind: .error, text: "the camera has no picture right now", final: true)
        }
        logger.info("[tool] look source=\(source) image=\(img.id.uuidString) size=\(img.width)x\(img.height)")
        return ToolResult(callID: call.id, name: name, kind: .ok, text: "Camera image taken just now when you looked.", images: [img], final: true)
    }
}
