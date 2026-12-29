import Foundation

/// `calculate`: arithmetic worked out exactly on the phone (percentages, splitting an amount, time between clock times). Always offered,
/// also offline; no network, no side effects, no time limit of its own. Not `final`: the model speaks after it reads the result.
/// The result is one line of JSON, `{"result": "56"}` or `{"error": "..."}` (`Calculator`).
final class CalculateTool: Tool {
    let name = "calculate"
    let description = CalculateToolText.description
    let schema = ToolSchema(fields: [ToolField(name: "expression", kind: .string)])
    /// The line is short and bounded by the calculator, so the loop never cuts it.
    let maxResultChars = Int.max
    @MainActor var enabled: Bool { true }

    func run(_ call: ToolCall, context: ToolContext) async -> ToolResult {
        var expression = ""
        if case .string(let s)? = call.arg("expression") { expression = s }
        if Task.isCancelled { return ToolResult(callID: call.id, name: name, kind: .cancelled, text: "cancelled") }
        let line = await withCheckedContinuation { (k: CheckedContinuation<String, Never>) in
            DispatchQueue.global(qos: .userInitiated).async { k.resume(returning: Calculator.line(expression)) }
        }
        return ToolResult(callID: call.id, name: name, kind: line.hasPrefix("{\"error\"") ? .error : .ok, text: line)
    }
}

/// The words `calculate` shows the model. Exact: the model was trained on them (issue 1).
enum CalculateToolText {
    static let description = "Work out a sum exactly. Call it for any arithmetic, however easy, including percentages, splitting an amount, and time between clock times. Write the expression with digits and + - * / ^ % ( ) sqrt(). Clock times look like 4:40 PM - 9:15 AM."
}
