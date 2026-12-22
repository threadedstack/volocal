# Validation report (Z01)

Index of proof for the plan (`docs/ai/plan.md`). Evidence lives in `docs/ai/evidence/<ITEM>/`. A check passed on the iPhone when its fingerprint file exists in `validation/passes/`: `val_<name>.fp` for a `validation/<name>.sh` script, `test_<Class>.fp` for an XCTest class. A `.sim.fp` file is a Simulator pass and never closes an item.

All 32 `validation/*.sh` scripts have a `val_<name>.fp`. 62 of 63 XCTest classes have a `test_<Class>.fp` (the exception is listed under Open).

## Phase 4 scenarios

| # | Scenario | Plan items | Validation scripts (iPhone pass) | Evidence |
|---|---|---|---|---|
| P4-1 | Airplane Mode full conversation | X01 | `x01.sh` (fp) | `X01/` |
| P4-2 | Model switch and download | D02-D06, S02 | `d02.sh`, `d03.sh`, `d04.sh`, `d05.sh`, `d06.sh`, `s02.sh` (all fp) | `D02/`, `D03/`, `D04/`, `D05/`, `D06/`, `S02/` |
| P4-3 | Persona CRUD with mood tags | P01, S03, M02 | `p01.sh`, `s03.sh` (fp); `m03.sh` (fp) | `P01/` (`10-hostile-turns.jsonl`, `11-hostile-tag-rate.json`), `S03/`, `M02/` |
| P4-4 | Remote LLM, kill mid-turn | R01-R04, S04 | `r01.sh`, `r02.sh`, `r03.sh`, `s04.sh` (all fp) | `R01/`, `R02/` (cases a-g: `<case>-proxy.log`, `<case>.log`, `R02-chip.png`), `R03/`, `R04/`, `S04/` |
| P4-5 | Every mood x intensity | M01, F02, F05, F07 | `f02.sh`, `f05.sh`, `f07.sh`, `m03.sh` (all fp) | `M01/`, `F02/`, `F05/`, `F07/` (`face-diff.txt`, `F07-contact-sheet.png`, `gallery/`), `M03/M03-compliance.json` |
| P4-6 | Mid-reply mood change | M02, M03, F03 | `m03.sh`, `f03.sh` (fp) | `M02/`, `M03/` (`10-inject-args.json`..`13-state.json`, `14-log-excerpt.txt`), `F03/` |
| P4-7 | Every phase and reaction | F03 | `f03.sh` (fp) | `F03/` (`F03-<phase>.json`, `F03-react-<name>.json`) |
| P4-8 | Barge-in | A02, X03 | `a02b.sh`, `x03.sh` (fp) | `A02a/`, `A02b/`, `X03/` |
| P4-9 | FPS and memory under load | X02, D05 | `x02.sh`, `d05.sh` (fp) | `X02/` (`X02-summary.json`, `X02-perf.csv`, `xctrace.log`), `D05/` |
| P4-10 | Unicode and thinking | A03, A04 | none (see Open); XCTests `Utf8StreamDecoderTests`, `ChatTemplatesTests` (fp) | `A03/`, `A04/` |
| P4-11 | Persistence and relaunch | A06, D06, P01 | `d06.sh`, `p01.sh` (fp) | `A06/A06-get-after-relaunch.json`, `D06/05-*.json`, `P01/13-ready-after-relaunch.json`..`15-compose-after-relaunch.json` |
| P4-12 | Regression: all XCTests and per-arch matrix | all, X05 | `x05.sh` (fp); every `test_<Class>.fp` | `X05/` (four architectures x render, kv, prefix, compliance, memory), `H01/H01-full-suite.txt`, `A07/A07-full-suite.log`, `A00/A00-fulltests.txt` |

## Work items (plan section 2 order)

Item -> validation script / XCTest classes -> evidence. "none" means the item has no `validation/<name>.sh`; it is proven by the XCTests and the harness evidence listed.

| Item | Validation script | XCTest classes (all fp) | Evidence |
|---|---|---|---|
| H01 | none | `HarnessTests`, `HarnessSmokeTests`, `UIRegistryCompletenessTests` | `H01/`, `G1/` |
| A00 | none | `MemoryBudgetTests` | `A00/` |
| R04 | none (server scripts) | none | `R04/` |
| A01 | none | `LlamaContextTests`, `LLMBackgroundTests` | `A01/` |
| A02a | none | `SentenceQueueTests`, `TTSBackgroundTests`, `TTSBackgroundEnterTests`, `LiveMicStartTests`, `UtteranceEndpointerTests` | `A02a/` |
| A03 | none | `Utf8StreamDecoderTests` | `A03/` |
| A04 | none | `ChatTemplatesTests`, `ChatTemplatesModelTests` | `A04/` |
| A04b | none | `GGUFTemplateTests`, `GGUFValidatorTests`, `GGUFMetadataModelTests` | `A04b/` |
| A05 | none | `SamplingParamsTests` | `A05/` |
| A06 | none | `SettingsStoreTests` | `A06/` |
| A07 | none | `LocalProviderTests`, `PromptFitterTests` | `A07/` |
| M01 | none | `MoodTests` | `M01/` |
| M02 | none | `MoodTagParserTests`, `MoodWiringTests` | `M02/` |
| AU01 | none | `AudioLevelsTests` | `AU01/` |
| AU02 | `au02.sh` | `OutputLevelTests`, `PlaybackLeadTests` | `AU02/` |
| A02b | `a02b.sh` | `BargeGateTests` | `A02b/` |
| M03 | `m03.sh` | `SegmentTimingTests`, `StageDirectionTests`, `SpeechPriorityTests` | `M03/` |
| P01 | `p01.sh` | `PersonaTests` | `P01/` |
| F01 | `f01.sh` | `BlendTests` | `F01/` |
| F02 | `f02.sh` | `MoodExpressionTests` | `F02/` |
| F03 | `f03.sh` (also `.sim.fp`) | `FaceControllerTests`, `PhaseTraceTests` | `F03/` |
| F04 | `f04.sh` | `FaceRenderTests` | `F04/` |
| F05 | `f05.sh` | `ExtrasTests` | `F05/` |
| F06 | `f06.sh` | `FaceHomeTests` | `F06/` |
| F07 | `f07.sh` | `MoodGalleryTests` | `F07/` |
| F08 | `f08.sh`, `f08p.sh` | `FaceLayoutTests`, `SettingsStoreTests` | `F08/` |
| S01 | `s01.sh` | `SettingsShellTests` | `S01/` |
| X04 | `x04.sh` | `ThermalGovernorTests` | `X04/` |
| R01 | `r01.sh` | `RemoteProviderTests`, `SSEParserTests` | `R01/` |
| R03 | `r03.sh` | `RemoteDiagnosticsTests`, `RemoteSettingsTests` | `R03/` |
| R02 | `r02.sh` | `FallbackTests` | `R02/` |
| D01 | `d01.sh` | `ModelCatalogTests` | `D01/` |
| D02 | `d02.sh` | `HFClientTests` | `D02/` |
| D03 | `d03.sh` | `DownloaderTests` | `D03/` |
| D04 | `d04.sh` | `LocalModelStoreTests` | `D04/` |
| D05 | `d05.sh` | `MemoryEstimatorTests` | `D05/` |
| D06 | `d06.sh` | `ModelSwapTests`, `ModelResolverTests`, `ModelSentinelTests` | `D06/` |
| S02 | `s02.sh` | `BrainSettingsTests` | `S02/` |
| S03 | `s03.sh` | none new (`PersonaTests`) | `S03/` |
| S04 | `s04.sh` | `RemoteSettingsTests` | `S04/` |
| S05 | `s05.sh` | `VoiceSettingsTests` | `S05/` |
| S06 | `s06.sh` | `FaceSettingsTests` | `S06/` |
| X05 | `x05.sh` | `X05MatrixTests` | `X05/` |
| X01 | `x01.sh` | `NetworkGateTests` | `X01/` |
| X02 | `x02.sh` | none | `X02/` |
| X03 | `x03.sh` | none | `X03/` |
| Z01 | none (docs only) | none | this file, `docs/ai/initial-spec.md`, `CLAUDE.md` |

Extra: `au03.sh` (long TTS reply without stutter; fp) and `StatefulTTSTests` (fp) cover work outside the numbered plan items; evidence `AU03/`.

## Open

- In the spoken run the reply stopped 877 ms and 1414 ms after the interrupting voice began (the phrase "Stop. Wait. Tell me about the moon instead." has pauses between its first words). Not tuned further.
- After a harness-typed turn the pipeline state reads `listening` while speech recognition is off: the debug hook `debugInjectUtterance` starts the turn tracker without the microphone path. Only the harness reaches this; the app's own entry (`toggleListening`) starts recognition first.
- The final run's screenshot shows the thermal pill ("Cooling 20 fps"): the phone was warm from the preceding runs.
- P4-10 (Unicode and thinking) has no `validation/<name>.sh`. A03 and A04 have XCTest passes and harness evidence only.
- The plan names `build/evidence/phase4/` for scenario evidence. No Phase 4 directory exists; the evidence is the per-item folders above.
- Items with no validation script, only XCTest passes and harness evidence: H01, A00, A01, A02a, A03, A04, A04b, A05, A06, A07, M01, M02, AU01, R04.
- X02 and X03 have no XCTest class; they are proven by `x02.sh` and `x03.sh` only.
- `HFClientLiveTests` (inside `#if LIVE` in `VolocalTests/HFClientTests.swift`) has no `.fp`; it is not compiled in the normal test build.
- `VolocalUITests` (`SmokeUITests`, `UIAutomationProbeTests`) have no `.fp` in `validation/passes/`. Gaps row 5 records the evidence in `docs/ai/evidence/G1/5`.
- Among the scripts only `f03.sh` and `f08.sh` also have a Simulator pass (`val_f03.sim.fp`, `val_f08.sim.fp`); every script has an iPhone pass.
- F08: the phone lay flat for the run, so Auto following a physical turn of the phone was not exercised. Auto is shown by the supported orientations (all three) and by `rotate`, which asks the window scene for the same rotation a turn does.

## Final full-app run

2026-12-22, iPhone 13 Pro Max, Perf build of main `79a2508`, microphone closed for the whole run.

- **Speech model download in the app.** Both copies of `flowlm_stateful.mlmodelc` were removed from the app container (no uninstall). On the next launch the app loaded the legacy model (`model=legacy`), fetched the stateful model from the GitHub release in about 15 s ("stateful model downloaded: used from the next TTS load"), and the launch after that loaded it (`model=stateful`, 196 ms).
- **Cold launch.** Ready (STT, LLM, TTS loaded) 14 s after launch; idle, not listening.
- **One turn.** Typed turn "Hi! In one short sentence, how are you feeling today?" → local LLM reply "I'm feeling curious about how you're doing!" (stop reason `eog`), spoken with the stateful speech model; mood `curious:2` reached the face (`evidence/Final/face-after-turn.png`: curious eyes, question mark).
- **Relaunch.** Ready again with the stateful speech model, idle, empty chat.
- **Spoken conversation (Mac voice, quiet room; counts and timings kept, no transcripts).** "What is your favourite season?" was heard, answered aloud (35 words) and the face went curious. "Tell me a long story about a lighthouse keeper." started a story; "Stop. Wait. Tell me about the moon instead." over it ducked the reply, stopped it (877 ms after the voice began) and became the next turn, answered in full.
- **Interruption settings.** That run showed the app ducking to 0.2 over a 150 ms span: `AudioSettings` carried its own defaults over the gate's tuning. The settings defaults are now 100 ms / 0.1 (`SettingsStoreTests.testDefaults` holds them equal to `BargeGateConfig()`); repeated on the iPhone: ducked to 0.10, reply stopped (1414 ms after the voice began), the moon request answered in full.

## Orientation (F08)

2026-12-22, iPhone 13 Pro Max, lane `f08` on main `abbb1c3`.

- **`f08.sh` (118 s, 24 checks).** Locked to landscape the app turns (926 x 428) and portrait is no longer supported; the lock holds across a relaunch, on the face, the loading screen and onboarding. Drawer right of the eyes, transcript left of them, status dot, thermal chip and metrics bar inside the safe area; Settings and the mood gallery fit, and the gallery turns to portrait while it is up. A turn keeps the mood, the conversation and the open drawer. Locked to portrait, a turn to landscape is refused. Auto supports all three orientations and turns both ways.
- **`f08p.sh` (205 s, the real app with its models loaded, Perf build).** The lock turns the running app; pipeline, conversation and face screen unchanged. Face in landscape: 59.99 Hz, p95 16.8 ms, 29.09 allocations per frame; in portrait: 60.08 Hz, p95 16.8 ms, 29.09.
- **Unit tests.** 666 tests on the iPhone. In the second of two full passes `LlamaContextTests.testMaxTokensStopsAtEight` failed once (the model ended its reply at 6 tokens, before the 8-token limit); the suite passed before and after on the same code (19 tests, 0 failures). Cause not found.
- **Other checks on the iPhone** (their code includes the face, settings or app shell): `au02 d03 d06 f03 f04 f05 f06 f07 m03 p01 r03 s01 s02 s03 s04 s05 s06 x01 x02 x04`, all passed. On the way: the Face tab keeps every control on one portrait screen (Orientation first, Overlays second, compact spacing); `f05`, `f06`, `f07` set the overlays off before they start; `x04` installs the Perf build it measures; concurrent deploys take turns.
- Screenshots: `evidence/F08/F08-landscape.png`, `-landscape-drawer`, `-landscape-settings`, `-landscape-gallery`, `-landscape-loading`, `-landscape-onboarding`, `F08-app-landscape.png`, `F08-portrait.png`.
