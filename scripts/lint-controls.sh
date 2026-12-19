#!/usr/bin/env bash
# Registry completeness (static half): scripts/scan-controls.py parses the app source, requires a
# `.harnessControl(id:)` on the modifier chain of every interactive control, and regenerates
# VolocalTests/Resources/control-manifest.json. The runtime half is
# VolocalTests/UIRegistryCompletenessTests (renders the views on the iPhone, compares the registry).
cd "$(dirname "$0")/.."
exec python3 -I scripts/scan-controls.py --write
