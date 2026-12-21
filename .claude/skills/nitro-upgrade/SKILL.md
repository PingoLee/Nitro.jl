---
name: nitro-upgrade
description: >-
  Move this app's Nitro dependency to a newer release: read Nitro.upgrade_guide from the target
  version, apply each change entry newest-first (grep, before → after), follow any dependency the
  train moved (PormG and its own guide included), verify by loading the app and running its tests,
  and only then commit the new pin. Use before or while bumping Nitro, across one release or several.
---

# nitro-upgrade — discovery stub

This file exists so Claude Code can register the skill; it reads `.claude/skills/<name>/SKILL.md`
and nothing else. The skill itself is **`.github/skills/nitro-upgrade/SKILL.md`** — read that file now
and follow it. Keep this stub a pointer: `.github/scripts/docs_lint.jl` pins its front-matter to
the canonical file's and caps its size, so content added here fails CI.
