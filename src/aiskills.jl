# `Nitro.install_ai_skills` (#1064): copy the skills Nitro ships under `.github/skills/` into an
# application, with the Claude Code discovery stub for each. The shape is PormG's
# `install_ai_skills` (same author, MIT), adapted for several skills: re-running it is the update
# mechanism, it never deletes, never overwrites a skill it did not install, and never edits the
# application's instruction files, and it reports what it found instead of acting on it. Unlike PormG's, a failure throws: a setup call that
# reports success after writing nothing is worse than an error.

"""
    Nitro.install_ai_skills(target = pwd(); io = stdout)
        -> (; installed, written, stubs, stale, conflicts, referenced_in)

Copy the AI-assistant skills Nitro ships into the application at `target`, so a coding assistant
working in that application (Claude Code, GitHub Copilot, Cursor, Codex, …) can read how to use
Nitro. Each skill under Nitro's own `.github/skills/<name>/` (today `nitro-usage`, `add-route`,
`deploy-checklist` and `nitro-upgrade`) is copied whole into `<target>/.github/skills/<name>/`,
from the Nitro version the application resolves.

Claude Code registers a skill only from `.claude/skills/<name>/SKILL.md`, so for each skill it also
writes `<target>/.claude/skills/<name>/SKILL.md`: a discovery stub holding the skill's front-matter
and a pointer to the full file. Claude Code then offers `/nitro-usage`, `/nitro-upgrade` and so on.

**Run it again after every Nitro upgrade**: it overwrites each shipped file with the copy from the
version you now resolve, which is how the skills stay in step with the API.

**It overwrites only a skill it installed itself.** Each skill directory it writes holds a marker
file, `.github/skills/<name>/.nitro-installed`, and each stub carries the line
`# Nitro.jl skill: discovery stub`. A skill of the same name the application wrote itself (a `.github/skills/<name>/`
without the marker, or a `.claude/skills/<name>/SKILL.md` that is not Nitro's stub) is left
untouched, both places, and reported under `conflicts`. To let Nitro manage such a skill, move the
application's own one aside and run it again; to keep Nitro from updating a skill it installed,
delete its marker file.

It writes only those files, and reports the rest:

- `installed` — the skill names copied.
- `written` — the files copied, as `"<skill>/<file>"`.
- `stubs` — the Claude Code stubs written, as paths.
- `conflicts` — the skills left untouched because the application has its own skill of that name,
  as `"<skill>"`.
- `stale` — files already in an installed skill's directory that this Nitro version does not ship,
  as `"<skill>/<file>"`. Usually a file an older Nitro installed; possibly one you added. They are
  **left in place**: delete them if they came from Nitro, because an assistant would still read
  their outdated content.
- `referenced_in` — the application's instruction files (`AGENTS.md`, `CLAUDE.md`,
  `.github/copilot-instructions.md`, `.github/instructions/*.md`) that mention one of the skills.
  Copying files does not make an assistant read them: when this is empty, it prints a line to add
  to one of those files. It never edits them itself.

**Symbolic links are never written through.** When any step of a destination path is a symbolic
link (`.github`, `.github/skills`, a skill's directory or a file in it; `.claude`, `.claude/skills`,
a stub's directory or the stub), that file or stub is skipped with a warning, because the link may
point at a file the application owns, or at the skill itself. A symbolic link inside Nitro's own
skills is skipped too.

Throws when Nitro's skills cannot be found or a copy fails. Public, not exported: call it
qualified, `Nitro.install_ai_skills()`.

# Examples
```julia
julia> using Nitro

julia> Nitro.install_ai_skills()                 # into the current directory

julia> r = Nitro.install_ai_skills("path/to/MyApp");

julia> r.stale                                    # files to review after an upgrade
```
"""
install_ai_skills(target::AbstractString = pwd(); io::IO = stdout) =
    _install_ai_skills(joinpath(pkgdir(@__MODULE__), ".github", "skills"), String(target); io)

# The line `install_ai_skills` prints when nothing in the application names the skills.
const _AI_SKILLS_POINTER_LINE =
    "- Nitro (routing, handlers, extractors, auth, sessions, upgrades): read " *
    "`.github/skills/nitro-usage/SKILL.md` first; before changing the Nitro dependency, follow " *
    "`.github/skills/nitro-upgrade/SKILL.md`."

# What marks a skill as installed by Nitro, so a re-run updates it and never overwrites the
# application's own skill of the same name. The skill directory's marker is a dotfile, which
# `_skill_files` skips: it is never reported stale and never read as part of the skill.
const _AI_SKILL_MARKER = ".nitro-installed"
const _AI_SKILL_MARKER_TEXT =
    "Written by Nitro.install_ai_skills(): this skill is Nitro's, and a re-run updates it.\n" *
    "Delete this file to keep Nitro from changing this directory again.\n"
const _AI_STUB_MARKER = "# Nitro.jl skill: discovery stub"

const _AI_STUB_BODY = """

$(_AI_STUB_MARKER)

Claude Code registers skills only from this directory, so this file exists to point at the skill.
The skill itself is **`.github/skills/{NAME}/SKILL.md`**: read that file now and follow it. This
stub carries none of its content. `Nitro.install_ai_skills()` wrote it and rewrites it on every
run, together with the skill.
"""

# The split that lets a test feed a fixture tree as Nitro's skills.
function _install_ai_skills(src_root::String, target::String; io::IO = stdout)
    isdir(src_root) || throw(ArgumentError(
        "Nitro's AI skills were not found at $(repr(src_root)): this Nitro install is incomplete."))
    isdir(target) || throw(ArgumentError(
        "install_ai_skills: the target $(repr(target)) is not a directory. Pass the application's root."))

    skills = String[n for n in sort(readdir(src_root))
                    if !islink(joinpath(src_root, n)) && isdir(joinpath(src_root, n)) &&
                       isfile(joinpath(src_root, n, "SKILL.md"))]
    isempty(skills) && throw(ArgumentError(
        "Nitro's AI skills directory $(repr(src_root)) holds no skill: this Nitro install is incomplete."))

    installed = String[]
    written = String[]
    stubs = String[]
    stale = String[]
    conflicts = String[]
    for name in skills
        src = joinpath(src_root, name)
        files = _skill_files(src)
        dst = joinpath(target, ".github", "skills", name)
        # The directory's own path: a link there would redirect every file of the skill.
        link = _first_link(target, (".github", "skills", name))
        if link !== nothing
            @warn "Skipped a Nitro skill: a symbolic link is on its path" skill = name link
            continue
        end
        # The application's own skill of this name is never overwritten, in either place.
        if !_ai_skill_ours(target, name)
            @warn "Left a skill untouched: the application has its own skill of this name" skill = name
            push!(conflicts, name)
            continue
        end
        # Listed before copying: afterwards every shipped name is present by construction.
        if isdir(dst)
            shipped = Set(files)
            for f in _skill_files(dst)
                f in shipped || push!(stale, "$name/$f")
            end
        end
        copied = false
        for f in files
            parts = splitpath(f)
            flink = _first_link(dst, Tuple(parts))
            if flink !== nothing
                @warn "Skipped a Nitro skill file: a symbolic link is on its path" skill = name file = f link = flink
                continue
            end
            out = joinpath(dst, f)
            mkpath(dirname(out))
            cp(joinpath(src, f), out; force = true)
            push!(written, "$name/$f")
            copied = true
        end
        if copied
            push!(installed, name)
            write(joinpath(dst, _AI_SKILL_MARKER), _AI_SKILL_MARKER_TEXT)
        end
        stub = _write_ai_stub(target, name, joinpath(src, "SKILL.md"))
        stub === nothing || push!(stubs, stub)
    end
    referenced_in = _ai_skill_references(target, skills)

    println(io, "Nitro AI skills installed in ", joinpath(target, ".github", "skills"), ": ",
            isempty(installed) ? "none" : join(installed, ", "))
    isempty(stubs) || println(io, "  Claude Code discovery stubs: ", length(stubs), " in ",
                              joinpath(target, ".claude", "skills"))
    if !isempty(conflicts)
        println(io, "  Left untouched, because the application has its own skill of that name: ",
                join(conflicts, ", "))
        println(io, "    Move yours aside and run this again to install Nitro's.")
    end
    if !isempty(stale)
        println(io, "  Not shipped by this Nitro version (left in place): ", join(stale, ", "))
        println(io, "    Delete them if an older Nitro installed them: their content is outdated.")
    end
    if isempty(referenced_in)
        println(io, "  Nothing in this project points an assistant at the skills yet. Add this line to")
        println(io, "  AGENTS.md, CLAUDE.md or your assistant's instructions:")
        println(io, "    ", _AI_SKILLS_POINTER_LINE)
    else
        println(io, "  Referenced from: ", join(referenced_in, ", "))
    end
    return (; installed, written, stubs, stale, conflicts, referenced_in)
end

# Whether the skill `name` in `target` is Nitro's to write: each of its two places is either absent
# or carries Nitro's marker. A place reached through a symbolic link is judged by the link checks
# at the write instead (they skip it with a warning), so a link never makes a skill a conflict.
function _ai_skill_ours(target::String, name::String)::Bool
    dir = joinpath(target, ".github", "skills", name)
    if _first_link(target, (".github", "skills", name)) === nothing && ispath(dir)
        isdir(dir) || return false
        isfile(joinpath(dir, _AI_SKILL_MARKER)) || return false
    end
    stub = joinpath(target, ".claude", "skills", name, "SKILL.md")
    if _first_link(target, (".claude", "skills", name, "SKILL.md")) === nothing && ispath(stub)
        isfile(stub) || return false
        _has_stub_marker(stub) || return false
    end
    return true
end

function _has_stub_marker(path::String)::Bool
    text = try
        read(path, String)
    catch e
        e isa InterruptException && rethrow()
        return false
    end
    return occursin(_AI_STUB_MARKER, text)
end

# Every regular file under a skill directory, relative to it, sorted. Symbolic links (files or
# directories) are skipped, and so are dotfiles, which belong to the filesystem or an editor.
function _skill_files(dir::String)::Vector{String}
    out = String[]
    for (root, dirs, files) in walkdir(dir; follow_symlinks = false)
        filter!(d -> !startswith(d, ".") && !islink(joinpath(root, d)), dirs)
        for f in files
            startswith(f, ".") && continue
            p = joinpath(root, f)
            (islink(p) || !isfile(p)) && continue
            push!(out, relpath(p, dir))
        end
    end
    return sort!(out)
end

# The first path, from `base` down through `parts`, that is a symbolic link, or `nothing`.
function _first_link(base::String, parts::Tuple)::Union{Nothing, String}
    p = base
    for part in parts
        p = joinpath(p, part)
        islink(p) && return p
    end
    return nothing
end

function _write_ai_stub(target::String, name::String, skill_md::String)::Union{Nothing, String}
    link = _first_link(target, (".claude", "skills", name, "SKILL.md"))
    if link !== nothing
        @warn "Left a Claude Code skill entry in place: a symbolic link is on its path" skill = name link
        return nothing
    end
    m = match(r"\A---\r?\n.*?\r?\n---\r?\n"s, read(skill_md, String))
    m === nothing && throw(ArgumentError(
        "Nitro's skill $(repr(name)) has no front-matter block, so no Claude Code stub can be written for it."))
    dir = joinpath(target, ".claude", "skills", name)
    mkpath(dir)
    path = joinpath(dir, "SKILL.md")
    write(path, m.match * replace(_AI_STUB_BODY, "{NAME}" => name))
    return path
end

# Read-only: the instruction files agent tools load by convention that name one of the skills.
# Relative paths, in a stable order. An unreadable file is skipped, not an error: the skills are
# already written by now.
function _ai_skill_references(target::String, skills::Vector{String})::Vector{String}
    candidates = [joinpath(target, f) for f in
                  ("AGENTS.md", "CLAUDE.md", joinpath(".github", "copilot-instructions.md"))]
    inst = joinpath(target, ".github", "instructions")
    if isdir(inst)
        append!(candidates, [joinpath(inst, f) for f in sort(readdir(inst)) if endswith(f, ".md")])
    end
    found = String[]
    for p in candidates
        isfile(p) || continue
        text = try
            read(p, String)
        catch e
            e isa InterruptException && rethrow()
            @warn "Could not read an instruction file; skipping it" path = p
            continue
        end
        any(s -> occursin(s, text), skills) && push!(found, relpath(p, target))
    end
    return found
end
