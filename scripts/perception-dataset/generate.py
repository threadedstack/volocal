"""Perception always-on training examples. Stages (run with python3 -I generate.py <stage> ...):
  profiles <out.json>            users, lives and line banks written by the Mac's 9B
  scenes <profiles.json> <dir>   plan every scene, write its specs (specs.json) for the renderer
  render <dir>                   the app's own SituationReport / MemoryBlock / ReflectionPrompt render the specs (xcodebuild test, Simulator)
  answers <dir>                  the 9B writes and the validators check the spoken answers, tool rounds and follow-ups
  reflect <dir>                  the 9B drafts the reflection outputs, validated
  assemble <dir> <out-dir>       the five files + README
  check <out-dir>                counts per label and reason
"""
import json, os, sys
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

if __name__ == "__main__":
    stage = sys.argv[1]
    if stage == "profiles":
        import profiles
        profiles.run(sys.argv[2])
    elif stage == "v2":
        import judge
        judge.v2(*sys.argv[2:4])
    elif stage == "v3":
        import topup
        topup.v3(*sys.argv[2:5])
    elif stage == "addon-finish":
        import addon
        addon.finish(*sys.argv[2:4])
    elif stage == "readme":
        import check
        check.readme(*sys.argv[2:])
    else:
        mod = __import__(stage)
        mod.run(*sys.argv[2:])
