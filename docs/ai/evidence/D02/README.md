# D02 evidence
- Unit: `scripts/test-changed.sh --sim` -> HFClientTests 6/6 passed in the Simulator (pagination via Link header, shard/mmproj filtering, LFS size+oid, size merge, errors, token only to https huggingface.co). `HFClientLiveTests` is under `#if LIVE`.
- Device: `validation/d02.sh` on the iPhone (deploy, `hf_search {"q":"qwen3 gguf","limit":5}`, `hf_files {"repo":"bartowski/Qwen_Qwen3.5-2B-GGUF"}`) exited 0: 5 items each with GGUF byte sizes and a next-page link; 25 selectable models with sizes + 64-hex sha256, 2 mmproj files excluded.
- Files: `D02-search.json`, `D02-files.json`, `D02-log.txt` (`[hf] GET ... 200 <ms> ms`), `D02-deploy.log`.
