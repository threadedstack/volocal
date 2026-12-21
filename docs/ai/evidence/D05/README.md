# D05 evidence

What actually ran, and what did not.

## Simulator (`scripts/test-changed.sh --sim`)
MemoryEstimatorTests (formula components, anchor pins the default config, measured value only raises, classify boundaries,
n_ctx step-down persisted across "launches", GGUF geometry read) plus the suites whose closure changed: all pass,
pass records in `validation/passes/*.sim.fp`.

## iPhone 13 Pro Max (builder runs, before the final estimator change; the builder phone access was then closed)
- `validation/d05.sh` first run: idle report OK (entitled build, ceiling 4096 MB, STT 113.3 / TTS 319.1 / LLM 121.3 MB deltas,
  all 7 catalog models classified `fits`), then FAILED the estimator check: raw formula 178.9 MB vs settled `actual` 96.6 MB
  (+85%) for qwen35. That failure is why the estimator is now anchored (below). No pass record exists for `d05`.
- `calibration-run1-est_probe.txt`, `calibration-run2-est_probe.txt`: raw `est_probe` output (load/unload one model, settle,
  compare estimator to `phys_footprint` growth). Findings: llama-3.2-1B ub128 ctx2048 actual 135.9 MB; qwen35 actual 96.6 MB;
  KV pages are not resident at load (llama ctx 4096 vs 2048: +6 MB, formula said +64 MB); the logit reserve is only partly
  resident, by architecture. Runs 1-2 were taken before `est_probe` waited for a settled base footprint, so several of their
  small-delta rows (0.4, 0 MB) are base-footprint artifacts and are NOT used as anchors. Anchors: qwen35 2B = 97 MB (the
  settled boot measurement, 96.6), llama-3.2-1B = 136 MB (run 1, fixed 1.5 s settle: one unsettled-but-plausible sample, and
  the formula agrees within 3%). Gemma/LFM2 have no usable measurement and stay on the formula.

## Change made from that data
`CatalogEntry.measuredLoadMB` (settled load delta on the iPhone, written by `scripts/build-catalog.py`) anchors
`MemoryEstimator` for the default config; other configs move it by the formula difference (`source: "anchored"`). Entries
without a measurement use the raw formula (`source: "formula"`, conservative: it over-predicts).

## Not run by the builder
The final iPhone proof of `validation/d05.sh` (estimator within 15%, 5 turns under the ceiling, real background unload and
reload <= 3 s, memory-warning n_ctx 2048 -> 1024 on the next load, catalog `fit`) is run once by the reviewer on the rebased lane
(builders no longer get the phone). The assertions are in `validation/d05.sh` unchanged from the first run.
