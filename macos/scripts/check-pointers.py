#!/usr/bin/env python3
"""Every clickable control in the Mac app gets its pointing hand and hover fill from the shared styles in
MacKit.swift (`HoverButtonStyle`, `PanelRowStyle`, `MenuRowButtonStyle`), or declares `.pointerStyle(...)`
explicitly. Fails, naming file and line, on:
  1. `NSCursor` push, pop, or set in a SwiftUI view (exempt `NSViewRepresentable` files with `// pointer:`).
  2. A `Button` with `.buttonStyle(.plain)` and no `.pointerStyle(` or `// pointer:` comment.
  3. An `.onTapGesture` with a non-empty body and no `.pointerStyle(` or `// pointer:` comment.
  4. An `.onHover` that drives a `.background` outside `MacKit.swift` without a `// hover:` comment."""
import pathlib
import re
import sys

BUTTON = re.compile(r"\bButton\s*([({])")
COMMANDS = re.compile(r"\bCommandGroup\s*\(")
NSCURSOR_MUTATE = re.compile(r"\bNSCursor(?:\.\w+)?\.(?:push|pop|set)\s*\(")
PLAIN_STYLE = re.compile(r"\.buttonStyle\(\s*\.plain\s*\)")
ON_TAP = re.compile(r"\.onTapGesture\b")
ON_HOVER = re.compile(r"\.onHover\b")
BACKGROUND = re.compile(r"\.background\s*([({])")
ASSIGN_IDENT = re.compile(r"\b([A-Za-z_]\w*)\s*=(?!=)")
DERIVED_VAR = re.compile(r"\b(?:var|let)\s+([A-Za-z_]\w*)\s*(?::([^\n={]+))?([={])")
TYPE_DECL = re.compile(r"\b(?:struct|class|actor|extension)\b[^{]*\{")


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


def surrounding_chain(text, at):
    """The modifier chain spanning the expression containing a modifier at `at`: walks backward over preceding
    chained modifiers on the same indentation / expression, and forward to the end of the chain."""
    _, fwd_end = modifier_span(text, at)
    # Walk back line by line while lines belong to the same modifier chain (leading `.` or closing bracket of a
    # sibling modifier on the same view).
    line_start = text.rfind("\n", 0, at) + 1
    indent = len(text[line_start:at]) - len(text[line_start:at].lstrip())
    lines = text[:line_start].splitlines(keepends=True)
    start = line_start
    for raw in reversed(lines):
        stripped = raw.strip()
        if not stripped:
            start -= len(raw)
            continue
        cur_indent = len(raw) - len(raw.lstrip())
        if cur_indent < indent:
            start -= len(raw)
            break
        if cur_indent == indent and not stripped.startswith((".", "}", ")")):
            start -= len(raw)
            break
        start -= len(raw)
    return start, fwd_end


def has_comment(raw, span_start, span_end, marker):
    """Whether `marker` (e.g. `// pointer:` or `// hover:`) appears in raw[span_start:span_end] or on the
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


def enclosing_type_span(text, pos):
    """Innermost struct/class/actor/extension body span containing `pos`, or the whole file."""
    best = (0, len(text))
    for m in TYPE_DECL.finditer(text):
        brace = m.end() - 1
        end = close(text, brace)
        if brace <= pos < end and (end - brace) < (best[1] - best[0]):
            best = (brace, end)
    return best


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

    # 3. Non-empty .onTapGesture without .pointerStyle( in its modifier chain.
    for m in ON_TAP.finditer(text):
        pos = m.end()
        ws = re.match(r"\s*", text[pos:])
        cur = pos + ws.end()
        if cur >= len(text):
            continue
        body = ""
        if text[cur] == "(":
            p_end = close(text, cur)
            args = text[cur + 1 : p_end - 1]
            # Check for trailing closure after (...) or inline perform: { ... }.
            ws2 = re.match(r"\s*", text[p_end:])
            after_p = p_end + ws2.end()
            if after_p < len(text) and text[after_p] == "{":
                b_end = close(text, after_p)
                body = text[after_p + 1 : b_end - 1]
                tap_end = b_end
            else:
                # e.g. .onTapGesture(perform: action)
                body = args if "perform:" in args else ""
                tap_end = p_end
        elif text[cur] == "{":
            b_end = close(text, cur)
            body = text[cur + 1 : b_end - 1]
            tap_end = b_end
        else:
            continue
        if not body.strip():
            # Empty .onTapGesture {} is a click swallower (keeps the default arrow pointer).
            continue
        s_start, s_end = surrounding_chain(text, m.start())
        s_end = max(s_end, tap_end)
        if ".pointerStyle(" not in text[s_start:s_end] and not has_comment(raw, m.start(), tap_end, "// pointer:"):
            found.append((m.start(), "non-empty .onTapGesture without .pointerStyle(...)"))

    # 4. .onHover driving a .background outside the shared styles (MacKit.swift).
    if path.name != "MacKit.swift":
        # Collect hover-assigned variables per enclosing type body.
        hover_by_scope = {}
        for m in ON_HOVER.finditer(text):
            pos = m.end()
            ws = re.match(r"\s*", text[pos:])
            cur = pos + ws.end()
            if cur >= len(text) or text[cur] not in "({":
                continue
            h_end = call_end(text, cur)
            if has_comment(raw, m.start(), h_end, "// hover:"):
                continue
            body = text[cur:h_end]
            idents = set(ASSIGN_IDENT.findall(body))
            if not idents:
                continue
            scope = enclosing_type_span(text, m.start())
            hover_by_scope.setdefault(scope, set()).update(idents)

        for scope, idents in hover_by_scope.items():
            s_start, s_end = scope
            scope_text = text[s_start:s_end]
            # Include one hop of derived computed properties / locals inside the same scope (e.g. `lit` -> `hovered`).
            tracked = set(idents)
            ident_pat = re.compile(r"\b(?:" + "|".join(re.escape(x) for x in tracked) + r")\b")
            for dm in DERIVED_VAR.finditer(scope_text):
                name = dm.group(1)
                ann = dm.group(2) or ""
                if dm.group(3) == "{":
                    if name == "body" or "View" in ann:
                        continue
                    d_end = close(scope_text, dm.end() - 1)
                    expr = scope_text[dm.end() : d_end]
                else:
                    line_end = scope_text.find("\n", dm.end())
                    expr = scope_text[dm.end() : (line_end if line_end != -1 else len(scope_text))]
                if ident_pat.search(expr):
                    tracked.add(name)

            bg_pat = re.compile(r"\b(?:" + "|".join(re.escape(x) for x in tracked) + r")\b")
            for bm in BACKGROUND.finditer(scope_text):
                b_start = s_start + bm.start()
                b_end = s_start + call_end(scope_text, bm.start(1))
                bg_expr = text[b_start:b_end]
                c_start, c_end = surrounding_chain(text, b_start)
                if bg_pat.search(bg_expr) and not has_comment(raw, c_start, max(c_end, b_end), "// hover:"):
                    found.append(
                        (b_start, ".onHover drives .background outside MacKit.swift (use HoverButtonStyle or // hover:)")
                    )

    return sorted({(text.count("\n", 0, at) + 1, what) for at, what in found})


# The app's folder, wherever the script is run from; or the folder given.
root = (pathlib.Path(sys.argv[1]) if len(sys.argv) > 1 else pathlib.Path(__file__).parent.parent).resolve()
failures = [(path, line, what) for path in sorted(root.rglob("*.swift")) for line, what in check(path)]
for path, line, what in failures:
    print(f"{path.relative_to(root.parent)}:{line}: {what}")
if failures:
    print("::error::pointer or hover style bypasses the shared MacKit styles: fix it or add an explicit // pointer: or // hover: note")
    sys.exit(1)
