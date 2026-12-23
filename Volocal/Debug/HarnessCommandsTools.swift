#if DEBUG
import Foundation

/// DEBUG-only tools for the harness and tests (spec 4I). Each is offered to the model only while switched on
/// (`tool_debug`):
/// - `echo_args` returns exactly the arguments it was given (string, int, number, bool, array, object and the body);
/// - `slow_echo` sleeps past its timeout (so a call ends `timeout`);
/// - `par_a` / `par_b` sleep 1 s each (two calls of one step finish in about 1 s, not 2).
final class DebugTool: Tool {
    let name: String
    let description: String
    let schema: ToolSchema
    let timeout: TimeInterval
    let concurrencyGroup: String?
    let final: Bool
    private let delay: TimeInterval
    private let echoes: Bool
    @MainActor var on = false
    @MainActor var enabled: Bool { on }
    init(name: String, description: String, schema: ToolSchema = .none, delay: TimeInterval = 0, timeout: TimeInterval = 10,
         group: String? = nil, final: Bool = false, echoes: Bool = false) {
        self.name = name; self.description = description; self.schema = schema; self.delay = delay; self.timeout = timeout
        self.concurrencyGroup = group; self.final = final; self.echoes = echoes
    }

    func run(_ call: ToolCall, context: ToolContext) async -> ToolResult {
        if delay > 0 { try? await Task.sleep(for: .seconds(delay)) }
        if Task.isCancelled { return ToolResult(callID: call.id, name: name, kind: .cancelled, text: "cancelled") }
        let text = echoes ? (call.args.map { "\($0.key)=\($0.value.text)" } + ["body=\(call.body ?? "")"]).joined(separator: "|") : "\(name) done"
        return ToolResult(callID: call.id, name: name, kind: .ok, text: text, final: final)
    }

    static let echoSchema = ToolSchema(fields: [
        ToolField(name: "text", kind: .string, help: "text to repeat"), ToolField(name: "count", kind: .int, help: "an integer"),
        ToolField(name: "ratio", kind: .number, help: "a number"), ToolField(name: "flag", kind: .bool, help: "a boolean"),
        ToolField(name: "list", kind: .array(.string), help: "strings"),
        ToolField(name: "obj", kind: .object([ToolField(name: "a", kind: .int)]), help: "an object")], bodyHelp: "code to repeat")
}

@MainActor
enum HarnessCommandsTools {
    static func state(_ pipeline: VoicePipeline) -> [String: Any] {
        func json(_ r: ToolResult) -> [String: Any] {
            ["callID": r.callID, "name": r.name, "kind": r.kind.rawValue, "text": r.text ?? NSNull(), "images": r.images.count, "final": r.final]
        }
        return ["enabled": pipeline.toolRegistry.enabled.map(\.name), "registered": pipeline.toolRegistry.tools.map(\.name),
                "lookActive": pipeline.vision.isLookActive, "blocker": pipeline.vision.currentGate.blocker ?? NSNull(),
                "toolTurns": pipeline.toolTurns, "steps": pipeline.toolLoop.stepsRun, "calls": pipeline.toolLoop.callsRun,
                "lastSteps": pipeline.toolSteps.map { ["calls": $0.calls.map(\.name), "results": $0.results.map(json)] as [String: Any] },
                "history": pipeline.conversationHistory.map { m -> [String: Any] in
                    ["role": "\(m.role)", "text": m.text, "calls": m.toolCalls.map(\.name), "result": m.toolResult.map(json) ?? NSNull()] }]
    }

    static func install(pipeline: VoicePipeline) {
        let h = Harness.shared
        let tools = [
            DebugTool(name: "echo_args", description: "repeat back the given arguments exactly (a test tool)", schema: DebugTool.echoSchema, final: true, echoes: true),
            DebugTool(name: "slow_echo", description: "wait a long time and answer (a test tool)", delay: 30, timeout: 1.5),
            DebugTool(name: "par_a", description: "wait one second and answer (a test tool)", delay: 1),
            DebugTool(name: "par_b", description: "wait one second and answer (a test tool)", delay: 1)]
        for t in tools { pipeline.toolRegistry.register(t) }
        pipeline.toolRegistry.register(pipeline.lookTool)

        h.register("tool_state") { _ in state(pipeline) }
        h.registerState("tools") { state(pipeline) }

        // tool_debug {echo?, slow?, par?, look?: Bool}: switches the debug tools on or off (`look` forces it offered, off restores the gate).
        h.register("tool_debug") { args in
            for (arg, names) in [("echo", ["echo_args"]), ("slow", ["slow_echo"]), ("par", ["par_a", "par_b"])] {
                if let v = args[arg] as? Bool { for n in names { (pipeline.toolRegistry.tool(named: n) as? DebugTool)?.on = v } }
            }
            if let v = args["look"] as? Bool {
                pipeline.lookAvailable = v ? { true } : { [weak pipeline] in pipeline?.vision.isLookActive ?? false }
            }
            return state(pipeline)
        }
    }
}
#endif
