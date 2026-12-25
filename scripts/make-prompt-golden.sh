#!/usr/bin/env bash
# Regenerates VolocalTests/Resources/prompt-golden.json: the prompts and remote request bodies PromptUnchangedTests compares, as main
# built them BEFORE the C03 budget work (default commit 4dfb9eef). A throwaway worktree is checked out at that commit, gets
# `Volocal/LLM/PromptAssembly.swift` (the window, fitter and template steps of `LocalLlamaProvider.run`, moved out unchanged: at that
# commit they are inline in `run`, byte for byte) and the test body with its counting block replaced by a plain per-message count, and the
# body is run in that worktree's own Simulator. The worktree and its Simulator are removed afterwards.
#   scripts/make-prompt-golden.sh [commit]
set -euo pipefail
LANE="$(cd "$(dirname "$0")/.." && pwd)"
COMMIT="${1:-4dfb9eef}"
TMP="$(mktemp -d "${TMPDIR:-/tmp}/golden.XXXXXX")"; GW="$TMP/gw"
cleanup() { (cd "$GW" 2>/dev/null && scripts/sim.sh delete >/dev/null 2>&1) || true; git -C "$LANE" worktree remove --force "$GW" 2>/dev/null || true; git -C "$LANE" worktree prune; rm -rf "$TMP"; }
trap cleanup EXIT
git -C "$LANE" worktree add -q --detach "$GW" "$COMMIT"
if [ -d "$LANE/build/DerivedData/SourcePackages" ]; then
  mkdir -p "$GW/build/DerivedData" && cp -cR "$LANE/build/DerivedData/SourcePackages" "$GW/build/DerivedData/"
fi
[ -d "$LANE/build/audio" ] && cp -cR "$LANE/build/audio" "$GW/build/" 2>/dev/null || true
[ -d "$LANE/build/dev-models" ] && cp -cR "$LANE/build/dev-models" "$GW/build/" 2>/dev/null || true
cp "$LANE/Volocal/LLM/PromptAssembly.swift" "$GW/Volocal/LLM/"
python3 -I - "$LANE" "$GW" "$TMP/out.json" <<'PY'
import sys
lane,gw,out=sys.argv[1:4]
s=open(f"{lane}/VolocalTests/PromptUnchangedTests.swift").read()
a=s.index("    // BEGIN-COUNTING"); b=s.index("    // END-COUNTING")
s=s[:a]+"""    // BEGIN-COUNTING
    static func counts(_ messages: [ChatMessage], imageTokens: (ChatMessage) -> Int) async -> [Int] {
        messages.map { count($0.content) + imageTokens($0) }
    }
"""+s[b:]
open(f"{gw}/VolocalTests/PromptUnchangedTests.swift","w").write(s)
open(f"{gw}/VolocalTests/GoldenWriter.swift","w").write(f'''import XCTest
@testable import Volocal
@MainActor
final class GoldenWriter: XCTestCase {{
    func testWrite() async throws {{
        let got = await PromptUnchangedTests.prompts()
        try JSONSerialization.data(withJSONObject: got, options: [.sortedKeys, .prettyPrinted]).write(to: URL(fileURLWithPath: "{out}"))
    }}
}}
''')
PY
(cd "$GW" && xcodegen generate >/dev/null && VOLOCAL_TARGET=sim scripts/device.sh test -only-testing:VolocalTests/GoldenWriter)
cp "$TMP/out.json" "$LANE/VolocalTests/Resources/prompt-golden.json"
echo "prompt-golden.json regenerated at $COMMIT"
