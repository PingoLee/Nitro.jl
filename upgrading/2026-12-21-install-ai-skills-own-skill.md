## `Nitro.install_ai_skills()` no longer overwrites an application's own skill of the same name

- **Version**: Unreleased
- **Nitro ref**: #1064 (`install_ai_skills`, added after 0.9.0); `src/aiskills.jl`
  (`_ai_skill_ours`); `test/install_ai_skills_tests.jl`
- **Recorded**: 2026-12-21
- **Severity**: **behavior change**, only for an app that ran `install_ai_skills()` from an
  unreleased `main` before this change: the skills it installed then carry no marker yet, so a
  re-run reports them as `conflicts` and leaves them alone, once, until they are reinstalled.

### What changed

`install_ai_skills()` overwrote `.github/skills/<name>/` and `.claude/skills/<name>/SKILL.md` for
every skill Nitro ships, whoever had written them. An application with its own skill named
`add-route` or `deploy-checklist` lost it on the first run, with no warning.

It now writes a skill only where it installed that skill itself:

- each skill directory it writes holds a marker file, `.github/skills/<name>/.nitro-installed`;
- each discovery stub carries the line `# Nitro.jl skill: discovery stub`, as it always did.

A skill whose `.github/skills/<name>/` exists without the marker, or whose
`.claude/skills/<name>/SKILL.md` is not Nitro's stub, is left untouched in both places, logged at
`@warn`, printed, and returned under a new `conflicts` field. The other skills install as before,
and a skill Nitro installed is still updated on every run, edited files included.

| The application has | Before | After |
|---|---|---|
| nothing under the skill's name | installed | installed, with the marker |
| Nitro's own install (marker present) | overwritten | overwritten: the update |
| its own skill of that name, in either place | **overwritten** | **left untouched**, in `conflicts` |
| a Nitro install from before this change (no marker) | overwritten | left untouched, in `conflicts` |

### Who this affects

Only an application that ran `Nitro.install_ai_skills()` from a `main` commit before this change,
and runs it again. Its earlier install has no marker, so the re-run reports each skill under
`conflicts` instead of updating it.

### How to find the calls to migrate

```bash
# A skill directory Nitro installed before the marker existed: a stub, but no marker beside it.
for d in .github/skills/*/; do n=$(basename "$d"); \
  [ -f ".claude/skills/$n/SKILL.md" ] && grep -q 'Nitro.jl skill: discovery stub' ".claude/skills/$n/SKILL.md" \
  && [ ! -f "$d.nitro-installed" ] && echo "$n"; done
```

### Migrate your app

For each skill that command prints, remove Nitro's earlier copy and install again:

```julia
# ✗ before: the re-run reports them under `conflicts`
julia> Nitro.install_ai_skills().conflicts
["add-route", "deploy-checklist", "nitro-upgrade", "nitro-usage"]

# ✓ after: delete the old copies (both places), then install, which writes the marker
julia> for n in ("add-route", "deploy-checklist", "nitro-upgrade", "nitro-usage")
           rm(joinpath(".github", "skills", n); recursive = true, force = true)
           rm(joinpath(".claude", "skills", n); recursive = true, force = true)
       end

julia> Nitro.install_ai_skills().conflicts
String[]
```

Delete only the skills the command printed: those are Nitro's. A skill your team wrote under one of
these names is now kept; rename it if you also want Nitro's.
