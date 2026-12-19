# G1 #29: flaky LocalProviderTests.testLateSwapRaceNeverHoldsTwoContextsAndNewestWins

## Root cause (test race, not a product race)
The test guessed timing and sampled shared global state:
1. `Task.sleep(300 ms)` was assumed to mean "load 1 is inside `LlamaContext.create`". A fast (warm) or slow (thermal) load makes load 1 finish first (result "loaded" instead of "superseded") or not yet be in create.
2. `base = LlamaContext.liveContexts` was read while earlier tests' contexts could still be draining; the final `XCTAssertEqual(liveContexts, base)` after a fixed 300 ms then failed whenever those drained during the test (or not yet).
3. "Peak" came from a 5 ms polling task, which can miss a transient second context (false pass) and was exposed to the same drain noise.
The production swap path (serialized `loadTail`, generation checks before and after create) was reviewed and has no defect: every run proved superseded/loaded/never-two.

## Fix
- `LocalLlamaProvider.contextsBeingCreated`: observable count of loads inside `LlamaContext.create`; the test waits on it (bounded poll) instead of sleeping.
- `LlamaContext.resetPeakLiveContexts()`: the test measures the process-wide peak (updated under the lock at every context init) for its own window, replacing the polling watcher.
- Test first waits for the live-context count to be stable for 500 ms (earlier tests drained) before taking `base`; the end state is a bounded wait for `liveContexts == base`. Peak <= base+1 is asserted after the race and after the unload-during-load case.

## Proof (iPhone 13 Pro Max, `scripts/device.sh test -only-testing:VolocalTests`)
- Before: 3 full-suite runs, plus class/single-test repetition, did not reproduce on every attempt (intermittent timing flake), so the cause was established by analysis above; logs `G1-29-pre-*.log` (293 tests).
- After: full VolocalTests suite run 3 times in a row on the device, each `Executed 293 tests, with 0 failures`, `** TEST SUCCEEDED **`: `G1-29-post-full-1.log`, `-2.log`, `-3.log`.
