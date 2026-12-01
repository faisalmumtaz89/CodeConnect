# Agent icons

`AgentIcons.xcassets` holds one mark per agent. `AgentIcon` draws it in both apps, and `AgentKind.mark` finds it by the
agent's wire id.

## The standard

- **Files**: one `agent-<wire id>.svg` per agent, in an imageset of the same name, drawn as a template, so it takes the
  colour of the text beside it and needs nothing for light or dark. Nothing else lives in the catalog: every name in it
  is an agent's, so an agent's id can never find another agent's image.
- **Canvas**: `viewBox="0 0 24 24"`, no width or height. The mark's longest side spans the full 24, centred. Padding
  comes from where it is drawn, never from the file.
- **Geometry**: the brand's own paths. Only a scale and a translate fit them to the grid, and path numbers are written
  with explicit separators (Xcode's SVG reader rejects arc flags packed against the next number). Nothing is redrawn.
- **Sizes**: 12 pt in the 18 pt agent circle (`AgentIcon.markSize`), 11 to 12 pt beside 11 to 12.5 pt words on the Mac
  (the "Session started" line, a menu's agent heading), 16 pt beside a 15 pt row title on the iPhone, and 12 pt on
  the iPhone's "Session started" line, growing with Dynamic Type as the line's other marks do.
- **No icon**: an agent without a file keeps its SF Symbol, and an agent this build does not know keeps the question
  mark, so one agent never shows another's mark.
- **Adding an agent**: put `agent-<wire id>.svg` in its own imageset, with `template-rendering-intent` `template` and
  vector data preserved, and add its source below.

## Sources

Each mark is its owner's trademark, used only to name that owner's agent.

| Files | Source | Licence |
|---|---|---|
| claude, codex, antigravity, opencode, hermes (hermesagent), grok, copilot (githubcopilot), qwen-code (qwen), devin | `@lobehub/icons-static-svg` 1.103.0, https://github.com/lobehub/lobe-icons | MIT, notice below |
| omp | The mark from https://omp.sh/favicon.svg, the site of oh-my-pi (https://github.com/can1357/oh-my-pi) | MIT, notice below |
| droid | Factory's pinwheel from https://factory.ai/favicon.svg | None published. Factory's mark, used only to name its agent, Droid |

## Licence notices

### lobe-icons

```
MIT License

Copyright (c) 2023 LobeHub

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
```

### oh-my-pi

```
MIT License

Copyright (c) 2025 Mario Zechner
Copyright (c) 2025-2026 Can Bölük
Copyright (c) 2026 Stencil Labs, Inc.

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
```
