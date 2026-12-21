# D06 evidence

Built and Simulator-tested in lane `lane/d06`: `VolocalTests/ModelSwapTests.swift` (last-one-wins A/B/C, never two resident, failure revert + Retry,
wontFit/notDownloaded rejection without unloading, boot decision table incl. stale sentinel / crash flag / bad model, crash-flag verdict in
`ModelSentinel`, persisted `lastGoodModelID`, template verdict in `ModelRecord`), plus `UIRegistryCompletenessTests` hosting the new Retry controls.

iPhone proof is `validation/d06.sh` (batch step, device lock): wontFit gate at n_ctx 32768, hot swap to Gemma with one resident LLM and history kept,
rapid-select sequences ending on the last request with `[model] select superseded`, persisted selection across relaunch, SIGKILL mid-load then the
same trusted model loads, untrusted model marked bad at boot (fallback + `badModel` rejection). The reviewer run writes its JSON/log/screenshot here.
