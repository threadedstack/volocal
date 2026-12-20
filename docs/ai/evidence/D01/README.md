# D01 ModelCatalog evidence

Final runs on the iPhone 13 Pro Max (iPhone14,3), lane `d01`, after rebase on main:

- `scripts/test-changed.sh` (device): 15 suites, 198 tests, 0 failures. `scripts/test-changed.sh --gate`: 11 more suites (incl. the sim-tagged `ModelCatalogTests`), 166 tests, 0 failures. Sim-lane run of `ModelCatalogTests` also passed during development.
- `scripts/validate-changed.sh d01`: PASS (92 s). It runs `scripts/verify-catalog.sh`, deploys, and asserts on `list_models {"catalog":true}`.
- `D01-catalog.json`: `deviceTier:"mid"`, chip A15, `ramBytes` 5913853952, jetsam `ceilingBytes` 4294967296, 7 recommended entries (default Qwen3.5-2B Q4_K_S first), each with a `fit` block (`source:"catalog-coarse"`; D05 replaces it with the architecture-aware estimate).
- `D01-catalog-verify.txt`: all 7 catalog URLs return 200 with `Content-Length` equal to `sizeBytes`.
- `sizeBytes`/`sha256` come from the HF tree API (`scripts/build-catalog.py`, `--check` confirms the committed JSON matches).
