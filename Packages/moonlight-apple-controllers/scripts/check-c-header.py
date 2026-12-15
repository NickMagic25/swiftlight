#!/usr/bin/env python3
"""Diff the shipped C header's prototypes against the Swift-generated extern "C" block.

SwiftPM does not export the generated header, so the shipped header is hand-written. This check
compares every mcl_* prototype (name, return type, parameter types) after normalizing spelling
only: parameter names, nullability, const placement and whitespace. Typedefs are not expanded:
`mcl_status` must stay `mcl_status` on both sides.

usage: check-c-header.py <shipped.h> <generated-Swift.h>
"""
import re
import sys


def normalize_type(t: str) -> str:
    t = re.sub(r"_Nullable|_Nonnull|_Null_unspecified", "", t)
    t = re.sub(r"\s+", " ", t).strip()
    const = "const " if re.search(r"\bconst\b", t) else ""
    t = re.sub(r"\bconst\b", "", t)
    stars = t.count("*")
    base = t.replace("*", "").strip()
    return (const + base + " " + "*" * stars).strip()


def split_params(params: str):
    params = params.strip()
    if params in ("", "void"):
        return []
    out = []
    for p in params.split(","):
        p = p.strip()
        # Drop the trailing parameter name (identifier after the type), keep pointer stars.
        m = re.match(r"^(.*?)([A-Za-z_][A-Za-z0-9_]*)$", p)
        type_part = m.group(1) if m and m.group(1).strip() and not m.group(1).strip().endswith(("struct", "unsigned")) else p
        out.append(normalize_type(type_part))
    return out


def prototypes(text: str, generated: bool):
    result = {}
    text = re.sub(r"/\*.*?\*/", "", text, flags=re.S)
    pattern = r"(?:SWIFT_EXTERN\s+)?([A-Za-z_][A-Za-z0-9_ ]*?\**)\s*\b(mcl_[a-z0-9_]+)\s*\(([^)]*)\)\s*(?:SWIFT_NOEXCEPT)?[^;]*;"
    for m in re.finditer(pattern, text):
        line_start = text.rfind("\n", 0, m.start()) + 1
        prefix = text[line_start:m.start()]
        if generated and "SWIFT_EXTERN" not in text[line_start:m.end()]:
            continue
        if "(*" in m.group(0) or "typedef" in prefix:
            continue
        ret = normalize_type(m.group(1).replace("SWIFT_EXTERN", ""))
        result[m.group(2)] = (ret, split_params(m.group(3)))
    return result


def main():
    shipped = prototypes(open(sys.argv[1]).read(), generated=False)
    generated = prototypes(open(sys.argv[2]).read(), generated=True)
    problems = []
    for name in sorted(set(shipped) | set(generated)):
        if name not in generated:
            problems.append(f"{name}: declared in the shipped header, not implemented by @c")
        elif name not in shipped:
            problems.append(f"{name}: implemented by @c, missing from the shipped header")
        elif shipped[name] != generated[name]:
            problems.append(f"{name}: shipped {shipped[name]} != generated {generated[name]}")
    for p in problems:
        print("MISMATCH", p)
    print(f"header check: {len(shipped)} shipped, {len(generated)} generated, {len(problems)} mismatches")
    sys.exit(1 if problems else 0)


if __name__ == "__main__":
    main()
