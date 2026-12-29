#!/usr/bin/env python3
"""Scoped module-root bridge for the pre-rename seed (verification scaffolding).

The pinned seed (blood 0.0.26) only recognizes package.blood manifests,
*.blood sources, and the `blood`/`compiler`/`std` namespace realms; the renamed
tree stages package.laxi/*.laxi declaring `laxi.*` namespaces, which the seed
refuses (@intrinsic realm rule, std.rt.* unbound). This rewrites `laxi` /
`laxi_core` module-path tokens to `blood` / `blood_core` in CODE regions only
(including ${} interpolation code) of the staged *.blood copies, preserving
every string/char literal's text and all comments byte-for-byte — so the
stage-1 binary built from the staged copies still speaks `package.laxi` /
`laxi.*` to the real checkout. Asserts the literal sequence (excluding
interpolation code) is unchanged; aborts on mismatch. package.blood manifests
additionally get their name/entry/dep string values bridged."""
import re
import sys
from pathlib import Path

MAP = {"laxi": "blood", "laxi_core": "blood_core"}
IDENT = re.compile(r"[A-Za-z_][A-Za-z0-9_]*")
CHARLIT = re.compile(r"'(?:\\.|[^'\\])'")


def transform(src: str, rewrite: bool):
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
            if rewrite and ident in MAP:
                nxt = src[j] if j < n else ""
                if nxt == "." or prev == "namespace":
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


def main():
    root = Path(sys.argv[1])
    changed = 0
    for f in sorted(root.rglob("*.blood")):
        src = f.read_text(encoding="utf-8")
        out, lits_after = transform(src, rewrite=True)
        _, lits_before = transform(src, rewrite=False)
        if lits_before != lits_after:
            print(f"ABORT literal mismatch: {f}", file=sys.stderr)
            sys.exit(1)
        if f.name == "package.blood":
            out = bridge_manifest(out)
        if out != src:
            f.write_text(out, encoding="utf-8")
            changed += 1
    print(f"bridge: rewrote {changed} file(s) under {root}")


if __name__ == "__main__":
    main()
