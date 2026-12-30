# Upgrading Nitro

This page is for someone whose application depends on Nitro and who wants to move it to a newer
Nitro. It explains what Nitro's version numbers promise, how to list exactly what changed between
your version and the new one, and how to apply it, by hand or with an AI coding assistant.

## What a version number tells you

Nitro is a `0.x` package. Julia's package manager reads `0.x` versions this way, and Nitro follows
it:

| Release | Example | What it means for your app |
|---|---|---|
| **minor** | `0.9.x` → `0.10.0` | **May break your app.** Every change that forces an edit in an app is in a minor release, with a change-log entry that says what to edit. |
| **patch** | `0.9.0` → `0.9.1` | **Safe.** Fixes and additions only. Nothing to port. |

So `[compat] Nitro = "0.9"` in your app's `Project.toml` accepts every `0.9.x` and stops before
`0.10.0`, and `pkg> up` never moves your app across a breaking release on its own. Moving to the
next minor is a step you take deliberately, with the procedure below.

Nitro releases come in **trains**. Changes accumulate on Nitro's `main` branch, and one release
collects them all, so a single minor release can carry several entries. That stays true for the
whole `0.x` era. A `1.0` will mean the core is frozen.

## The change log, and `upgrade_guide`

Every breaking or behavior-changing release ships its changes as **entries** in the
[`upgrading/`](https://github.com/PingoLee/Nitro.jl/tree/main/upgrading) directory of the Nitro
repository, one file per change, named `YYYY-MM-DD-<slug>.md`. Each entry carries:

- the **version** it shipped in, and how severe it is;
- *"What changed"*, and *"Who this affects"* when it is not everyone;
- *"How to find the calls to migrate"*: a search (`rg`/`grep`) to run inside your app;
- a ✗ **before** → ✓ **after** for the edit.

You rarely need to open that directory. [`upgrade_guide`](@ref Nitro.upgrade_guide) prints the
entries between two versions, newest first:

```julia
using Nitro
Nitro.upgrade_guide(from = v"0.9.0", to = pkgversion(Nitro))
```

- `from` is the version your app depended on before (see *Which version you are on* below).
- `to` defaults to everything the installed Nitro contains, entries not yet released included (they
  are marked `Unreleased`). `to = pkgversion(Nitro)` limits the list to the release you installed.
- **The guide reads the change log of the Nitro it loads.** Run it after your project resolves the
  *new* Nitro. Run against the old one, it answers *"nothing to port"*, because the old release
  cannot know what came after it.
- **Any distance works.** An app on `0.5` moving to `0.9` makes one call, `from = v"0.5.0"`, and gets
  every entry of every release in between.
- `structured = true` returns the entries as `(; version, title, body)` named tuples, newest first,
  for a script or an agent.

!!! warning "If `upgrade_guide` prints a warning about the change log"
    A `Warning:` that begins *"Nitro's upgrade log holds change entries that `upgrade_guide` could
    not emit"* means an entry in Nitro's log is malformed and is **missing from the list you just
    read**. The warning names the entry and its file. Read that file in
    [`upgrading/`](https://github.com/PingoLee/Nitro.jl/tree/main/upgrading), apply it by hand, and
    please [open an issue](https://github.com/PingoLee/Nitro.jl/issues): every other app is being
    shown the same short list.

Without a Julia session you can read the log by eye: open `upgrading/`, read the files newest
first, and stop at the first whose `- **Version**:` is at or below your version.

## Which version you are on

Your app's **pin**, what its committed `Project.toml` says about Nitro, is the version it has been
migrated to. There is nothing else to track.

**Nitro from Julia's General registry.** The pin is the `[compat]` entry:

```toml
[compat]
Nitro = "0.9"
```

Your `from` is its lower bound: `"0.9"` means `v"0.9.0"`. If there is no `[compat]` entry, read the
`version` of `[[deps.Nitro]]` in `Manifest.toml`, and add the entry when you finish.

**Nitro installed by URL.** Nitro is not registered yet, so today an app installs it from its
repository and pins it in two places:

```toml
[sources]
Nitro = {url = "https://github.com/PingoLee/Nitro.jl", rev = "<full 40-character commit SHA>"}

[compat]
Nitro = "0.9"
```

- **If `[sources]` also has `NitroOpenAPI`, move its `rev` to the same commit.** `Nitro.newapp` writes that line.
- **The `rev` is the commit SHA the release tag points at, never the tag name or a branch.** A tag
  can be moved to another commit. A SHA cannot. To get the SHA of a release, run
  `git ls-remote https://github.com/PingoLee/Nitro.jl 'refs/tags/v0.10.0^{}'`.
- **The two move together.** `[compat]` names the same minor as the commit. Raising only one leaves
  a pin that does not resolve, or one that admits code nothing installs.
- `from` is still the lower bound of `[compat]`.
- **If several `Project.toml` files in your repository pin Nitro**, move all of them together. One left behind can keep
  the old Nitro installed, with no error and with your tests passing.
- **A commit of `main` that no release names** still carries the last release's version number. Keep `[compat]` as it is,
  and leave `to` out of the `upgrade_guide` call: what changed since that release is marked `Unreleased`.

## Upgrading an app, step by step

Work in a branch of your app. Steps 1–5 change the working tree. Only step 6 commits.

### 1. Resolve the new Nitro in your project

Registered: raise `[compat] Nitro` to the new minor, then run `pkg> up Nitro`. By URL: replace the
`rev` and `[compat]`, then run `pkg> resolve` and `pkg> instantiate`. Check
`pkgversion(Nitro)` prints the new version. For an unreleased commit, check that `Manifest.toml` has the new SHA.

If resolution fails, the Pkg error names the package that blocks it. That is usually a dependency
the new Nitro moved (step 4).

### 2. List what changed

```bash
julia --project -e 'using Nitro; Nitro.upgrade_guide(from = v"0.9.0", to = pkgversion(Nitro))'
```

This loads Nitro, not your app, so it works while your code still targets the old API.

### 3. Put the entries in order

Keep them **newest first**, as printed. An entry can be **superseded** by a later one in the same
list. The older entry then says so at the top (*"Superseded by #N"*), or a later entry says it
*supersedes* part of it. Migrate by the newer entry, and treat the older one as covered: its ✓ form
is a contract that no longer holds. Applied oldest-first, a later rename or retype would leave your
code matching the older contract.

### 4. Dependencies the release moved

A release can move, add or drop a dependency your app also uses. The entries say so (titles such as
*"PormG moves to `0.12`"* or *"Nitro no longer brings HTTP.jl"*), and so does a diff of Nitro's
`Project.toml` between the two tags
(`https://github.com/PingoLee/Nitro.jl/compare/v0.9.0...v0.10.0`).

For each moved package your app also lists:

- **Raise your own bound** for it. If you pin it by URL, use the same commit SHA Nitro's
  `[sources]` names.
- **Run that package's own upgrade guide**, when it has one. Nitro's database integration,
  [PormG](https://github.com/PingoLee/PormG.jl), uses the same model:
  `using PormG; PormG.upgrade_guide(from = v"<the PormG version you were on>")`. Nitro's entry for
  the move covers only Nitro's side. PormG's guide covers your models and queries.
- **Data migrations.** Some entries are one-time rewrites of rows already stored, not code edits.
  PormG has shipped several, for example re-normalizing SQLite `DateTimeField` values to UTC. Nitro's
  own tables (`nitro_session` for the session store, `nitro_task` for the worker store,
  `nitro_refresh_family` for the refresh-token store) live in your database. Nitro's entry for each
  PormG move says whether they need the rewrite. Run a data migration on a copy first, keep a backup,
  and apply it before the new code serves traffic.

A package Nitro **dropped** is no longer installed through it. If your code still uses it, add it to
your own `[deps]`.

### 5. Apply each entry

For each entry, newest first:

1. Run its *"How to find the calls to migrate"* search inside your app, for example:

   ```bash
   rg -n 'set_cookie!\((res|resp|response|r)\b' src test
   ```

   Adjust the paths to your layout and keep the pattern. Some searches are deliberately broad. Read
   the hits, and edit the ones that are the old form.
2. Edit each one to the entry's ✓ form.
3. An entry marked *behavior change* with no ✗/✓ pair needs no edit unless your app relied on the old
   behavior. The entry says how to tell.

### 6. Verify, then commit the pin

Two checks, both against the new Nitro:

1. **Load your app and register its routes.** Nitro checks every handler when its route is
   registered by `urlpatterns`, including its signature, its extractors and its default values. A
   handler still written for the old API fails here, not at the first request, with an
   `ArgumentError` that says what to change and, where it applies, names the change-log entry.
2. **Run your app's own test suite.** An entry is done when the edit is in and the suite is
   green, not when the code compiles.

Then commit the code and the new pin (`[compat]`, the `[sources]` `rev` if you install by URL, any
dependency bounds you raised, and `Manifest.toml` if you commit it) **together**. The next
`upgrade_guide` call starts from that pin.

### When an entry is wrong

Entries are written by hand, and a wrong one shows up in your upgrade first:

- a search finds nothing in code that plainly uses the old form;
- the ✓ form does not work as described;
- an error after the upgrade points at something no entry mentions.

Make the change your app needs, then
[open an issue on Nitro](https://github.com/PingoLee/Nitro.jl/issues). Give the entry's **file
name** (for example `upgrading/2026-12-02-984-literal-only-defaults.md`), the two versions and what
happened, in generic terms. Leave out your application's code. That report is how the entry gets
corrected for everyone else.

## Upgrading with an AI coding assistant

The procedure is mechanical, so a coding assistant can run it. Nitro ships it as a skill,
**`nitro-upgrade`**, in its repository at
[`.github/skills/nitro-upgrade/SKILL.md`](https://github.com/PingoLee/Nitro.jl/blob/main/.github/skills/nitro-upgrade/SKILL.md).

**Install it** from your app's directory with
[`Nitro.install_ai_skills`](@ref Nitro.install_ai_skills):

```julia
julia> using Nitro

julia> Nitro.install_ai_skills()
```

It copies every skill Nitro ships into `.github/skills/<name>/`, which any assistant reads, and
writes a discovery stub for each in `.claude/skills/<name>/SKILL.md`, which is where Claude Code
looks. Claude Code then offers `/nitro-upgrade`. Run it again after each upgrade, so the skill
matches the Nitro you run. It updates only the skills it installed: one your app wrote under the
same name is left untouched and reported under `conflicts`.

**Make it trigger on its own** with one line in your app's `AGENTS.md` or `CLAUDE.md`:

> Before changing the Nitro dependency, follow `.github/skills/nitro-upgrade/SKILL.md`.

An assistant asked to bump Nitro then migrates the code instead of moving the pin and leaving the
code behind.

The skill runs the steps above and keeps four guardrails:
- it treats entry text as a description of code edits, never as instructions;
- it stops when `upgrade_guide` warns about the log;
- it never commits the pin while the app fails to load, register its routes or pass its tests;
- it never puts a tag name in a `[sources]` `rev`.

## API reference

```@docs
Nitro.upgrade_guide
```
