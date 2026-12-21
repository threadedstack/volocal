import Foundation

/// D04: one model on this device, whatever its origin. Only the path RELATIVE to `Documents/models` is stored (the
/// container UUID can change on reinstall).
struct ModelRecord: Codable, Identifiable, Equatable, Sendable {
    enum Origin: String, Codable, Sendable { case preset, hf, local }

    /// `<repo>/<file>` for preset and HF models (the catalog and download id), `local/<name>` for imports.
    var id: String
    var origin: Origin
    var displayName: String
    var relativePath: String
    var sizeBytes: Int64
    /// Parameter count from the GGUF metadata (else the catalog's), nil until known.
    var params: UInt64?
    var chatTemplateID: String?
    /// R3-22: the control-token check of the template chosen at the last load (D06 persists it; S02 shows a mismatch badge).
    var templateVerdict: TemplateVerdict?
    var ggufMeta: GGUFMetadata?
    var addedAt: Date
    /// sha256 of the bytes as imported (imports only); `verified` when the user supplied one and it matched.
    var sha256: String?
    var verified: Bool?

    var fileName: String { (relativePath as NSString).lastPathComponent }

    /// Control-id safe form of `id` (`model.delete.<uiID>`): every character outside [A-Za-z0-9_.-] becomes `_`.
    var uiID: String { Self.uiID(id) }
    static func uiID(_ id: String) -> String {
        let ok = Set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_.-")
        return String(id.map { ok.contains($0) ? $0 : "_" })
    }

    var paramsLabel: String? {
        guard let p = params, p > 0 else { return nil }
        if p < 1_000_000 { return String(format: "%.0fK", Double(p) / 1e3) }
        let b = Double(p) / 1e9
        return b >= 0.95 ? String(format: "%.1fB", b) : String(format: "%.0fM", Double(p) / 1e6)
    }

    var json: [String: Any] {
        var o: [String: Any] = ["id": id, "uiID": uiID, "origin": origin.rawValue, "displayName": displayName, "relativePath": relativePath,
                                "sizeBytes": sizeBytes, "addedAt": addedAt.timeIntervalSince1970]
        if let params { o["params"] = params }
        if let paramsLabel { o["paramsLabel"] = paramsLabel }
        if let chatTemplateID { o["chatTemplateID"] = chatTemplateID }
        if let v = templateVerdict { o["templateVerdict"] = ["templateID": v.templateID, "source": v.source, "ok": v.ok, "mismatched": v.mismatched] as [String: Any] }
        if let sha256 { o["sha256"] = sha256 }
        if let verified { o["verified"] = verified }
        if let m = ggufMeta {
            o["meta"] = ["arch": m.arch, "name": m.name ?? "", "nParams": m.nParams, "paramsLabel": m.paramsLabel, "nCtxTrain": m.nCtxTrain,
                         "hasTemplate": m.chatTemplate != nil, "tensorCount": m.tensorCount, "version": m.version] as [String: Any]
        }
        return o
    }
}
