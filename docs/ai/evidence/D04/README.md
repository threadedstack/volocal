# D04 evidence: import GGUF, delete, local model records

Status: implemented; Simulator proof recorded; the iPhone proof (`validation/d04.sh`) is pending the reviewer (builders may not touch the phone).

## What exists
- `Models/ModelRecord.swift`, `Models/LocalModelStore.swift` (records JSON in Application Support with relative paths only, reconcile with the files on disk, import, delete, orphan cleanup, storage totals), `Settings/ImportModelView.swift` (Files picker, sha256 verify field, list, delete, storage; reached from the Personas sheet "Local models"), `Debug/HarnessCommandsModels.swift` (`import_model {path, verify?}`, `delete_model {id}`, `models_state`, `state.localModels`; `list_models` returns the records under `local`).
- Imports validate the magic before copying, copy in 4 MB chunks hashing as they go, run the A04b `GGUFValidator`, then read metadata once under the untrusted-file sentinel (cached in `GGUFInfoStore`); a file llama rejects is removed again.

## Simulator runs (development, `scripts/test-changed.sh --sim`)
- `LocalModelStoreTests` (8 tests) and `UIRegistryCompletenessTests` (hosts `ImportModelView`) pass; recorded in `validation/passes/`.
- Manual Simulator run of the same harness commands with the real 1.1 MB `ggml-org/models/tinyllamas/stories260K.gguf`: import -> record `arch=llama params=292800 nCtxTrain=2048 sha256=270cba1b...`; text file renamed .gguf -> `not a GGUF file (bad magic)`; half of the real file -> `invalid GGUF: Tensor blk.1.ffn_up.weight lies outside the file`; missing file -> `cannot read the file: no such file`; `llm_swap` to the import then `delete_model` -> `wasActive=true`, file freed (1185376 bytes), list empty. (No default model exists in the Simulator, so the fall-back-to-default step is proven only by the unit test there.)

## iPhone proof (reviewer): `validation/d04.sh`
Pushes the real GGUF, a text file renamed .gguf and a truncated GGUF into `Documents/incoming/` with `devicectl device copy to`; imports each; checks the record (arch, params, n_ctx_train, sha256, exact size), the rejections, `list_models`, the `devicectl` file listing; swaps the imported model in as the active LLM, deletes it (unload, fall back to the default model, `wait_ready`), checks the file is gone and the `[models] imported size=<n> arch=<a>` / `[models] deleted ...` log lines. Output lands in this folder.
