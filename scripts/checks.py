#!/usr/bin/env python3
"""Change-based test/validation selection.

A check runs ONLY if the code it depends on changed since its last recorded pass.

Checks:
  test:<Suite>   an XCTestCase class in VolocalTests/ (roots = its test file)
  val:<name>     validation/<name>.sh (a `# per-model: <cmd>` header makes one check val:<name>@<key> per printed key) (roots = the script + paths listed on '# covers:' header lines)

Dependencies = the code the check itself tests, NOT a transitive closure (user: run only checks whose code
changed; a closure made every check depend on the whole app, so every feature re-ran every check):
  test:  its test file + the Swift files declaring names it mentions directly (one level) + test Resources
  val:   the script + exactly the paths on its '# covers:' lines Fingerprint = sha256 of (path, content hash)
of every file in the closure. A pass is recorded in validation/passes/<check>.fp (iPhone) or <check>.sim.fp (Simulator), tracked in git.

Target (where a check may run during development):
  test suite:  a line `// target: sim` in the comment block directly above its class      validation: a header line `# target: sim`
  Anything without the tag is `device` (iPhone only). A sim-tagged check needs no model, real audio,
  thermal/memory pressure, lock state or performance numbers. It runs in each lane's own simulator. A
  device pass also counts as a sim pass. Every check, sim-tagged or not, must pass ON THE IPHONE at the
  wave gate (--target gate).

  checks.py stale [tests|validations|all] [--target device|sim|gate]
        device (default): device-tagged checks whose fingerprint != last iPhone pass
        sim:              sim-tagged checks whose fingerprint != last Simulator or iPhone pass
        gate:             ALL checks whose fingerprint != last iPhone pass
  checks.py record [--sim] <check>...       record current fingerprint as passed (on the iPhone, or --sim)
  checks.py target <check>                  print sim|device
  checks.py deps <check>                    show the files a check depends on
  checks.py fp <check>
"""
import hashlib, json, os, re, subprocess, sys

ROOT = subprocess.check_output(['git', 'rev-parse', '--show-toplevel'], text=True).strip()
PASSES = os.path.join(ROOT, 'validation', 'passes')
GLOBAL = []  # project.yml is not a code input: settings-only edits must not re-run every check
DECL = re.compile(r'^\s*(?:@\w+(?:\([^)]*\))?\s+)*(?:(?:public|private|fileprivate|internal|open|final|static|nonisolated|indirect)\s+)*'
                  r'(?:class|struct|enum|actor|protocol|typealias|extension|func|let|var)\s+([A-Za-z_]\w*)', re.M)
TOKEN = re.compile(r'[A-Za-z_]\w*')

def files(sub, ext):
    out = subprocess.check_output(['git', 'ls-files', '-co', '--exclude-standard', '--', sub], cwd=ROOT, text=True).split()
    return [f for f in out if f.endswith(ext) and os.path.exists(os.path.join(ROOT, f))]

def read(f):
    with open(os.path.join(ROOT, f), encoding='utf-8', errors='replace') as h:
        return h.read()

def strip_comments(s):
    s = re.sub(r'/\*.*?\*/', ' ', s, flags=re.S)
    return re.sub(r'//[^\n]*', ' ', s)

TYPE_DECL = re.compile(r'^(?P<ind>[ \t]*)(?P<mods>(?:@\w+(?:\([^)]*\))?\s+)*(?:(?:public|private|fileprivate|internal|open|final|indirect|nonisolated)\s+)*)'
                       r'(?P<kind>class|struct|enum|actor|protocol|typealias|extension|func|let|var)\s+(?P<name>[A-Za-z_]\w*)', re.M)

def graph():
    srcs = files('Volocal', '.swift') + files('VolocalTests', '.swift')
    types, exts, toks = {}, {}, {}
    for f in srcs:
        body = strip_comments(read(f))
        toks[f] = set(TOKEN.findall(body))
        for m in TYPE_DECL.finditer(body):
            kind, name, mods, ind = m['kind'], m['name'], m['mods'], m['ind']
            if 'private' in mods:          # private/fileprivate: invisible to other files
                continue
            if kind == 'extension':
                exts.setdefault(name, set()).add(f)
            elif kind in ('func', 'let', 'var'):
                if ind == '' and len(name) >= 3:   # top-level globals only
                    types.setdefault(name, set()).add(f)
            else:
                types.setdefault(name, set()).add(f)
    # Extensions count only for project-declared types (not String/Array/...).
    decl = {n: set(fs) | exts.get(n, set()) for n, fs in types.items()}
    return srcs, decl, toks

def direct(roots, g):
    """Roots plus the project Swift files declaring a name the roots mention (one level, not transitive)."""
    srcs, decl, toks = g
    seen = {r for r in roots if r.endswith('.swift')}
    for f in list(seen):
        for t in toks.get(f, ()):
            seen |= {d for d in decl.get(t, ()) if not d.startswith('VolocalTests/')}
    return seen

def suites():
    out = {}
    for f in files('VolocalTests', '.swift'):
        body = read(f)
        for m in re.finditer(r'class\s+(\w+)\s*:\s*XCTestCase', body):
            before = body[:m.start()]   # skip suites compiled only with an opt-in flag (#if LIVE): never built by default
            if before.rfind('#if LIVE') > before.rfind('#endif'): continue
            out['test:' + m.group(1)] = f
    return out

_VALIDATIONS = None

def _scope():
    """validation/scope.json: for a `# per-model:` script, the only keys that exist (the user can narrow a script's models; absent = all)."""
    p = os.path.join(ROOT, 'validation', 'scope.json')
    return {k: v for k, v in json.load(open(p)).items() if not k.startswith('_')} if os.path.exists(p) else {}

def validations():
    """validation/<name>.sh is check `val:<name>`. A script with a header `# per-model: <command>` runs once per model: the command (run
    from the repo root) prints the model keys, and each key is its own check `val:<name>@<key>`, passed and recorded separately; the script
    gets the key as its first argument. Computed once per process."""
    global _VALIDATIONS
    if _VALIDATIONS is not None: return _VALIDATIONS
    out = {}
    for f in files('validation', '.sh'):
        name = os.path.basename(f)[:-3]
        m = re.search(r'^# per-model:\s*(.+)$', read(f), re.M)
        if not m:
            out['val:' + name] = f
            continue
        try:
            keys = subprocess.check_output(m.group(1), shell=True, cwd=ROOT, text=True, stderr=subprocess.STDOUT).split()
        except (subprocess.CalledProcessError, OSError) as e:
            sys.exit(f"{f}: the '# per-model:' command failed ({m.group(1)}): {getattr(e, 'output', e)}")
        scope = _scope().get(name)
        for key in keys:
            if scope is not None and key not in scope: continue
            out['val:%s@%s' % (name, key)] = f
    _VALIDATIONS = out
    return out

def roots_for(check):
    if check.startswith('test:'):
        f = suites().get(check)
        if not f: sys.exit(f'unknown suite {check}')
        return [f], [f] + files('VolocalTests/Resources', '')
    f = validations().get(check)
    if not f: sys.exit(f'unknown validation {check}')
    covers = []
    for line in read(f).splitlines():
        if line.startswith('# covers:'):
            covers += line.split(':', 1)[1].split()
    if not covers:
        sys.exit(f'{f} has no "# covers:" header')
    sw, other = [], [f]
    for c in covers:
        matched = files(c, '')
        if not matched: sys.exit(f'{f}: covers path matches nothing: {c}')
        sw += [m for m in matched if m.endswith('.swift')]
        other += [m for m in matched if not m.endswith('.swift')]
    return sw, other

def deps(check, g):
    sw, other = roots_for(check)
    code = direct(sw, g) if check.startswith('test:') else set(sw)
    return sorted(code | set(other) | {x for x in GLOBAL if os.path.exists(os.path.join(ROOT, x))})

def fp(check, g):
    h = hashlib.sha256()
    for f in deps(check, g):
        h.update(f.encode()); h.update(b'\0')
        h.update(hashlib.sha256(open(os.path.join(ROOT, f), 'rb').read()).digest())
    return h.hexdigest()

def recorded(check, sim=False):
    p = os.path.join(PASSES, check.replace(':', '_') + ('.sim.fp' if sim else '.fp'))
    return open(p).read().strip() if os.path.exists(p) else None

def target(check):
    if check.startswith('test:'):
        f = suites().get(check)
        if not f: sys.exit(f'unknown suite {check}')
        lines = read(f).splitlines()
        for i, l in enumerate(lines):
            if re.search(r'class\s+%s\s*:\s*XCTestCase' % re.escape(check[5:]), l):
                j = i - 1   # walk up through the comment/attribute block right above the class
                while j >= 0 and re.match(r'\s*(//|@|$)', lines[j]):
                    if re.match(r'\s*// target: sim\b', lines[j]): return 'sim'
                    if lines[j].strip() == '': break
                    j -= 1
                return 'device'
        return 'device'
    f = validations().get(check)
    if not f: sys.exit(f'unknown validation {check}')
    return 'sim' if re.search(r'^# target: sim\b', read(f), re.M) else 'device'

def opt(a, name, default=None):
    if name in a:
        i = a.index(name); v = a[i + 1] if i + 1 < len(a) else default; del a[i:i + 2]; return v
    return default

def main():
    a = sys.argv[1:]
    if not a: print(__doc__); sys.exit(1)
    g = graph()
    if a[0] == 'stale':
        tgt = opt(a, '--target', 'device')
        if tgt not in ('device', 'sim', 'gate'): sys.exit(f'bad --target {tgt}')
        kind = a[1] if len(a) > 1 else 'all'
        names = []
        if kind in ('tests', 'all'): names += sorted(suites())
        if kind in ('validations', 'all'): names += sorted(validations())
        for n in names:
            cur = fp(n, g)
            if tgt == 'gate':
                if cur != recorded(n): print(n)
            elif target(n) == tgt:
                if cur != recorded(n) and not (tgt == 'sim' and cur == recorded(n, sim=True)): print(n)
    elif a[0] == 'record':
        sim = '--sim' in a
        if sim: a.remove('--sim')
        os.makedirs(PASSES, exist_ok=True)
        for n in a[1:]:
            with open(os.path.join(PASSES, n.replace(':', '_') + ('.sim.fp' if sim else '.fp')), 'w') as h: h.write(fp(n, g) + '\n')
            print('recorded', n, '(simulator)' if sim else '(iPhone)')
    elif a[0] == 'target':
        print(target(a[1]))
    elif a[0] == 'deps':
        print('\n'.join(deps(a[1], g)))
    elif a[0] == 'excluded':   # keys a `# per-model:` command prints that validation/scope.json leaves out, as build/failed-checks names them (`<script>@<key>`)
        inside = set(validations())
        for f in files('validation', '.sh'):
            m = re.search(r'^# per-model:\s*(.+)$', read(f), re.M)
            if not m: continue
            name = os.path.basename(f)[:-3]
            for key in subprocess.check_output(m.group(1), shell=True, cwd=ROOT, text=True).split():
                if 'val:%s@%s' % (name, key) not in inside: print('%s@%s' % (name, key))
    elif a[0] == 'fp':
        print(fp(a[1], g))
    else:
        print(__doc__); sys.exit(1)

main()
