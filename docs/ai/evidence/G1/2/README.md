# G1 #2 — harness job/seenIDs pruning and main-thread stall

Gap: `seenIDs` and `jobs` grew for the whole session, and the inbox poll loop ran on the main actor, so a handler that blocked the main thread stalled polling entirely (the Mac side saw only a bare timeout).

## What was built (`Volocal/Debug/Harness.swift`)
- `BoundedIDSet`: FIFO-evicting id set (capacity 1024) replaces the unbounded `seenIDs`.
- `InboxPump`: the inbox is now polled/parsed/deduped on a detached background task, never the main actor. It hands each command to the main actor without awaiting it, and publishes `Documents/harness/status.json` (`mainBlocked`, `mainTickAgeMs`, `queued` ids, `accepted/duplicates/started`, `seenIDs`, jobs held/running). A main-actor heartbeat feeds `mainTickAgeMs`; `mainBlocked` = no tick for >1.5 s.
- `pruneJobs`: finished jobs are dropped beyond the newest 32 or older than 10 min; running jobs are never pruned. Called on every job completion and every heartbeat.
- New commands `harness_stats` and `block_main` (diagnostic; blocks main on purpose).
- `scripts/device.sh cmd` timeout now includes `harnessStatus` (status.json) so "main blocked" is distinguishable from "harness dead".
- Tests (`VolocalTests/HarnessTests.swift`, run on the iPhone): `testBoundedIDSetEvictsOldestAndStaysBounded`, `testFinishedJobsArePrunedByCountAndAge`, `testSeenIDsBoundedThroughPump` (300 ids through a pump with capacity 50 -> seenIDs == 50), `testPumpKeepsPollingWhileMainBlocked` (main blocked 3 s: status.json reports mainBlocked true and the pump has accepted the queued ping meanwhile; both complete afterwards).

## Commands and results (iPhone 13 Pro Max, Debug)
- `scripts/device.sh test -only-testing:VolocalTests/HarnessTests` -> 18 tests, 0 failures (`G1-2-harness-tests.txt`).
- `scripts/device.sh test -only-testing:VolocalTests` -> 299 tests, 0 failures (`G1-2-full-suite.txt`).
- Real app, main blocked 12 s via `device.sh cmd block_main`; a `ping` sent 3 s in: `G1-2-status-queued-during-block.json` pulled mid-block shows `mainBlocked true`, `mainTickAgeMs 7854`, `queued:[<ping id>]`, i.e. the pump kept running and had accepted the ping. `G1-2-block2.json` (start 29737416 -> end 29749417) and `G1-2-ping-during-block2.json` (start 29749437) show the ping ran right after the block ended; `G1-2-status-after.json` shows `mainBlocked false`, `queued []`, `started == accepted`.
- Pruning on the real app: 40 `cancel_after` jobs created, then `harness_stats` (`G1-2-stats-after-40-jobs.json`): `jobs 32` held (cap), `seenIDs 46` against `accepted 46` with `duplicates 9` (devicectl redeliveries correctly suppressed).

## Why this closes the row
Both unbounded structures are bounded and unit- and device-proven; the poll loop is off the main thread, demonstrably keeps accepting and reporting while the main thread is blocked on the real phone, and a timeout now carries that diagnosis.
