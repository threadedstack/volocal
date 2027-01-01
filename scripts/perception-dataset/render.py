"""Stage `render`: the app's own SituationReport, MemoryBlock and ReflectionPrompt write every report, memory block and reflection input.
Runs VolocalTests/PerceptionDatasetRenderTests in this worktree's Simulator with the specs and the output path in the environment."""
import json, os, subprocess, sys

ROOT = os.path.abspath(os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", ".."))


def run(workdir):
    workdir = os.path.abspath(workdir)
    out = os.path.join(workdir, "rendered.json")
    if os.path.exists(out):
        os.remove(out)
    env = dict(os.environ, VOLOCAL_TARGET="sim", TEST_RUNNER_VOLOCAL_DATASET_SPECS=os.path.join(workdir, "specs.json"), TEST_RUNNER_VOLOCAL_DATASET_OUT=out)
    r = subprocess.run(["scripts/device.sh", "test", "-only-testing:VolocalTests/PerceptionDatasetRenderTests"], cwd=ROOT, env=env, capture_output=True, text=True)
    print(r.stdout[-1500:])
    if not os.path.exists(out):
        sys.exit("render produced no output: see build/logs/test.log")
    d = json.load(open(out))
    print("rendered: %d reports, %d reflection inputs, %d memory blocks" % (len(d["reports"]), len(d["reflections"]), len(d["memories"])))
