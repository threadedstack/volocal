# "How tall is Mount Everest?" through the web source (K05 step 1 follow-up)

The K05 run on 2026-12-28 returned, for this question, two results with no height: "Mt Everest grows by nearly a metre to new height" (the passage "... Mount Everest is 0.86m higher than had been previously officially calculated ...") and a Britannica passage about the dispute over the elevation. Both models answered from those passages.

Checked afterwards, with the key from ~/.config/tdsk (never printed; the raw response went to the gitignored temp/):

- Brave's LLM Context response for the same request (`q`, `context_threshold_mode=strict`, `maximum_number_of_urls=3`) held the height on all three pages: "29,032 feet (8,849 meters)" and "8,848.86 m" on Britannica, "8,848.86 m" on two other pages.
- The app's own web source (`knowledge_run` on the phone), three calls in a row, returned the height each time: "Mount Everest is 8,848.86 metres (29,031.7 feet) above sea level ..." and Britannica's "Reaching an elevation of 29,032 feet (8,849 meters)".

Brave's result set for one query changes between calls (the first run's pages were different pages). When Brave's pages hold the height the passage selection returns it; the first run's pages are not reproducible, so there is no evidence of a drop by the selection. Best effort, no change.
