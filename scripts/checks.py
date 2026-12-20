#!/usr/bin/env python3
"""Change-based test/validation selection.

A check runs ONLY if the code it depends on changed since its last recorded pass.

Checks:
  test:<Suite>   an XCTestCase class in VolocalTests/ (roots = its test file)
  val:<name>     validation/<name>.sh (roots = the script + paths listed on '# covers:' header lines)

Dependencies = transitive closure over Swift files via referenced type/global names
(file A depends on file B if A mentions a name B declares/extends), starting from the roots,
plus global inputs (project.yml, test Resources). Fingerprint = sha256 of (path, content hash)
of every file in the closure. A pass is recorded in validation/passes/<check>.fp (tracked in git).

  checks.py stale [tests|validations|all]   list checks whose fingerprint != last pass
  checks.py record <check>...               record current fingerprint as passed
  checks.py deps <check>                    show dependency closure
  checks.py fp <check>
"""
import hashlib, os, re, subprocess, sys

ROOT = subprocess.check_output(['git', 'rev-parse', '--show-toplevel'], text=True).strip()
PASSES = os.path.join(ROOT, 'validation', 'passes')
GLOBAL = ['project.yml']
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

def closure(roots, g):
    srcs, decl, toks = g
    seen, stack = set(), [r for r in roots if r.endswith('.swift')]
    while stack:
        f = stack.pop()
        if f in seen or f not in toks:
            continue
        seen.add(f)
        for t in toks[f]:
            for d in decl.get(t, ()):
                if d not in seen and not d.startswith('VolocalTests/') or d in roots:
                    stack.append(d)
    return seen

def suites():
    out = {}
    for f in files('VolocalTests', '.swift'):
        for m in re.finditer(r'class\s+(\w+)\s*:\s*XCTestCase', read(f)):
            out['test:' + m.group(1)] = f
    return out

def validations():
    return {'val:' + os.path.basename(f)[:-3]: f for f in files('validation', '.sh')}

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
    return sorted(closure(sw, g) | set(other) | {x for x in GLOBAL if os.path.exists(os.path.join(ROOT, x))})

def fp(check, g):
    h = hashlib.sha256()
    for f in deps(check, g):
        h.update(f.encode()); h.update(b'\0')
        h.update(hashlib.sha256(open(os.path.join(ROOT, f), 'rb').read()).digest())
    return h.hexdigest()

def recorded(check):
    p = os.path.join(PASSES, check.replace(':', '_') + '.fp')
    return open(p).read().strip() if os.path.exists(p) else None

def main():
    a = sys.argv[1:]
    if not a: print(__doc__); sys.exit(1)
    g = graph()
    if a[0] == 'stale':
        kind = a[1] if len(a) > 1 else 'all'
        names = []
        if kind in ('tests', 'all'): names += sorted(suites())
        if kind in ('validations', 'all'): names += sorted(validations())
        for n in names:
            if fp(n, g) != recorded(n): print(n)
    elif a[0] == 'record':
        os.makedirs(PASSES, exist_ok=True)
        for n in a[1:]:
            with open(os.path.join(PASSES, n.replace(':', '_') + '.fp'), 'w') as h: h.write(fp(n, g) + '\n')
            print('recorded', n)
    elif a[0] == 'deps':
        print('\n'.join(deps(a[1], g)))
    elif a[0] == 'fp':
        print(fp(a[1], g))
    else:
        print(__doc__); sys.exit(1)

main()
