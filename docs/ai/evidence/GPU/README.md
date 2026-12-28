# GPU command-buffer kill during a full-window prefill

Symptom: during the cold read of a full 36k window the Metal command buffer is killed
(`status 5`, `kIOGPUCommandBufferCallbackErrorImpactingInteractivity`, `llama_decode ret = -3`).

Evidence points to the face's 60 fps redraw competing with the prefill for the GPU (one kill in two 60 fps runs, none in three runs with the face paused or at 15 fps; memory was not varied: at the a1 kills the app footprint was 2000 MB and 2497 MB with 2096 MB and 1599 MB available). Each read is a fresh launch,
`window_fill {"turns":6}`, then the cold `timeline_turn`, 128-token chunks, thermal Serious at the start of every run.
`face_pause {"on":true}` (harness command) stops the face's frame schedule.

| run | face | kill | prefill | median chunk ms | max chunk ms |
|---|---|---|---|---|---|
| a1 | 60 fps | yes (second prefill of the turn, chunk 140, again at chunk 271) | 352 s (first prefill) | 1236 | 2376 |
| d2 | 60 fps | no | 354 s | 1238 | 1827 |
| b1 | paused | no | 276 s | 927 | 1393 |
| c2 | paused | no | 296 s | 998 | 1615 |
| e3 | 15 fps while the turn is processing | no | 292 s (second prefill 285 s, median 1175) | 1007 | 1354 |

On the first prefill the median chunk is 19-25 % shorter than d2's (b1 25 %, c2 19 %, e3 19 %); e3's second prefill is 5 % shorter (median 1175 ms). No command buffer was killed in those three runs; at 60 fps one of two reads was killed (a1, in the turn's second full prefill; d2 had no second full prefill).

Rejected fix 1: draw the face at 15 fps while the model processes a turn (e3 above; it was built at commit 24295199 of lane/gpu, `busyFPS = 15` and a `modelBusy` flag set while the pipeline is in the processing phase, and is not in the shipped diff). Not taken: the spec's
smooth-face criterion (`validation/f04.sh`: at least 55 Hz and p95 frame time 20 ms or less during LLM prefill and decode)
requires full rate while the model works, and a check is not loosened to fit a fix. The decision is the user's.

Rejected fix 2: do not redraw a frame whose face parameters equal the last drawn one. Not taken: the render-rate checks
(`f04`, `f05`, `x02`, `f08p`) count drawn frames per second and allocations per frame, so skipping frames changes what they
measure.

Kept: the `face_pause` harness command (stops the face's frame schedule; harness only, not a setting).
Logs: `logs/`; per-run command outputs: `<run>-*.json`.

## Cost of the face during model work (property of the spec'd behaviour: the face renders at 60 Hz throughout)

Same turn (a 600-token user message, prompt 1658-1704 tokens with the 937-983-token system block, 128-token chunks, same launch),
face animating vs `face_pause` (logs: `f04/f04-animating-and-paused.log`):

| face | prefill | median chunk | first token (log `ttft_ms`) | decode |
|---|---|---|---|---|
| animating | 10.3 s (1658 tokens) | 577 ms | 10.4 s (ttft_ms 10424) | 2.65 tok/s |
| paused | 6.7 s (1704 tokens) | 440 ms | 6.7 s (ttft_ms 6712) | 4.25 tok/s |

f04 on the clean phone without any face change (`f04/f04-check.log`): render rate during the prefill 57.7 Hz, p95 18.8 ms, max frame 81 ms.
Its first-token time grew with the prompt (3.68 s at the 12-24 pass, about 10.4 s now), which ended the harness's old fixed 10 s
window before decode; `fps` with `withLLM` now measures prefill until the first token and decode until the turn ends.
Context size 4096 (`f04/f04-nctx4096.log`, a different, 2596-token prompt): median chunk 476 ms against 577 ms at 36,864; not a like-for-like run.
