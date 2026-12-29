#!/usr/bin/env python3
"""Scoped module-root bridge for the pre-rename seed (verification scaffolding).

The pinned seed (blood 0.0.26) only recognizes package.blood manifests,
*.blood sources, and the `blood`/`compiler`/`std` namespace realms; the renamed
tree stages package.laxi/*.laxi declaring `laxi.*` namespaces, which the seed
refuses (@intrinsic realm rule, std.rt.* unbound). This rewrites `laxi` /
`laxi_core` module-path tokens to `blood` / `blood_core` in CODE regions only
(including ${} interpolation code) of the staged *.blood copies, preserving
every string/char/raw literal's text and all comments byte-for-byte — so the
stage-1 binary built from the staged copies still speaks `package.laxi` /
`laxi.*` to the real checkout. A token is rewritten only when the following
segment is a declared child namespace or a root definition of that root (so a
local variable named `laxi` and its field accesses are left alone), or in a
`namespace` declaration. Asserts the literal sequence (excluding interpolation
code) is unchanged; aborts on mismatch. package.blood manifests additionally
get their name/entry/dep string values bridged."""
import re
import sys
from pathlib import Path

MAP = {"laxi": "blood", "laxi_core": "blood_core"}
IDENT = re.compile(r"[A-Za-z_][A-Za-z0-9_]*")
CHARLIT = re.compile(r"'(?:\\.|[^'\\])'")
NS_RE = re.compile(r"(?m)^[ \t]*namespace[ \t]+(laxi_core|laxi)(?:\.([A-Za-z0-9_]+))?")
DEF_RE = re.compile(
    r"(?m)^[^\n]*?\b(?:(?:pub|priv)(?:\([^)]*\))?[ \t]+)?"
    r"(?:fn|enum|struct|const|type|service|trait)[ \t]+([A-Za-z_][A-Za-z0-9_]*)"
)
ANY_NS_RE = re.compile(r"(?m)^[ \t]*namespace[ \t]+")


def collect_root_sets(root: Path):
    """Declared child segments + root defs per bridged root, from namespace decls."""
    children = {r: set() for r in MAP}
    rootdefs = {r: set() for r in MAP}
    for f in root.rglob("*.blood"):
        src = f.read_text(encoding="utf-8", errors="ignore")
        bare = []
        for m in NS_RE.finditer(src):
            r, child = m.group(1), m.group(2)
            if child:
                children[r].add(child)
            else:
                bare.append((r, m.start()))
        if bare:
            # Defs belong to the bare root only until the next namespace decl.
            bounds = [m.start() for m in ANY_NS_RE.finditer(src)]
            for r, start in bare:
                nxt = min([b for b in bounds if b > start], default=len(src))
                for d in DEF_RE.finditer(src, start, nxt):
                    rootdefs[r].add(d.group(1))
    return {r: children[r] | rootdefs[r] for r in MAP}


def transform(src: str, rewrite: bool, root_sets):
    out = []
    literals = []
    # frame: [kind, brace_depth_or_None, prev_ident, lit_chars_or_None]
    stack = [["code", None, "", None]]
    i, n = 0, len(src)

    def emit_to(frame, s):
        out.append(s)
        if frame[3] is not None:
            frame[3].append(s)

    while i < n:
        frame = stack[-1]
        kind = frame[0]
        c = src[i]
        if kind == "str":
            if c == "\\" and i + 1 < n:
                emit_to(frame, src[i:i+2]); i += 2; continue
            if src.startswith("$$", i):
                # Escaped dollar: literal `$`, never an interpolation start
                # (shell-script literals emit `$${...}` this way).
                emit_to(frame, "$$"); i += 2; continue
            if c == '"' and not src.startswith('"""', i):
                emit_to(frame, c); i += 1
                literals.append("".join(frame[3]))
                stack.pop(); continue
            if src.startswith("${", i):
                emit_to(frame, "${"); i += 2
                stack.append(["code", 1, "", None])
                continue
            emit_to(frame, c); i += 1; continue
        if kind == "triple":
            if src.startswith('"""', i):
                emit_to(frame, '"""'); i += 3
                literals.append("".join(frame[3]))
                stack.pop(); continue
            emit_to(frame, c); i += 1; continue
        # code frame
        if src.startswith("//", i):
            j = src.find("\n", i)
            if j == -1: j = n
            out.append(src[i:j]); i = j; continue
        if src.startswith('"""', i):
            stack.append(["triple", None, "", ['"""']])
            out.append('"""'); i += 3; continue
        if c == '"':
            stack.append(["str", None, "", ['"']])
            out.append('"'); i += 1; continue
        if c == "'":
            m = CHARLIT.match(src, i)
            if m:
                out.append(m.group(0))
                literals.append(m.group(0))
                i = m.end(); continue
            out.append(c); i += 1; continue
        if c == "{":
            out.append(c); i += 1
            if frame[1] is not None: frame[1] += 1
            frame[2] = ""; continue
        if c == "}":
            out.append(c); i += 1
            if frame[1] is not None:
                frame[1] -= 1
                if frame[1] == 0: stack.pop()
            continue
        m = IDENT.match(src, i)
        if m:
            ident = m.group(0)
            j = m.end()
            prev = frame[2]
            frame[2] = ident
            # Raw string: `r"..."`, `r#"..."#`, `r"""..."""` (+ #-variants).
            if ident == "r":
                k = j
                while k < n and src[k] == "#":
                    k += 1
                if k < n and src[k] == '"':
                    hashes = k - j
                    if src.startswith('"""', k):
                        endmark = '"""' + "#" * hashes
                        body = k + 3
                    else:
                        endmark = '"' + "#" * hashes
                        body = k + 1
                    e = src.find(endmark, body)
                    if e == -1:
                        e = n - len(endmark)
                    token = src[i:e + len(endmark)]
                    out.append(token)
                    literals.append(token)
                    i = e + len(endmark)
                    continue
            if rewrite and ident in MAP:
                nxt = src[j] if j < n else ""
                if prev == "namespace":
                    out.append(MAP[ident]); i = j; continue
                if nxt == ".":
                    m2 = IDENT.match(src, j + 1)
                    seg = m2.group(0) if m2 else ""
                    if seg in root_sets.get(ident, ()):
                        out.append(MAP[ident]); i = j; continue
            out.append(ident); i = j; continue
        out.append(c); i += 1
        if c not in " \t\r\n":
            frame[2] = ""
        continue
    return "".join(out), literals


def bridge_manifest(text: str) -> str:
    text = re.sub(r'"laxi_core"', '"blood_core"', text)
    text = re.sub(r'"laxi(?=[."])', '"blood', text)
    return text


# --- dual-compat path-literal patches (staged copies only) -------------------
# A few production sites compare definition paths against `"laxi...."` literals.
# The seed build binds staged defs under blood.*; stage-1 (built from the staged
# copies) must still recognize laxi.* in the real checkout. Dual forms accept
# both prefixes and are semantically identical in each world.

EQ_RE = re.compile(r'(?P<lhs>[\w.\[\]]+) == "(?P<root>laxi_core|laxi)(?P<rest>\.[^"]*)?"')
ALT_ROOT = {"laxi": "blood", "laxi_core": "blood_core"}


def dual_equal(text: str) -> str:
    def repl(m):
        lhs, root, rest = m.group("lhs"), m.group("root"), m.group("rest") or ""
        alt = ALT_ROOT[root]
        return f'({lhs} == "{root}{rest}" || {lhs} == "{alt}{rest}")'
    return EQ_RE.sub(repl, text)


def dual_starts_with(text: str) -> str:
    needle = '.starts_with("'
    out = text
    pos = len(out)
    while True:
        idx = out.rfind(needle, 0, pos)
        if idx == -1:
            break
        # literal after needle: root [. rest] "
        m = re.match(r'(laxi_core|laxi)(\.[^"]*|)"\)', out[idx + len(needle):])
        if not m:
            pos = idx
            continue
        root, rest = m.group(1), m.group(2)
        alt = ALT_ROOT[root]
        # scan receiver backwards from idx: [\w.]* with balanced ()/[] groups
        j = idx
        while j > 0:
            ch = out[j - 1]
            if ch.isalnum() or ch in "_.":
                j -= 1; continue
            if ch == ")":
                depth = 0; k = j - 1
                while k >= 0:
                    if out[k] == ")": depth += 1
                    elif out[k] == "(":
                        depth -= 1
                        if depth == 0: break
                    k -= 1
                j = k; continue
            if ch == "]":
                depth = 0; k = j - 1
                while k >= 0:
                    if out[k] == "]": depth += 1
                    elif out[k] == "[":
                        depth -= 1
                        if depth == 0: break
                    k -= 1
                j = k; continue
            break
        recv = out[j:idx]
        if not recv:
            pos = idx
            continue
        dual = f'({recv}.starts_with("{root}{rest}") || {recv}.starts_with("{alt}{rest}"))'
        out = out[:j] + dual + out[idx + len(needle) + m.end():]
        pos = j
    return out


DU_CALL_RE = re.compile(r'std\.meta\.declared_use\(([\w.]+), "(laxi_core|laxi)\.([^"]+)"\)\?')


def dual_declared_use_calls(text: str) -> str:
    # Caller-site dual lookup (works whether the seed uses staged or embedded
    # std): try the laxi.* helper name, fall back to the bridged blood.* name.
    def repl(m):
        v, root, rest = m.group(1), m.group(2), m.group(3)
        alt = ALT_ROOT[root]
        return (
            f'try {{ std.meta.declared_use({v}, "{root}.{rest}")? }} '
            f'catch {{ std.meta.Refused {{ .. }} => std.meta.declared_use({v}, "{alt}.{rest}")? }}'
        )
    return DU_CALL_RE.sub(repl, text)


DECLARED_USE_OLD = '''pub fn std.meta.declared_use(s: std.meta.Schema, path: str) -> std.meta.Def fails { std.meta.Refused } {
    let found: Option<std.meta.Def> = Option<std.meta.Def>.None
    for d in s.uses {
        if std.meta.def_info(s, d).path == path {'''
DECLARED_USE_NEW = '''pub fn std.meta.declared_use(s: std.meta.Schema, path: str) -> std.meta.Def fails { std.meta.Refused } {
    let alt = if path.starts_with("laxi.") { "blood.".concat(path[5..path.len()]) } else if path.starts_with("blood.") { "laxi.".concat(path[6..path.len()]) } else { path.clone() }
    let found: Option<std.meta.Def> = Option<std.meta.Def>.None
    for d in s.uses {
        if std.meta.def_info(s, d).path == path || std.meta.def_info(s, d).path == alt {'''


def dual_patches(path: Path, text: str) -> str:
    if path.name == "package.blood":
        return text
    # Generic duals first (no-ops on uses.blood), declared_use injection last
    # so the generic passes cannot rewrite inside the injected code.
    text = dual_equal(text)
    text = dual_starts_with(text)
    text = dual_declared_use_calls(text)
    if path.name == "uses.blood" and "std/meta/uses" in str(path):
        if DECLARED_USE_OLD not in text:
            print(f"ABORT declared_use patch target not found: {path}", file=sys.stderr)
            sys.exit(1)
        text = text.replace(DECLARED_USE_OLD, DECLARED_USE_NEW)
    return text


def main():
    root = Path(sys.argv[1])
    root_sets = collect_root_sets(root)
    changed = 0
    for f in sorted(root.rglob("*.blood")):
        src = f.read_text(encoding="utf-8")
        out = src
        if "laxi" in src:
            out, lits_after = transform(src, rewrite=True, root_sets=root_sets)
            if out != src:
                _, lits_before = transform(src, rewrite=False, root_sets=root_sets)
                if lits_before != lits_after:
                    print(f"ABORT literal mismatch: {f}", file=sys.stderr)
                    sys.exit(1)
        if f.name == "package.blood":
            out = bridge_manifest(out)
        else:
            out = dual_patches(f, out)
        if out != src:
            f.write_text(out, encoding="utf-8")
            changed += 1
    print(f"bridge: rewrote {changed} file(s) under {root}")


if __name__ == "__main__":
    main()
