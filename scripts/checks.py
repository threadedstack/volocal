#!/usr/bin/env python3
"""Change-based test/validation selection.

A check runs ONLY if the code it uses changed since its last recorded pass.

Checks:
  test:<Suite>   an XCTestCase class in VolocalTests/ (roots = its test file)
  val:<name>     validation/<name>.sh (a `# per-model: <cmd>` header makes one check val:<name>@<key> per printed key) (roots = the script + paths listed on '# covers:' header lines)

What a check uses (declaration level, not whole files):
  Every Swift file is split into declarations (units): each member of a type/extension (func, init, deinit, subscript, computed var/let,
  nested type) and each top-level func/var/let. A type's header unit holds its declaration line plus its stored properties, enum cases and
  typealiases. Everything else in the file (imports, #if lines, stray code) is the file's `rest` unit, always part of the fingerprint. A unit's
  hash ignores comments and whitespace, so comment-only and formatting-only edits change nothing. A file that cannot be split (unbalanced
  braces) is one unit.
  Files: test: its test file + the Swift files declaring names it mentions (one level) + test Resources. val: the script + the paths on its
  '# covers:' lines + the scripts/libs it sources or runs (source, ., bash, python3: one level).
  Used units, by NAME over those files only: a unit is used when its declared name is among the identifier tokens collected so far; a used unit
  adds its own tokens, until nothing new is added. A member used makes its type header used; a used type header uses the members that run
  without being named (init, deinit, subscript, operators, override/@objc members, wrappedValue, body, description, ... and every member of a
  type conforming to *Delegate/*DataSource/*Representable/...). Same names in different types all count (over-inclusion is fine, under-inclusion is not).
  Seeds: test: all tokens of the test file (the whole test file counts). val: every harness command the script (and the files it follows) can
  invoke: the h.register("<name>") block in Volocal/Debug is a unit and its tokens are the seeds, plus dotted/underscore ids the script names
  (settings keys, UI ids); `state` also uses every registerState unit. A script with no resolvable command, or with a variable command name,
  uses its covers Swift files whole.
  Fingerprint = sha256 of (path, unit id, unit hash) of the used units + `rest` of each Swift file, and (path, hash) of every other file.
A pass is recorded in validation/passes/<check>.fp (iPhone) or <check>.sim.fp (Simulator), tracked in git. Line 1 is the fingerprint (the only
line compared); line 2 is `v2`; the following lines `unit-hash  path :: unit` say what the pass covered (checks.py why).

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
  checks.py units <check>                   show the units (path :: unit) a check uses
  checks.py why [--sim] <check>             for a stale check: the units/files that differ from the recorded pass
  checks.py fp <check>
  checks.py migrate                         rewrite old whole-file records as unit records (verified against the tree of the commit that recorded them)
"""
import bisect, functools, hashlib, json, os, re, shutil, subprocess, sys, tempfile

GIT_ROOT = subprocess.check_output(['git', 'rev-parse', '--show-toplevel'], text=True, cwd=os.path.dirname(os.path.abspath(__file__))).strip() if not os.environ.get('CHECKS_ROOT') else os.environ['CHECKS_ROOT']
ROOT = GIT_ROOT          # the tree the checks are computed over (migrate points it at an extracted commit)
PASSES = os.path.join(GIT_ROOT, 'validation', 'passes')
STATIC = False           # migrate: a record name alone names its script (no `# per-model:` command is run)
GLOBAL = []  # project.yml is not a code input: settings-only edits must not re-run every check
TOKEN = re.compile(r'[A-Za-z_]\w*')
_CACHE = {}              # per-process: parsed Swift files by (root, path), harness registry, validations

def set_root(r, static=False):
    global ROOT, STATIC, _VALIDATIONS
    ROOT, STATIC, _VALIDATIONS = r, static, None
    _CACHE.clear()

def files(sub, ext):
    k = (ROOT, 'files', sub)
    if k not in _CACHE: _CACHE[k] = _files(sub)
    return [f for f in _CACHE[k] if f.endswith(ext)]

def _files(sub):
    if os.path.exists(os.path.join(ROOT, '.git')):
        out = subprocess.check_output(['git', 'ls-files', '-co', '--exclude-standard', '--', sub], cwd=ROOT, text=True).split()
    else:
        p = os.path.join(ROOT, sub); out = []
        if os.path.isfile(p): out = [sub]
        for d, _, fs in os.walk(p) if os.path.isdir(p) else ():
            out += [os.path.relpath(os.path.join(d, f), ROOT) for f in fs]
    return [f for f in out if os.path.exists(os.path.join(ROOT, f))]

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

def val_file(check):
    if STATIC:   # a record name already says which script (and key) it is
        f = 'validation/%s.sh' % check[4:].split('@')[0]
        return f if os.path.exists(os.path.join(ROOT, f)) else None
    return validations().get(check)

def roots_for(check):
    if check.startswith('test:'):
        f = suites().get(check)
        if not f: sys.exit(f'unknown suite {check}')
        return [f], [f] + files('VolocalTests/Resources', '')
    f = val_file(check)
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

# ---- the previous whole-file scheme (kept: migrate verifies old records with it) ----
def deps_old(check, g):
    sw, other = roots_for(check)
    code = direct(sw, g) if check.startswith('test:') else set(sw)
    return sorted(code | set(other) | {x for x in GLOBAL if os.path.exists(os.path.join(ROOT, x))})

def fp_old(check, g):
    h = hashlib.sha256()
    for f in deps_old(check, g):
        h.update(f.encode()); h.update(b'\0')
        h.update(hashlib.sha256(open(os.path.join(ROOT, f), 'rb').read()).digest())
    return h.hexdigest()

# ---- Swift declaration splitter ----
class ParseFail(Exception): pass

BLOCK_RE = re.compile(r'/\*|\*/')
CODE_RE = re.compile(r'//|/\*|#*"""|#*"')
INTERP_RE = re.compile(r'//|/\*|#*"""|#*"|[()]')
LIT_SHAPE = re.compile(r'^(?:[A-Za-z]\w*(?:[.:-]\w+)+|[A-Za-z]+_\w+)$')

@functools.lru_cache(maxsize=None)
def _pat(esc, close): return re.compile(re.escape(esc) + '|' + re.escape(close))

def scan(text):
    """-> clean (comments blanked), mask (comments and strings blanked: for braces/keywords), ids (identifier tokens outside strings and in
    interpolations), lits [(pos, literal)] for key-like string literals, interps [(pos, ids)]."""
    n = len(text); clean, mask = list(text), list(text); lits, interps = [], []
    def blank(a, b):
        r = [' ' if c != '\n' else c for c in text[a:b]]; clean[a:b] = r; mask[a:b] = r
    def string(p, dl, hashes, multi):
        cs = p + dl; esc = '\\' + '#' * hashes
        close = ('"""' if multi else '"') + '#' * hashes
        pat = _pat(esc, close); j = cs; plain = True
        while True:
            m = pat.search(text, j)
            if not m: raise ParseFail('unterminated string')
            if m.group() == close:
                if plain and not multi and LIT_SHAPE.match(text[cs:m.start()]): lits.append((p, text[cs:m.start()]))
                mask[p:m.end()] = ['x'] * (m.end() - p); return m.end()
            if text[m.end():m.end() + 1] == '(':
                plain = False; e = code(m.end() + 1, True)
                interps.append((p, TOKEN.findall(''.join(mask[m.end() + 1:e])))); j = e + 1
            else: j = m.end() + 1
    def code(i, interp):
        depth = 1; pat = INTERP_RE if interp else CODE_RE
        while True:
            m = pat.search(text, i)
            if not m:
                if interp: raise ParseFail('unterminated interpolation')
                return n
            s, p = m.group(), m.start()
            if s == '//': e = text.find('\n', p); e = n if e < 0 else e; blank(p, e); i = e
            elif s == '/*':
                j, d = p + 2, 1
                while d:
                    k = BLOCK_RE.search(text, j)
                    if not k: raise ParseFail('unterminated comment')
                    d += 1 if k.group() == '/*' else -1; j = k.end()
                blank(p, j); i = j
            elif s == '(': depth += 1; i = p + 1
            elif s == ')':
                depth -= 1
                if depth == 0: return p
                i = p + 1
            else: i = string(p, len(s), s.count('#'), s.endswith('"""') and len(s) - s.count('#') == 3)
    code(0, False)
    return ''.join(clean), ''.join(mask), lits, interps

MODS = (r'(?:@[\w.]+(?:\([^)]*\))?|public|private(?:\(set\))?|fileprivate|internal|open|final|static|class|lazy|weak|unowned(?:\(\w+\))?|override|mutating|'
        r'nonmutating|convenience|required|dynamic|optional|indirect|nonisolated(?:\(unsafe\))?|prefix|postfix|infix|package|consuming|borrowing|isolated|unsafe)')
KW = re.compile(r'\s*(?P<pre>(?:' + MODS + r'\s+)*)(?P<kind>class|struct|enum|actor|protocol|extension|func|init|deinit|subscript|var|let|case|typealias|associatedtype|'
                r'operator|precedencegroup|macro|import)\b')
PLUMB = re.compile(r'\s*(?:[\w.]+\.)?(?:install\([^)]*\)|registerBuiltins\(\))\s*$')
ATTRS_ONLY = re.compile(r'^\s*(?:@[\w.]+(?:\([^)]*\))?\s*)+$')
CONT_NEXT = re.compile(r'\s*(?:[.?:]|&&|\|\||->|where\b|throws\b|async\b|as\b|==|\?\?)')
REG = re.compile(r'\s*(?:[\w.]+\.)?register(State)?\(\s*"([^"]+)"')
IMPLICIT_NAMES = {'wrappedValue', 'projectedValue', 'callAsFunction', 'body', 'id', 'description', 'debugDescription', 'errorDescription', 'failureReason',
                  'hash', 'encode', 'makeIterator', 'next', 'makeUIView', 'updateUIView', 'makeCoordinator', 'makeBody', 'main', 'sizeThatFits', 'layout',
                  'CodingKeys', 'allCases', 'rawValue', 'value', 'defaultValue', 'reduce', 'prefersLargeContent', 'draw'}
SYNTH = re.compile(r'\b(?:Codable|Encodable|Decodable|Equatable|Hashable|Comparable|RawRepresentable|CaseIterable)\b')
IMPLICIT_CONF = re.compile(r'(?:Delegate|DataSource|Representable|Handler|Observer|Coordinator|Provider)\b|\bNSObject\b|\bXCTestCase\b|\bApp\b|\bScene\b')

class U:
    __slots__ = ('id', 'names', 'kind', 'hash', 'toks', 'hdr', 'implicit', 'members', 'rem', 'cmd', 'path', 'allimpl', 'tkind', 'hash_src', 'private')
    def __init__(s, id, names, kind, text, toks, hdr=None, implicit=False):
        s.id, s.names, s.kind, s.toks, s.hdr, s.implicit = id, names, kind, toks, hdr, implicit
        s.hash = hashlib.sha256(re.sub(r'\s+', ' ', text).strip().encode()).hexdigest()[:16]
        s.members, s.rem, s.cmd, s.path, s.allimpl, s.tkind, s.hash_src, s.private = [], None, None, '', False, '', '', False

class FU:
    """A parsed Swift file: its units, the always-included rest unit, all its tokens. fallback = the whole file as one unit."""
    def __init__(s, path, units, rest, toks, fallback=False):
        s.path, s.units, s.rest, s.toks, s.fallback = path, units, rest, toks, fallback

PRIV = re.compile(r'\bfileprivate\b|\bprivate\b(?!\(set\))')

def collapse(t): return re.sub(r'\s+', ' ', t).strip()

def parse(path, text):
    try: return _parse(path, text)
    except (ParseFail, RecursionError, IndexError):
        toks = set(TOKEN.findall(text))
        u = U(path + '<file>', [], 'file', text, toks); u.path = path
        return FU(path, [u], U(path + '<rest>', [], 'rest', '', set()), toks, True)

def _parse(path, text):
    clean, mask, lits, interps = scan(text)
    match, stack = {}, []
    for m in re.finditer(r'[{}]', mask):
        if m.group() == '{': stack.append(m.start())
        elif not stack: raise ParseFail('unbalanced')
        else: match[stack.pop()] = m.start()
    if stack: raise ParseFail('unbalanced')
    lpos, ipos = [p for p, _ in lits], [p for p, _ in interps]
    def toks(a, b):
        t = set(TOKEN.findall(mask[a:b]))
        for k in range(bisect.bisect_left(lpos, a), bisect.bisect_left(lpos, b)): t.add(lits[k][1])
        for k in range(bisect.bisect_left(ipos, a), bisect.bisect_left(ipos, b)): t.update(interps[k][1])
        return t
    n = len(mask)
    def statements(a, b):
        """[(start, end, first top-level block or None)] of the statements directly inside mask[a:b]."""
        out = []; p = a
        while True:
            while p < b and mask[p] in ' \t\r\n;': p += 1
            if p >= b: return out
            i, pd, blk = p, 0, None
            while i < b:
                c = mask[i]
                if c in '([': pd += 1
                elif c in ')]': pd -= 1
                elif c == '{':
                    k = match[i]
                    if pd == 0 and blk is None: blk = (i, k)
                    i = k
                    if pd == 0:
                        rest = re.match(r'[ \t]*(?:[(.?!,]|else\b|catch\b|where\b|\{)', mask[i + 1:i + 40])
                        if not rest: i += 1; break
                elif pd == 0 and c == ';': break
                elif pd == 0 and c == '\n':
                    seg = mask[p:i].rstrip()
                    if not seg.startswith('#') and (
                        (blk is None and ATTRS_ONLY.match(seg)) or seg[-1:] in tuple(',=+*/&|:.-(') or seg.endswith('->') or CONT_NEXT.match(mask, i, min(b, i + 60))
                        or (blk is None and re.match(r'\s*\{', mask[i:i + 40]) and KW.match(seg) and not re.match(r'\s*(?:var|let|case|typealias|import)\b', seg))): pass
                    else: break
                i += 1
            out.append((p, min(i, b), blk)); p = i if mask[i - 1:i] == '}' else i + 1
        return out
    units, rest_parts, counts = [], [], {}
    def uid(qual, name):
        k = counts.get((qual, name), 0); counts[(qual, name)] = k + 1
        return '%s.%s#%d' % (qual, name, k) if qual else '%s#%d' % (name, k)
    debug = '/Debug/' in path
    def region(a, b, qual, H):
        folded = []   # (text, start, end) of what belongs to the enclosing type's header
        for p, e, blk in statements(a, b):
            mt = mask[p:e]; ct = clean[p:e]
            m = KW.match(mt)
            if not m or mt.lstrip().startswith('#'):
                if H: folded.append((ct, p, e))
                else: rest_parts.append(ct)
                continue
            kind, attrs = m['kind'], m['pre']
            if kind in ('class', 'struct', 'enum', 'actor', 'protocol', 'extension'):
                nm = re.match(r'\s*([A-Za-z_][\w.]*)', clean[p + m.end():e])
                if not nm: raise ParseFail('type name')
                last = nm.group(1).split('.')[-1]
                ob, cb = blk if blk else (e, e)
                h = U(uid(qual, last + '[hdr]'), [last], 'hdr', '', set(), H); h.path = path; h.private = bool(PRIV.search(attrs)); h.tkind = kind; h.hash_src = clean[p:ob]
                if H: H.members.append(h)
                units.append(h)
                f2 = region(ob + 1, cb, (qual + '.' if qual else '') + last, h) if blk else []
                h.allimpl = bool(IMPLICIT_CONF.search(clean[p + m.end() + nm.end():ob])) or '@main' in attrs   # the inheritance list, not the type's own name
                h.implicit = '@main' in attrs
                h.hash = U('', [], '', clean[p:ob] + '\n' + '\n'.join(x[0] for x in f2), set()).hash
                h.toks = toks(p, ob).union(*[toks(x[1], x[2]) for x in f2])
                continue
            if kind in ('var', 'let'):
                pre_body = mt[:blk[0]] if blk else mt
                computed = bool(blk) and not re.search(r'(?<![=!<>])=(?!=)', re.sub(r'\([^)]*\)', '', pre_body))
                nm = re.match(r'\s*(\([^)]*\)|[^:={\n]+)', clean[p + m.end():e])
                names = TOKEN.findall(nm.group(1)) if nm else []
                # A stored property is its own unit (used by name). It also runs whenever its type is used when the type is a struct (memberwise init),
                # conforms to a synthesizing protocol (Codable, Equatable, ...), or the property has a wrapper, is lazy or has an initializer that calls something.
                stored_always = H is not None and not computed and 'static' not in attrs and (H.tkind == 'struct' or bool(SYNTH.search(H.hash_src)) or '@' in attrs
                                or 'lazy' in attrs or '(' in re.sub(r'^[^=]*', '', mt) or '{' in re.sub(r'^[^=]*', '', mt))
                imp = H is not None and ('override' in attrs or '@objc' in attrs or bool(set(names) & IMPLICIT_NAMES) or stored_always)
                u = U(uid(qual, names[0] if names else 'var'), names, 'var', ct, toks(p, e), H, imp); u.path = path; u.private = bool(PRIV.search(attrs))
                units.append(u)
                if H: H.members.append(u)
                continue
            if kind in ('case', 'typealias', 'associatedtype'):
                if not H: rest_parts.append(ct); continue
                folded.append((ct, p, e))
                body = clean[p + m.end():e]
                H.names.extend(TOKEN.findall(re.sub(r'\([^)]*\)|=[^,]*', '', body)) if kind == 'case' else TOKEN.findall(body)[:1])
                continue
            if kind in ('func', 'init', 'deinit', 'subscript'):
                if kind == 'func':
                    nm = re.match(r'\s*([A-Za-z_]\w*|[^\s\w(<]+)', clean[p + m.end():e]); name = nm.group(1) if nm else '?'
                else: name = kind
                named = kind == 'func' and bool(re.match(r'[A-Za-z_]', name))
                imp = H is not None and (not named or 'override' in attrs or '@objc' in attrs or '@IBAction' in attrs or name in IMPLICIT_NAMES)
                u = U(uid(qual, name), [name] if named else [], 'func', ct, toks(p, e), H, imp); u.path = path; u.private = bool(PRIV.search(attrs))
                body = [(s2, e2) for s2, e2, _ in statements(blk[0] + 1, blk[1])] if debug and blk and kind == 'func' and 'register' in ct else []
                regs = [(s2, e2, REG.match(clean[s2:e2])) for s2, e2 in body]
                if any(r for _, _, r in regs):
                    # each h.register("x") statement is its own unit; so is each local helper (let/var/func, found by name); setup calls (X.install(...))
                    # are not used; what is left of the function (its signature, guards, ...) is used whenever one of its commands is
                    cut = []
                    for s2, e2, r in regs:
                        if r:
                            bu = U(uid(qual, '%s:%s' % ('state' if r.group(1) else 'cmd', r.group(2))), [], 'state' if r.group(1) else 'cmd', clean[s2:e2], toks(s2, e2), H)
                            bu.path, bu.cmd = path, r.group(2); cut.append((s2, e2, bu))
                        elif PLUMB.match(clean[s2:e2]): cut.append((s2, e2, None))
                        else:
                            lm = KW.match(mask[s2:e2])
                            if lm and lm['kind'] in ('var', 'let', 'func'):
                                nm = re.match(r'\s*([A-Za-z_]\w*)', clean[s2 + lm.end():e2])
                                if nm:
                                    lu = U(uid(qual, 'local:' + nm.group(1)), [nm.group(1)], 'var', clean[s2:e2], toks(s2, e2), H); lu.path = path
                                    cut.append((s2, e2, lu))
                    last, parts, rt = p, [], set()
                    for s2, e2, _ in cut: parts.append(clean[last:s2]); rt |= toks(last, s2); last = e2
                    parts.append(clean[last:e]); rt |= toks(last, e)
                    u = U(u.id, u.names, 'func', ''.join(parts), rt, H, imp); u.path = path; u.private = bool(PRIV.search(attrs))
                    for _, _, x in cut:
                        if x is None: continue
                        if x.kind in ('cmd', 'state'): x.rem = u
                        units.append(x)
                units.append(u)
                if H: H.members.append(u)
                continue
            if H: folded.append((ct, p, e))   # operator/precedencegroup/macro/import
            else: rest_parts.append(ct)
        return folded
    region(0, n, '', None)
    allt = toks(0, n)
    rest = U(path + '<rest>', [], 'rest', '\n'.join(rest_parts), set())
    return FU(path, units, rest, allt)

def fu(path):
    k = (ROOT, path)
    if k not in _CACHE: _CACHE[k] = parse(path, read(path))
    return _CACHE[k]

def harness():
    """{command name: [units]} and [state units] from every Swift file under Volocal/Debug (cached)."""
    k = (ROOT, '<harness>')
    if k in _CACHE: return _CACHE[k]
    cmds, state = {}, []
    for f in files('Volocal/Debug', '.swift'):
        x = fu(f)
        got = set()
        for u in x.units:
            if u.kind == 'cmd': cmds.setdefault(u.cmd, []).append(u); got.add(u.cmd)
            elif u.kind == 'state': state.append(u)
        for nm in set(re.findall(r'register\(\s*"([^"]+)"', read(f))) - got:   # registered somewhere a statement splitter cannot isolate: the whole file answers
            cmds.setdefault(nm, []).extend(x.units)
    _CACHE[k] = (cmds, state)
    return _CACHE[k]

def closure(fus, seed_toks, seed_units, whole, seed_path=None):
    """Names-based closure over the units of `fus` (list of FU): the set of used units. A private/fileprivate unit is matched only by tokens
    of units in its own file; seed_path is the file the seed tokens come from (a test file)."""
    idx, pidx = {}, {}
    for x in fus:
        for u in x.units:
            for nm in u.names:
                if u.private: pidx.setdefault((x.path, nm), []).append(u)
                else: idx.setdefault(nm, []).append(u)
    used, toks, ptoks, work = set(), set(), set(), []
    def add(ts, path):
        for t in ts:
            if t not in toks: toks.add(t); work.append((t, None))
            if path and (path, t) not in ptoks: ptoks.add((path, t)); work.append((t, path))
    def use(u):
        stack = [u]
        while stack:
            u = stack.pop()
            if u in used: continue
            used.add(u); add(u.toks, u.path)
            if u.hdr is not None: stack.append(u.hdr)
            if u.rem is not None: stack.append(u.rem)
            if u.kind == 'hdr': stack += [m for m in u.members if m.implicit or u.allimpl]
    for x in fus:
        if x.path in whole or x.fallback:
            for u in x.units: use(u)
    for u in seed_units: use(u)
    add(seed_toks, seed_path)
    while work:
        t, path = work.pop()
        for u in (pidx.get((path, t), ()) if path else idx.get(t, ())): use(u)
    return used

def dotted(text):
    """Key-like ids a script names (settings keys, UI ids, command arguments)."""
    return set(re.findall(r'[A-Za-z]\w*(?:[.:-]\w+)+|[A-Za-z]+_\w+', text))

FOLLOW = re.compile(r'(?:\bsource|^\s*\.|\bbash|\bpython3?(?:\s+-\w+)*|\$\()\s*"?(?:\$\{?\w+\}?/)?((?:scripts|validation)/[\w./-]+\.(?:sh|py))', re.M)

def script_files(f):
    """The script plus the scripts/libs it sources or runs (one level)."""
    out = [f]
    for m in FOLLOW.finditer(read(f)):
        p = m.group(1)
        if os.path.exists(os.path.join(ROOT, p)) and p not in out: out.append(p)
    return out

def plan(check, g):
    """-> (swift files whose every unit counts, swift files of the closure, other files whole, seed tokens, seed units)."""
    sw, other = roots_for(check)
    if check.startswith('test:'):
        t = sw[0]
        code = direct(sw, g)
        return {t}, code, set(other), fu(t).toks, [], t
    f = other[0]
    follow = script_files(f)
    text = '\n'.join(re.sub(r'(?m)^\s*#.*$', '', read(p)) for p in follow)
    cmds, state = harness()
    variable = re.search(r'\bcmd\s+["\']?\$(?![@*1-9]|\{[@*1-9]\})', text)
    words = set(TOKEN.findall(text)) & set(cmds)
    cover = set(sw)
    others = set(other) | set(follow)
    if variable or not words:
        return cover, cover, others, set(), [], f
    units = [u for w in words for u in cmds[w]]
    files_ = cover | {u.path for u in units}
    if 'state' in words: units += [u for u in state if u.path in files_]
    return set(), files_, others, dotted(text), units, f

def entries(check, g):
    """[(unit hash, path, unit name)] sorted: the used units + rest of each Swift file, and every other file whole."""
    whole, code, other, st, su, _ = plan(check, g)
    out = []
    xs = [fu(p) for p in sorted(code | whole)]
    seed_toks = set(st)
    if whole and check.startswith('test:'):
        seed_toks |= fu(next(iter(whole))).toks
    used = closure(xs, seed_toks, su, whole, next(iter(whole)) if check.startswith('test:') else None)
    for x in xs:
        for u in x.units:
            if u in used: out.append((u.hash, x.path, u.id))
        out.append((x.rest.hash, x.path, '<rest>'))
    skip = {x.path for x in xs}
    for p in other:
        if p in skip: continue
        out.append((hashlib.sha256(open(os.path.join(ROOT, p), 'rb').read()).hexdigest()[:16], p, '<file>'))
    for p in GLOBAL:
        if os.path.exists(os.path.join(ROOT, p)) and p not in other and p not in skip:
            out.append((hashlib.sha256(open(os.path.join(ROOT, p), 'rb').read()).hexdigest()[:16], p, '<file>'))
    return sorted(out, key=lambda e: (e[1], e[2], e[0]))

def deps(check, g):
    whole, code, other, *_ = plan(check, g)
    return sorted(whole | code | other | {x for x in GLOBAL if os.path.exists(os.path.join(ROOT, x))})

def fp_of(es):
    h = hashlib.sha256()
    for hh, p, u in es: h.update(('%s\0%s\0%s\n' % (p, u, hh)).encode())
    return h.hexdigest()

def fp(check, g): return fp_of(entries(check, g))

def rec_path(check, sim=False): return os.path.join(PASSES, check.replace(':', '_') + ('.sim.fp' if sim else '.fp'))

def recorded(check, sim=False):
    p = rec_path(check, sim)
    if not os.path.exists(p): return None
    with open(p) as h: return h.readline().strip()

def rec_text(es): return fp_of(es) + '\nv2\n' + ''.join('%s  %s :: %s\n' % e for e in es)

def rec_lines(check, sim=False):
    p = rec_path(check, sim)
    return open(p).read().splitlines()[2:] if os.path.exists(p) else None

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

def why(check, g, sim=False):
    old = rec_lines(check, sim)
    if old is None:
        print('%s: no %s record' % (check, 'simulator' if sim else 'iPhone')); return
    es = entries(check, g)
    if fp_of(es) == recorded(check, sim): print('%s: not stale' % check); return
    if not old: print('%s: stale: the record is in the old whole-file format (run checks.py migrate); current files: %s' % (check, ', '.join(sorted({e[1] for e in es})))); return
    cur = {(p, u): h for h, p, u in es}
    rec = {}
    for l in old:
        h, rest = l.split('  ', 1); p, u = rest.split(' :: ', 1); rec[(p, u)] = h
    for k in sorted(set(cur) | set(rec)):
        if k not in rec: print('%s: stale: %s :: %s is now used (added or reached)' % (check, *k))
        elif k not in cur: print('%s: stale: %s :: %s is no longer used (removed or unreached)' % (check, *k))
        elif cur[k] != rec[k]: print('%s: stale: %s :: %s changed' % (check, *k))

def migrate(g_unused=None):
    """Rewrite every old-format record as a unit record. A record is rewritten when its OLD whole-file fingerprint verifies, first against the
    current tree (a pass that is valid today), else against the tree of the commit that last changed the record. Others are left untouched."""
    recs = sorted(n for n in os.listdir(PASSES) if n.endswith('.fp'))
    todo, left, done, gone = [], [], 0, []
    for n in recs:
        p = os.path.join(PASSES, n)
        lines = open(p).read().splitlines()
        if len(lines) > 1 and lines[1] == 'v2': continue
        if not lines: gone.append(n + ' (empty record)'); continue
        sim = n.endswith('.sim.fp'); base = n[:-(7 if sim else 3)]
        if not base.startswith(('test_', 'val_')): gone.append(n); continue
        check = ('test:' if base.startswith('test_') else 'val:') + base.split('_', 1)[1]
        todo.append((n, check, sim, lines[0].strip()))
    def write(n, es): open(os.path.join(PASSES, n), 'w').write(rec_text(es))
    set_root(GIT_ROOT, static=True); g = graph(); rest = []
    for n, check, sim, old in todo:
        try:
            if check.startswith('val:') and not val_file(check) or check.startswith('test:') and check not in suites(): gone.append(n); continue
            if fp_old(check, g) == old: write(n, entries(check, g)); done += 1
            else: rest.append((n, check, sim, old))
        except SystemExit: gone.append(n)
    by = {}
    for n, check, sim, old in rest:
        c = subprocess.check_output(['git', 'log', '-1', '--format=%H', '--', 'validation/passes/' + n], cwd=GIT_ROOT, text=True).strip()
        by.setdefault(c, []).append((n, check, sim, old))
    scratch = os.environ.get('CHECKS_TMP') or tempfile.gettempdir()
    extra = sorted({c for s in os.listdir(os.path.join(GIT_ROOT, 'validation')) if s.endswith('.sh')
                    for line in open(os.path.join(GIT_ROOT, 'validation', s)) if line.startswith('# covers:') for c in line.split(':', 1)[1].split()
                    if c.split('/')[0] not in ('Volocal', 'scripts', 'validation')})
    for c, group in by.items():
        if not c: left += [x[0] for x in group]; continue
        tmp = tempfile.mkdtemp(dir=scratch, prefix='checks-migrate-')
        try:
            paths = ['Volocal', 'VolocalTests', 'validation', 'scripts'] + [p for p in extra if subprocess.run(['git', 'cat-file', '-e', '%s:%s' % (c, p)], cwd=GIT_ROOT, capture_output=True).returncode == 0]
            tar = subprocess.run(['git', 'archive', c] + paths, cwd=GIT_ROOT, capture_output=True)
            subprocess.run(['tar', '-x', '-C', tmp], input=tar.stdout, check=True)
            set_root(tmp, static=True); g2 = graph()
            for n, check, sim, old in group:
                try:
                    if fp_old(check, g2) == old: write(n, entries(check, g2)); done += 1
                    else: left.append(n + ' (the old fingerprint does not verify at ' + c[:8] + ')')
                except SystemExit as e: left.append('%s (%s)' % (n, e))
        finally:
            set_root(GIT_ROOT)
            if os.path.dirname(os.path.realpath(tmp)) == os.path.realpath(scratch) and os.path.basename(tmp).startswith('checks-migrate-'): shutil.rmtree(tmp)
    set_root(GIT_ROOT)
    print('migrated %d record(s); %d untouched' % (done, len(left)))
    for l in left: print('untouched:', l)
    for l in gone: print('check no longer exists:', l)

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
            text = rec_text(entries(n, g))
            with open(rec_path(n, sim), 'w') as h: h.write(text)
            print('recorded', n, '(simulator)' if sim else '(iPhone)')
    elif a[0] == 'target':
        print(target(a[1]))
    elif a[0] == 'deps':
        print('\n'.join(deps(a[1], g)))
    elif a[0] == 'units':
        print('\n'.join('%s :: %s' % (p, u) for h, p, u in entries(a[1], g)))
    elif a[0] == 'why':
        sim = '--sim' in a
        if sim: a.remove('--sim')
        why(a[1], g, sim)
    elif a[0] == 'migrate':
        migrate()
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

if __name__ == '__main__': main()
