import SwiftUI
import UniformTypeIdentifiers

/// Files picker for GGUF models (`UIDocumentPickerViewController`, `.data`, opened in place so the store copies it under
/// a security-scoped URL).
struct GGUFDocumentPicker: UIViewControllerRepresentable {
    var onPick: (URL) -> Void
    var onCancel: () -> Void

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let p = UIDocumentPickerViewController(forOpeningContentTypes: [.data], asCopy: false)
        p.allowsMultipleSelection = false
        p.delegate = context.coordinator
        return p
    }
    func updateUIViewController(_ vc: UIDocumentPickerViewController, context: Context) {}
    func makeCoordinator() -> Coordinator { Coordinator(self) }

    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        let parent: GGUFDocumentPicker
        init(_ p: GGUFDocumentPicker) { parent = p }
        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            if let u = urls.first { parent.onPick(u) } else { parent.onCancel() }
        }
        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) { parent.onCancel() }
    }
}

/// D04: models on this device (preset, downloaded, imported) with size, parameters and context from the GGUF metadata,
/// storage usage, delete, and "Import GGUF" from Files with an optional sha256 to verify.
struct ImportModelView: View {
    @ObservedObject private var store: LocalModelStore
    @State private var picking = false
    @State private var verifyHash = ""
    @State private var message: String?
    @State private var isError = false

    init(store: LocalModelStore = .shared) { self.store = store }

    var body: some View {
        List {
            Section("Storage") {
                row("Models", Self.bytes(store.totalBytes))
                if store.partialBytes > 0 { row("Unfinished downloads", Self.bytes(store.partialBytes)) }
                row("Free", Self.bytes(ModelFileStore.freeForImportantUsage()))
            }
            Section("Models") {
                ForEach(store.records) { r in
                    HStack(alignment: .top, spacing: 10) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(r.displayName).font(.headline)
                            Text(detail(r)).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                            if store.host?.activeModelFile == r.fileName { Text("In use").font(.caption2).foregroundStyle(.green) }
                        }
                        Spacer(minLength: 4)
                        Button(role: .destructive) { delete(r) } label: { Image(systemName: "trash") }
                            .buttonStyle(.borderless)
                            .harnessControl(id: "model.delete.\(r.uiID)") { delete(r) }
                    }
                }
                if store.records.isEmpty { Text("No models yet").foregroundStyle(.secondary) }
            }
            Section("Import") {
                TextField("sha256 to verify (optional)", text: $verifyHash)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                    .font(.system(.footnote, design: .monospaced))
                    .harnessControl(id: "models.import.sha256", text: $verifyHash)
                Button { picking = true } label: { Label("Import GGUF from Files", systemImage: "square.and.arrow.down") }
                    .disabled(store.isImporting)
                    .harnessControl(id: "models.import.pick") { picking = true }
                if let p = store.importProgress {
                    ProgressView(value: p) { Text("Importing \(Int(p * 100))%").font(.caption) }
                }
                Button("Cancel import") { store.cancelImport() }
                    .disabled(!store.isImporting)
                    .harnessControl(id: "models.import.cancel") { store.cancelImport() }
                if let message {
                    Text(message).font(.footnote).foregroundStyle(isError ? .red : .green).accessibilityIdentifier("models.message")
                }
            }
        }
        .navigationTitle("Local models")
        .task { store.refresh(); await store.fillMetadata() }
        .sheet(isPresented: $picking) {
            GGUFDocumentPicker(onPick: { url in picking = false; importFile(url) }, onCancel: { picking = false })
        }
    }

    private func row(_ k: String, _ v: String) -> some View {
        HStack { Text(k); Spacer(); Text(v).foregroundStyle(.secondary) }
    }

    private func detail(_ r: ModelRecord) -> String {
        var parts = [r.origin.rawValue, Self.bytes(r.sizeBytes)]
        if let p = r.paramsLabel { parts.append(p) }
        if let m = r.ggufMeta { parts.append(m.arch); if m.nCtxTrain > 0 { parts.append("ctx \(m.nCtxTrain)") } }
        return parts.joined(separator: " · ")
    }

    private func importFile(_ url: URL) {
        let hash = verifyHash
        Task {
            do {
                let r = try await store.importModel(from: url, verifySHA256: hash.isEmpty ? nil : hash)
                message = "Imported \(r.displayName)"; isError = false
            } catch { message = "\(error)"; isError = true }
        }
    }

    private func delete(_ r: ModelRecord) {
        Task {
            do { let o = try await store.delete(id: r.id); message = "Deleted \(r.displayName), freed \(Self.bytes(o.freedBytes))"; isError = false }
            catch { message = "\(error)"; isError = true }
        }
    }

    static func bytes(_ n: Int64) -> String { ByteCountFormatter.string(fromByteCount: n, countStyle: .file) }
}
