# Agent icons

`AgentIcons.xcassets` holds one mark per agent. `AgentIcon` draws it in both apps, and `AgentKind.mark` finds it by the
agent's wire id.

## The standard

- **Files**: `agent-<wire id>.svg` in an imageset of the same name, drawn as a template, so it takes the colour of the
  text beside it and needs nothing for light or dark. `agent-<wire id>-brand.svg` keeps the brand's colours and is drawn
  as original; the apps do not use it today. Not `-color`: Xcode's generated asset symbols drop that suffix, so it
  collides with the mono name.
- **Canvas**: `viewBox="0 0 24 24"`, no width or height. The mark's longest side spans the full 24, centred. Padding
  comes from where it is drawn, never from the file.
- **Geometry**: the brand's own paths. Only a scale and a translate fit them to the grid, and path numbers are written
  with explicit separators (Xcode's SVG reader rejects arc flags packed against the next number). Nothing is redrawn.
- **Sizes**: 12 pt in the 18 pt agent circle (`AgentIcon.markSize`), 11 to 12 pt beside 11 to 12.5 pt words on the Mac
  (the "Session started" line, a menu's agent heading), 16 pt beside a 15 pt row title on the iPhone.
- **No icon**: an agent without a file keeps its SF Symbol, and an agent this build does not know keeps the question
  mark, so one agent never shows another's mark.
- **Adding an agent**: put `agent-<wire id>.svg` (and `-brand` if the brand has colours) in its own imageset, with
  `template-rendering-intent` `template` (or `original`) and vector data preserved, and add its source below.

## Sources

Each mark is its owner's trademark, used only to name that owner's agent.

| Files | Source | Licence |
|---|---|---|
| claude, codex, antigravity, opencode, hermes (hermesagent), grok, copilot (githubcopilot), qwen-code (qwen), devin, and their `-brand` files | `@lobehub/icons-static-svg` 1.103.0, https://github.com/lobehub/lobe-icons | MIT, Copyright (c) 2023 LobeHub |
| droid, droid-brand | Factory's pinwheel and tile from https://factory.ai/favicon.svg | No licence published |
| omp, omp-brand | The mark and gradient from https://omp.sh/favicon.svg (oh-my-pi, https://github.com/can1357/oh-my-pi) | MIT |
