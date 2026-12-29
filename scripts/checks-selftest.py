#!/usr/bin/env python3
"""Self-test of scripts/checks.py on a synthetic repo in a temp dir (no phone, no simulator, not the real repo). Exits non-zero on failure."""
import importlib.util, os, subprocess, sys, tempfile, shutil

tmp = tempfile.mkdtemp(prefix='checks-selftest-')
os.environ['CHECKS_ROOT'] = tmp
spec = importlib.util.spec_from_file_location('checks', os.path.join(os.path.dirname(os.path.abspath(__file__)), 'checks.py'))
ck = importlib.util.module_from_spec(spec); spec.loader.exec_module(ck)
fails = []

def w(path, text):
    p = os.path.join(tmp, path); os.makedirs(os.path.dirname(p), exist_ok=True)
    with open(p, 'w') as h: h.write(text)

def fp(check):
    ck._CACHE.clear(); ck._VALIDATIONS = None
    return ck.fp(check, ck.graph())

def expect(name, ok):
    print(('PASS ' if ok else 'FAIL ') + name)
    if not ok: fails.append(name)

ENGINE = '''import Foundation
/// The engine.
final class Engine {
    var count = 0
    var cache: [String] = []
    func start() { prepare() }
    func prepare() { deep() }
    func deep() { print("deep v1") }
    func unused() { print("unused v1") }
    func other() -> Int { 1 }
    private func hidden() { deep() }
}
struct Box { var a = 1 }
struct Unused { var z = 1 }
func freeFn() {}
'''
HARNESS = '''#if DEBUG
enum HarnessCommandsX {
    static func install(pipeline: Engine) {
        let h = Harness.shared
        HarnessCommandsY.install(pipeline: pipeline)
        h.register("alpha") { args in
            pipeline.start()
            return ["a": 1]
        }
        h.register("beta") { args in
            return ["b": pipeline.other()]
        }
        h.registerState("gamma") { 3 }
    }
}
#endif
'''
TEST = '''import XCTest
final class EngineTests: XCTestCase {
    func testStart() { Engine().start(); _ = Box().a }
}
final class LonelyTests: XCTestCase {
    func testNothing() { XCTAssertTrue(true) }
}
'''
def build():
    shutil.rmtree(tmp); os.makedirs(tmp)
    w('Volocal/Engine.swift', ENGINE); w('Volocal/Debug/HarnessCommandsX.swift', HARNESS); w('VolocalTests/EngineTests.swift', TEST)
    w('validation/v1.sh', '#!/bin/bash\n# covers: Volocal/Engine.swift Volocal/Debug/HarnessCommandsX.swift\nD=scripts/device.sh\n$D cmd alpha\n')
    w('validation/v2.sh', '#!/bin/bash\n# covers: Volocal/Engine.swift Volocal/Debug/HarnessCommandsX.swift\nD=scripts/device.sh\n$D cmd beta\n')
    w('validation/v3.sh', '#!/bin/bash\n# covers: Volocal/Engine.swift Volocal/Debug/HarnessCommandsX.swift\nD=scripts/device.sh\nname=alpha\n$D cmd "$name"\n')
    w('validation/passes/.keep', '')
    for c in (['git', 'init', '-q'], ['git', 'add', '-A'], ['git', '-c', 'user.name=t', '-c', 'user.email=t@t', 'commit', '-qm', 'init']): subprocess.run(c, cwd=tmp, check=True)

def edit(path, a, b):
    t = open(os.path.join(tmp, path)).read(); assert a in t, a
    w(path, t.replace(a, b, 1))

E, H = 'Volocal/Engine.swift', 'Volocal/Debug/HarnessCommandsX.swift'
try:
    build()
    T = 'test:EngineTests'
    base = fp(T)
    edit(E, 'final class Engine {', '// a new comment\nfinal class Engine { /* inline */')
    expect('comment-only edit: not stale', fp(T) == base)
    edit(E, 'func other() -> Int { 1 }', 'func other()   ->   Int {\n        1\n    }')
    expect('formatting-only edit: not stale', fp(T) == base)
    edit(E, 'print("unused v1")', 'print("unused v2")')
    expect('body edit of an unused member: not stale', fp(T) == base)
    edit(E, 'print("deep v1")', 'print("deep v2")')
    f2 = fp(T)
    expect('body edit of a member reached only through other used members (start -> prepare -> deep): stale', f2 != base)
    base = f2
    edit(E, 'func start() { prepare() }', 'func start() { prepare(); count += 1 }')
    expect('body edit of a used member: stale', fp(T) != base)
    base = fp(T)
    edit(E, 'struct Unused { var z = 1 }', 'struct Unused { var z = 1; var y = 2 }')
    expect('new stored property in an unused type: not stale', fp(T) == base)
    edit(E, 'struct Box { var a = 1 }', 'struct Box { var a = 1; var b = 2 }')
    expect('new stored property in a used struct: stale', fp(T) != base)
    base = fp(T)
    edit(E, 'final class Engine {', 'final class Engine {\n    var pool = Pool()')
    expect('new stored property with an initializer call in a used type: stale', fp(T) != base)
    base = fp(T)
    edit(E, 'final class Engine {', 'final class Engine {\n    var plain = 0')
    expect('new plain stored property (literal default) nothing used reads: not stale', fp(T) == base)
    edit(E, 'var count = 0', 'var count = 5')
    expect('changed default of a stored property a used member reads: stale', fp(T) != base)
    base = fp(T)
    edit(E, 'func start() { prepare(); count += 1 }', 'func start() { prepare(); count += 1 }\n    init() { deep() }')
    expect('an init added to a used type: stale', fp(T) != base)
    w('Volocal/Lonely.swift', 'class Bad {\n func x() {\n')
    w('VolocalTests/LonelyTests.swift', 'import XCTest\nfinal class BadTests: XCTestCase { func testB() { Bad().x() } }\n')
    ck._CACHE.clear()
    B = 'test:BadTests'; b0 = fp(B)
    w('Volocal/Lonely.swift', 'class Bad {\n func x() {\n print(1)\n')
    expect('an unparseable file falls back to the whole file: any edit is stale', fp(B) != b0)
    # harness: only the checks whose script calls the command
    build()
    v1, v2 = fp('val:v1'), fp('val:v2')
    edit(H, 'return ["a": 1]', 'return ["a": 2]')
    expect('edit in the alpha command block: the script calling alpha is stale', fp('val:v1') != v1)
    expect('edit in the alpha command block: the script calling beta is not', fp('val:v2') == v2)
    v2 = fp('val:v2')
    edit(H, 'return ["b": pipeline.other()]', 'return ["b": pipeline.other() + 1]')
    expect('edit in the beta command block: beta script stale', fp('val:v2') != v2)
    v1 = fp('val:v1')
    edit(H, 'HarnessCommandsY.install(pipeline: pipeline)', 'HarnessCommandsZ.install(pipeline: pipeline)')
    expect('edit of a setup call (X.install) nothing uses: not stale', fp('val:v1') == v1)
    edit(H, 'let h = Harness.shared', 'let h = Harness.other')
    expect('edit of the shared local the blocks use (h): stale', fp('val:v1') != v1)
    v3 = fp('val:v3'); edit(E, 'func unused() { print("unused v1") }', 'func unused() { print("unused v9") }')
    expect('a script with a variable command name uses its covers whole: any code edit is stale', fp('val:v3') != v3)
    # records: line 1 is the comparison value; the unit lines follow
    ck._CACHE.clear(); g = ck.graph()
    cur = ck.fp(T, g)
    open(ck.rec_path(T), 'w').write(ck.rec_text(ck.entries(T, g)))
    lines = open(ck.rec_path(T)).read().splitlines()
    expect('record line 1 is the fingerprint, line 2 v2, then unit lines', lines[0] == cur and lines[1] == 'v2' and ' :: ' in lines[2] and ck.recorded(T) == cur)
    edit(E, 'print("deep v2")', 'print("deep v3")') if 'deep v2' in open(os.path.join(tmp, E)).read() else edit(E, 'print("deep v1")', 'print("deep v3")')
    ck._CACHE.clear(); g = ck.graph()
    import io, contextlib
    buf = io.StringIO()
    with contextlib.redirect_stdout(buf): ck.why(T, g)
    expect('why names the changed unit', 'Engine.deep' in buf.getvalue() and 'changed' in buf.getvalue())
    # migrate: an old whole-file record verified at HEAD is rewritten; a second run changes nothing
    subprocess.run(['git', 'add', '-A'], cwd=tmp, check=True); subprocess.run(['git', '-c', 'user.name=t', '-c', 'user.email=t@t', 'commit', '-qm', 'c2'], cwd=tmp, check=True)
    ck.set_root(tmp, static=True); g = ck.graph(); old = ck.fp_old('val:v2', g)
    open(ck.rec_path('val:v2'), 'w').write(old + '\n'); open(ck.rec_path('val:v1', True), 'w').write('0' * 64 + '\n')
    ck.set_root(tmp)
    with contextlib.redirect_stdout(io.StringIO()): ck.migrate()
    after = {n: open(os.path.join(ck.PASSES, n)).read() for n in os.listdir(ck.PASSES)}
    expect('migrate rewrites a record whose old fingerprint verifies (unit lines, line 1 = new fp)', after['val_v2.fp'].splitlines()[1] == 'v2' and after['val_v2.fp'].splitlines()[0] == fp('val:v2'))
    expect('migrate leaves a record that does not verify untouched', after['val_v1.sim.fp'] == '0' * 64 + '\n')
    with contextlib.redirect_stdout(io.StringIO()): ck.migrate()
    again = {n: open(os.path.join(ck.PASSES, n)).read() for n in os.listdir(ck.PASSES)}
    expect('migrate is idempotent', again == after)
finally:
    shutil.rmtree(tmp, ignore_errors=True)
if fails: print('FAILED:', *fails, sep='\n  '); sys.exit(1)
print('all checks.py self-tests passed')
