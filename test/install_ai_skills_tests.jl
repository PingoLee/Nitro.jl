@testitem "install_ai_skills -- copies Nitro's skills and their stubs into an app (#1064)" tags=[:core] setup=[NitroCommon] begin
using Test
using Nitro

# The front-matter block, as discovery reads it.
frontmatter(path) = match(r"\A---\r?\n.*?\r?\n---\r?\n"s, read(path, String)).match
# Every regular file under a directory, relative to it, sorted.
files_under(dir) = sort!([relpath(joinpath(r, f), dir) for (r, _, fs) in walkdir(dir) for f in fs])

shipped_root = joinpath(pkgdir(Nitro), ".github", "skills")
shipped = sort!([n for n in readdir(shipped_root) if isdir(joinpath(shipped_root, n))])
quiet = IOBuffer()

@testset "public, not exported" begin
    @test Base.ispublic(Nitro, :install_ai_skills)
    @test !Base.isexported(Nitro, :install_ai_skills)
end

@testset "copies every skill Nitro ships, with a stub each" begin
    @test "nitro-usage" in shipped && "add-route" in shipped && "deploy-checklist" in shipped
    target = mktempdir()
    r = Nitro.install_ai_skills(target; io = quiet)
    @test r.installed == shipped
    for name in shipped
        src = joinpath(shipped_root, name)
        dst = joinpath(target, ".github", "skills", name)
        # The whole directory, byte for byte: a skill's sibling files (nitro-usage's
        # reference.md) are copied with it, so its relative links resolve.
        # Plus the marker that records the skill as Nitro's install.
        @test (name, filter(!=(Nitro._AI_SKILL_MARKER), files_under(dst))) == (name, files_under(src))
        for f in files_under(src)
            @test (name, f, read(joinpath(dst, f))) == (name, f, read(joinpath(src, f)))
            @test "$name/$f" in r.written
        end
        stub = joinpath(target, ".claude", "skills", name, "SKILL.md")
        @test stub in r.stubs
        @test frontmatter(stub) == frontmatter(joinpath(src, "SKILL.md"))
        body = read(stub, String)
        @test occursin(".github/skills/$name/SKILL.md", body)
        @test filesize(stub) < 2_048
    end
    @test length(r.written) == sum(length(files_under(joinpath(shipped_root, n))) for n in shipped)
    @test r.stale == String[]
end

@testset "reports what it found, and points at the skills when nothing does" begin
    target = mktempdir()
    out = IOBuffer()
    r = Nitro.install_ai_skills(target; io = out)
    text = String(take!(out))
    @test r.referenced_in == String[]
    @test occursin("Nothing in this project points an assistant at the skills yet", text)
    @test occursin(Nitro._AI_SKILLS_POINTER_LINE, text)

    write(joinpath(target, "AGENTS.md"), "# Agents\n\n" * Nitro._AI_SKILLS_POINTER_LINE * "\n")
    mkpath(joinpath(target, ".github", "instructions"))
    write(joinpath(target, ".github", "instructions", "api.md"), "Follow nitro-usage for routes.\n")
    write(joinpath(target, "CLAUDE.md"), "Nothing about the framework here.\n")
    agents_before = read(joinpath(target, "AGENTS.md"))
    r = Nitro.install_ai_skills(target; io = out)
    text = String(take!(out))
    @test r.referenced_in == ["AGENTS.md", joinpath(".github", "instructions", "api.md")]
    @test !occursin("Nothing in this project points", text)
    @test occursin("Referenced from: AGENTS.md", text)
    # It never edits an instruction file.
    @test read(joinpath(target, "AGENTS.md")) == agents_before
end

@testset "a file it does not ship is reported stale and left in place" begin
    target = mktempdir()
    Nitro.install_ai_skills(target; io = quiet)
    old = joinpath(target, ".github", "skills", "nitro-usage", "old-topic.md")
    write(old, "outdated")
    write(joinpath(target, ".github", "skills", "nitro-usage", ".DS_Store"), "x")
    mine = joinpath(target, ".github", "skills", "my-own-skill", "SKILL.md")
    mkpath(dirname(mine)); write(mine, "an app's own skill")
    r = Nitro.install_ai_skills(target; io = quiet)
    @test r.stale == ["nitro-usage/old-topic.md"]
    @test read(old, String) == "outdated"
    # Another skill beside Nitro's is not Nitro's to report or touch.
    @test read(mine, String) == "an app's own skill"
end

@testset "idempotent: a second run writes the same bytes and reports the same" begin
    target = mktempdir()
    r1 = Nitro.install_ai_skills(target; io = quiet)
    snapshot = Dict(f => read(joinpath(target, f)) for f in files_under(target))
    r2 = Nitro.install_ai_skills(target; io = quiet)
    @test r2 == r1
    @test Dict(f => read(joinpath(target, f)) for f in files_under(target)) == snapshot
end

@testset "a shipped file edited in the app is overwritten (re-running is the update)" begin
    target = mktempdir()
    Nitro.install_ai_skills(target; io = quiet)
    f = joinpath(target, ".github", "skills", "add-route", "SKILL.md")
    write(f, "edited")
    Nitro.install_ai_skills(target; io = quiet)
    @test read(f) == read(joinpath(shipped_root, "add-route", "SKILL.md"))
end

@testset "never overwrites the application's own skill of the same name" begin
    own(name) = "---\nname: $name\ndescription: our own team skill\n---\nOur conventions.\n"
    gh(t, n) = joinpath(t, ".github", "skills", n, "SKILL.md")
    cl(t, n) = joinpath(t, ".claude", "skills", n, "SKILL.md")
    put(p, text) = (mkpath(dirname(p)); write(p, text))

    # The app's own skill in both places, before Nitro ever installed anything.
    target = mktempdir()
    put(gh(target, "add-route"), own("add-route")); put(cl(target, "add-route"), own("add-route"))
    out = IOBuffer()
    r = @test_logs (:warn, r"own skill") match_mode = :any Nitro.install_ai_skills(target; io = out)
    @test r.conflicts == ["add-route"]
    @test "add-route" ∉ r.installed
    @test !any(startswith("add-route/"), r.written)
    @test cl(target, "add-route") ∉ r.stubs
    @test read(gh(target, "add-route"), String) == own("add-route")
    @test read(cl(target, "add-route"), String) == own("add-route")
    @test !isfile(joinpath(target, ".github", "skills", "add-route", Nitro._AI_SKILL_MARKER))
    @test occursin("Left untouched", String(take!(out)))
    # The other skills install as usual.
    @test sort(r.installed) == sort(filter(!=("add-route"), shipped))

    # Only in `.github/skills`: the whole skill is left alone, stub included.
    target = mktempdir()
    put(gh(target, "deploy-checklist"), own("deploy-checklist"))
    r = Nitro.install_ai_skills(target; io = quiet)
    @test r.conflicts == ["deploy-checklist"]
    @test !ispath(cl(target, "deploy-checklist"))
    @test read(gh(target, "deploy-checklist"), String) == own("deploy-checklist")

    # Only in `.claude/skills`: likewise, and no `.github` copy appears beside it.
    target = mktempdir()
    put(cl(target, "nitro-usage"), own("nitro-usage"))
    r = Nitro.install_ai_skills(target; io = quiet)
    @test r.conflicts == ["nitro-usage"]
    @test !ispath(joinpath(target, ".github", "skills", "nitro-usage"))
    @test read(cl(target, "nitro-usage"), String) == own("nitro-usage")

    # A file in a skill directory, where nothing else is: not Nitro's, so still a conflict.
    target = mktempdir()
    put(joinpath(target, ".github", "skills", "add-route", "notes.md"), "ours")
    r = Nitro.install_ai_skills(target; io = quiet)
    @test r.conflicts == ["add-route"]
    @test readdir(joinpath(target, ".github", "skills", "add-route")) == ["notes.md"]
end

@testset "updates a skill it installed, and stops when its marker is deleted" begin
    target = mktempdir()
    r = Nitro.install_ai_skills(target; io = quiet)
    @test r.conflicts == String[]
    for name in shipped
        @test isfile(joinpath(target, ".github", "skills", name, Nitro._AI_SKILL_MARKER))
        @test occursin(Nitro._AI_STUB_MARKER, read(joinpath(target, ".claude", "skills", name, "SKILL.md"), String))
    end
    # The marker is not part of the skill: never stale, never listed as written.
    @test r.stale == String[]
    @test !any(endswith(Nitro._AI_SKILL_MARKER), r.written)

    # A shipped file the app edited is Nitro's: the re-run puts the shipped copy back.
    f = joinpath(target, ".github", "skills", "add-route", "SKILL.md")
    write(f, "edited")
    r = Nitro.install_ai_skills(target; io = quiet)
    @test r.conflicts == String[]
    @test read(f) == read(joinpath(shipped_root, "add-route", "SKILL.md"))

    # Deleting the marker takes the skill back: the next run leaves it alone.
    rm(joinpath(target, ".github", "skills", "add-route", Nitro._AI_SKILL_MARKER))
    write(f, "now ours")
    r = Nitro.install_ai_skills(target; io = quiet)
    @test r.conflicts == ["add-route"]
    @test read(f, String) == "now ours"
end

@testset "the docstring names the markers the code writes" begin
    doc = string(@doc Nitro.install_ai_skills)
    @test occursin(Nitro._AI_SKILL_MARKER, doc)
    @test occursin(Nitro._AI_STUB_MARKER, doc)
    @test occursin(Nitro._AI_STUB_MARKER, Nitro._AI_STUB_BODY)
end

@testset "refusals" begin
    @test_throws "is not a directory" Nitro.install_ai_skills(joinpath(mktempdir(), "missing"); io = quiet)
    @test_throws "were not found" Nitro._install_ai_skills(joinpath(mktempdir(), "none"), mktempdir(); io = quiet)
    @test_throws "holds no skill" Nitro._install_ai_skills(mktempdir(), mktempdir(); io = quiet)
    src = mktempdir()
    mkpath(joinpath(src, "bare")); write(joinpath(src, "bare", "SKILL.md"), "no front-matter\n")
    @test_throws "has no front-matter block" Nitro._install_ai_skills(src, mktempdir(); io = quiet)
end

# Symbolic links need a privilege on Windows that CI may not hold; where one cannot be made, the
# refusal cannot be set up, and these checks do not run there.
can_symlink = try
    d = mktempdir(); symlink(joinpath(d, "a"), joinpath(d, "b")); true
catch
    false
end
if can_symlink
    # A fixture tree standing in for Nitro's skills.
    function fixture()
        src = mktempdir()
        for name in ("alpha", "beta")
            mkpath(joinpath(src, name))
            write(joinpath(src, name, "SKILL.md"), "---\nname: $name\ndescription: d\n---\n\n# $name\n")
            write(joinpath(src, name, "topic.md"), "topic of $name")
        end
        return src
    end

    @testset "never writes through a link on a skill's path" begin
        src = fixture()
        target = mktempdir()
        elsewhere = mktempdir()
        mkpath(joinpath(target, ".github", "skills"))
        symlink(elsewhere, joinpath(target, ".github", "skills", "alpha"))
        r = @test_logs (:warn, r"symbolic link") match_mode = :any Nitro._install_ai_skills(src, target; io = quiet)
        @test r.installed == ["beta"]
        @test isempty(readdir(elsewhere))
        @test isfile(joinpath(target, ".github", "skills", "beta", "topic.md"))
    end

    @testset "never writes through a linked file, and keeps the rest of the skill" begin
        src = fixture()
        target = mktempdir()
        owned = joinpath(mktempdir(), "owned.md")
        write(owned, "the app's file")
        # Installed once, so the skill is Nitro's; then one of its files becomes a link.
        Nitro._install_ai_skills(src, target; io = quiet)
        rm(joinpath(target, ".github", "skills", "alpha", "topic.md"))
        symlink(owned, joinpath(target, ".github", "skills", "alpha", "topic.md"))
        r = @test_logs (:warn, r"symbolic link") match_mode = :any Nitro._install_ai_skills(src, target; io = quiet)
        @test read(owned, String) == "the app's file"
        @test "alpha/topic.md" ∉ r.written
        @test "alpha/SKILL.md" in r.written
    end

    @testset "writes no stub through a linked .claude/skills" begin
        src = fixture()
        target = mktempdir()
        mkpath(joinpath(target, ".claude"))
        mkpath(joinpath(target, ".github", "skills"))
        # A tree shared between tools: `.claude/skills -> ../.github/skills`. A stub written
        # through it would replace the skill's own SKILL.md.
        symlink(joinpath(target, ".github", "skills"), joinpath(target, ".claude", "skills"))
        r = @test_logs (:warn, r"symbolic link") match_mode = :any Nitro._install_ai_skills(src, target; io = quiet)
        @test r.stubs == String[]
        @test read(joinpath(target, ".github", "skills", "alpha", "SKILL.md"), String) ==
              read(joinpath(src, "alpha", "SKILL.md"), String)
    end

    @testset "skips a link inside the shipped skills" begin
        src = fixture()
        secret = joinpath(mktempdir(), "secret.txt")
        write(secret, "not a skill file")
        symlink(secret, joinpath(src, "alpha", "linked.md"))
        symlink(joinpath(src, "beta"), joinpath(src, "gamma"))
        r = Nitro._install_ai_skills(src, mktempdir(); io = quiet)
        @test r.installed == ["alpha", "beta"]
        @test "alpha/linked.md" ∉ r.written
    end
end
end
