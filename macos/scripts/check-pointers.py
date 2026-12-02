#!/usr/bin/env python3
"""Every clickable control in the Mac app gets its pointing hand and hover fill from the shared styles in
MacKit.swift (`HoverButtonStyle`, `PanelRowStyle`, `MenuRowButtonStyle`), or declares `.pointerStyle(...)`
explicitly. Fails, naming file and line, on:
  1. `NSCursor` push, pop, or set in a SwiftUI view (exempt with a `// pointer:` comment).
  2. A `Button` with `.buttonStyle(.plain)` and no `.pointerStyle(` or `// pointer:` comment."""
import pathlib
import re
import sys

BUTTON = re.compile(r"\bButton\s*([({])")
COMMANDS = re.compile(r"\bCommandGroup\s*\(")
NSCURSOR_MUTATE = re.compile(r"\bNSCursor(?:\.\w+)?\.(?:push|pop|set)\s*\(")
PLAIN_STYLE = re.compile(r"\.buttonStyle\(\s*\.plain\s*\)")


def code(source):
    """The source with comments emptied (preserving newlines) and every string literal's contents blanked, quotes
    kept, so only code is read and every character offset still points at its exact line."""
    out, i, n = [], 0, len(source)
    in_string = False
    while i < n:
        c = source[i]
        if not in_string and source[i : i + 2] == "//":
            while i < n and source[i] != "\n":
                out.append(" ")
                i += 1
            continue
        if not in_string and source[i : i + 2] == "/*":
            out.append("  ")
            i += 2
            depth = 1
            while i < n and depth > 0:
                if source[i : i + 2] == "/*":
                    depth += 1
                    out.append("  ")
                    i += 2
                elif source[i : i + 2] == "*/":
                    depth -= 1
                    out.append("  ")
                    i += 2
                else:
                    out.append("\n" if source[i] == "\n" else " ")
                    i += 1
            continue
        if in_string and c == "\\":
            out.append("  ")
            i += 2
            continue
        if c == '"':
            in_string = not in_string
            out.append(c)
        else:
            out.append(" " if in_string and c != "\n" else c)
        i += 1
    return "".join(out)


def close(text, i):
    """The index just past the bracket that closes the one at text[i]."""
    want = {"(": ")", "{": "}", "[": "]"}
    stack = []
    for j in range(i, len(text)):
        ch = text[j]
        if ch in want:
            stack.append(want[ch])
        elif stack and ch == stack[-1]:
            stack.pop()
            if not stack:
                return j + 1
    return len(text)


def call_end(text, i):
    """End index of a Swift call starting at its opening `(` or `{`, including trailing closures."""
    end = close(text, i)
    while found := re.match(r"\s*(\w+:\s*)?\{", text[end:]):
        end = close(text, end + found.end() - 1)
    return end


def modifier_span(text, end):
    """Range (end, stop) covering the SwiftUI modifier chain right after `end`, handling multiline arguments and
    trailing closures."""
    pos = end
    n = len(text)
    while pos < n:
        ws = re.match(r"\s*", text[pos:])
        nxt = pos + ws.end()
        if nxt >= n or text[nxt] != ".":
            break
        ident = re.match(r"\.\w+", text[nxt:])
        if not ident:
            break
        cur = nxt + ident.end()
        ws2 = re.match(r"[ \t]*", text[cur:])
        arg = cur + ws2.end()
        if arg < n and text[arg] in "({":
            pos = call_end(text, arg)
        else:
            pos = cur
    return end, pos


def has_comment(raw, span_start, span_end, marker):
    """Whether `marker` (`// pointer:`) appears in raw[span_start:span_end] or on the
    non-empty comment lines immediately preceding span_start."""
    if marker in raw[span_start:span_end]:
        return True
    line_start = raw.rfind("\n", 0, span_start) + 1
    if marker in raw[line_start:span_end]:
        return True
    prev_lines = raw[:line_start].splitlines()
    for line in reversed(prev_lines):
        s = line.strip()
        if not s:
            continue
        if s.startswith("//"):
            if marker in s:
                return True
            continue
        break
    return False


def check(path):
    raw = path.read_text()
    text = code(raw)
    found = []

    # 1. NSCursor push / pop / set in SwiftUI views.
    for m in NSCURSOR_MUTATE.finditer(text):
        if not has_comment(raw, m.start(), m.end(), "// pointer:"):
            found.append((m.start(), "NSCursor push/pop/set in view (use .pointerStyle(...) instead)"))

    # 2. Button with .buttonStyle(.plain) and no .pointerStyle( or // pointer: comment.
    commands = [(m.start(), call_end(text, m.end() - 1)) for m in COMMANDS.finditer(text)]
    for m in BUTTON.finditer(text):
        if any(s <= m.start() < e for s, e in commands):
            continue
        end = call_end(text, m.start(1))
        c_start, c_end = modifier_span(text, end)
        after = text[c_start:c_end]
        plain = PLAIN_STYLE.search(after)
        if plain:
            p_abs = c_start + plain.start()
            if ".pointerStyle(" not in after and not has_comment(raw, m.start(), c_end, "// pointer:"):
                found.append((p_abs, "Button with .buttonStyle(.plain) has no .pointerStyle(...) or // pointer: note"))

    return sorted({(text.count("\n", 0, at) + 1, what) for at, what in found})


# The app's folder, wherever the script is run from; or the folder given.
root = (pathlib.Path(sys.argv[1]) if len(sys.argv) > 1 else pathlib.Path(__file__).parent.parent).resolve()
failures = [(path, line, what) for path in sorted(root.rglob("*.swift")) for line, what in check(path)]
for path, line, what in failures:
    print(f"{path.relative_to(root.parent)}:{line}: {what}")
if failures:
    print("::error::pointer or hover style bypasses the shared MacKit styles: fix it or add an explicit // pointer: note")
    sys.exit(1)
