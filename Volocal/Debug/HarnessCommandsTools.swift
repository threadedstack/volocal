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
    let timeout: TimeInterval?
    let concurrencyGroup: String?
    let final: Bool
    private let delay: TimeInterval
    private let echoes: Bool
    @MainActor var on = false
    @MainActor var enabled: Bool { on }
    init(name: String, description: String, schema: ToolSchema = .none, delay: TimeInterval = 0, timeout: TimeInterval? = nil,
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
                "format": pipeline.llmManager.local.isModelLoaded ? pipeline.llmManager.local.toolFormat().id : NSNull(),
                "lastPass": passJSON(pipeline.llmManager.local.lastToolPass),
                "lastCallText": pipeline.llmManager.local.lastToolCallText ?? NSNull(),
                "lastSteps": pipeline.toolSteps.map { ["calls": $0.calls.map(\.name), "callArgs": $0.calls.map { c in c.args.map { ["key": $0.key, "value": ToolJSON.dumps($0.value)] } }, "results": $0.results.map(json)] as [String: Any] },
                "history": pipeline.conversationHistory.map { m -> [String: Any] in
                    ["role": "\(m.role)", "text": m.text, "calls": m.toolCalls.map(\.name), "result": m.toolResult.map(json) ?? NSNull()] }]
    }

    private static func passJSON(_ r: LocalLlamaProvider.ToolPassReport?) -> Any {
        guard let r else { return NSNull() }
        return ["format": r.format, "firstTop": r.firstTop ?? NSNull(), "pOpener": r.pOpener ?? NSNull(), "firstWasCall": r.firstWasCall ?? NSNull(),
                "grammarArmed": r.grammarArmed, "grammarTriggered": r.grammarTriggered, "calls": r.calls] as [String: Any]
    }

    private static func callJSON(_ c: ToolCall) -> [String: Any] {
        ["name": c.name, "args": c.args.map { ["key": $0.key, "value": ToolJSON.dumps($0.value)] }, "body": c.body ?? NSNull(),
         "invalid": c.invalidArguments ?? NSNull()]
    }

    /// The tools named in `args["tools"]` (default: the enabled ones) as the specs the model is offered.
    private static func specs(_ args: [String: Any], _ pipeline: VoicePipeline) -> [ToolSpec] {
        if let names = args["tools"] as? [String] { return names.compactMap { pipeline.toolRegistry.tool(named: $0)?.spec } }
        return pipeline.toolRegistry.enabledSpecs()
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

        // tool_decide {texts: [String], tools?: [String]}: what the model would do first on each user text with the tools on
        // offer (write a call, or the mood tag): the first-position decision, nothing generated.
        h.register("tool_decide") { args in
            let local = pipeline.llmManager.local
            guard local.isModelLoaded else { throw HarnessError("llm not loaded") }
            guard let texts = args["texts"] as? [String] else { throw HarnessError("missing texts") }
            if let th = args["threshold"] as? Double { NativeToolCalling.openerThreshold = th }
            if let l = args["lead"] as? String { PromptComposer.debugLead = l.isEmpty ? nil : l }
            var offered = specs(args, pipeline)
            if let d = args["description"] as? String { offered = offered.map { var t = $0; if t.name == "look" { t.localDescription = d }; return t } }
            guard !offered.isEmpty else { throw HarnessError("no tools on offer (tool_debug look:true)") }
            var rows: [[String: Any]] = []
            for t in texts {
                let t0 = CFAbsoluteTimeGetCurrent()
                let r = await local.decideFirstPosition(messages: [ChatMessage(role: .user, content: t)], params: local.sampling, tools: offered)
                rows.append(["text": t, "call": r?.firstWasCall ?? NSNull(), "p": r?.pOpener ?? NSNull(), "top": r?.firstTop ?? NSNull(), "ms": (CFAbsoluteTimeGetCurrent() - t0) * 1000])
            }
            return ["format": local.toolFormat().id, "tools": offered.map(\.name), "rows": rows]
        }

        // tool_pass {text, tools?: [String], maxTokens?: Int, greedy?: Bool}: one local reply pass with the tools on offer (no speech):
        // the streamed text, the calls the model made and the exact call text generated.
        h.register("tool_pass") { args in
            let local = pipeline.llmManager.local
            guard local.isModelLoaded else { throw HarnessError("llm not loaded") }
            guard let text = args["text"] as? String else { throw HarnessError("missing text") }
            var p = local.sampling
            p.maxTokens = (args["maxTokens"] as? Int) ?? 160
            if (args["greedy"] as? Bool) ?? true { p.temperature = 0 }
            let t0 = CFAbsoluteTimeGetCurrent()
            var out = "", calls: [ToolCall] = [], ttft = -1.0
            for try await e in local.streamResponse(messages: [ChatMessage(role: .user, content: text)], params: p, tools: specs(args, pipeline)) {
                switch e {
                case .token(let t): if ttft < 0 { ttft = (CFAbsoluteTimeGetCurrent() - t0) * 1000 }; out += t
                case .toolCalls(let c): calls += c
                default: break
                }
            }
            // The reply opens with an explicit mood tag the app accepts (a name it does not know still resolves, `Mood.resolve`); `moodKnown`
            // says the name is one of the vocabulary.
            var moodOK = false, moodKnown = false
            if let r = out.range(of: #"^\[\s*mood\s*:\s*([A-Za-z_ -]+)(:[1-3])?\s*\]"#, options: .regularExpression) {
                let name = out[r].drop { $0 != ":" }.dropFirst().drop { $0 == " " }.prefix { $0 != ":" && $0 != "]" && $0 != " " }
                moodOK = !name.isEmpty
                moodKnown = Mood.resolveExact(String(name)) != nil
            }
            return ["text": out, "moodOK": moodOK, "moodKnown": moodKnown, "calls": calls.map(callJSON), "callText": local.lastToolCallText ?? NSNull(), "pass": passJSON(local.lastToolPass),
                    "prompt": local.lastPrompt, "ttftMs": local.lastTTFTms, "firstEventMs": ttft, "ms": (CFAbsoluteTimeGetCurrent() - t0) * 1000]
        }

        // remote_pass {text, tools?: [String], maxTokens?: Int}: the same one-pass reply through the remote backend (the request the router
        // would send), for prompt parity with `tool_pass`; read the request with `last_remote_body`.
        h.register("remote_pass") { args in
            guard let text = args["text"] as? String else { throw HarnessError("missing text") }
            var p = pipeline.llmManager.local.sampling
            p.maxTokens = (args["maxTokens"] as? Int) ?? 40
            p.temperature = 0
            var out = "", calls: [ToolCall] = []
            for try await e in pipeline.llmManager.remote.streamResponse(messages: [ChatMessage(role: .user, content: text)], params: p, tools: specs(args, pipeline)) {
                switch e {
                case .token(let t): out += t
                case .toolCalls(let c): calls += c
                default: break
                }
            }
            return ["text": out, "calls": calls.map(callJSON)]
        }

        // calculate_run {expression}: the line the `calculate` tool returns for the expression, and the result's kind.
        h.register("calculate_run") { args in
            guard let e = args["expression"] as? String else { throw HarnessError("missing expression") }
            let r = await pipeline.calculateTool.run(ToolCall(name: "calculate", args: [ToolArg(key: "expression", value: .string(e))]), context: ToolContext())
            return ["line": r.text ?? "", "kind": r.kind.rawValue]
        }

        // set_tool_format {id?}: override the tool format of the loaded model (nil/empty = from its template).
        h.register("set_tool_format") { args in
            pipeline.llmManager.local.toolFormatOverride = (args["id"] as? String) ?? ""
            return ["format": pipeline.llmManager.local.toolFormat().id]
        }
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
