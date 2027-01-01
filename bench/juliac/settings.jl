# `Nitro.load_settings` in a trimmed executable (#1248): the struct has every shape the loader fills.
#
#   ENTRY=settings bench/juliac/build.sh unsafe-warn
#   MAIL_KEY=x bench/juliac/out/nitro-settings-unsafe-warn bench/juliac/settings_good.toml
#   bench/juliac/out/nitro-settings-unsafe-warn bench/juliac/settings_bad.toml     # lists 9 problems, exits 1
#
# It prints names and values that are not secret. For a file it refuses it lists the problems on
# `Core.stderr` and exits with 1. The verifier's count is 0, and a build with none prints no
# `Trim verify finished` line.
using Nitro

Base.@kwdef struct Mail
    from::String = "shop@example.org"
    retries::Int = 3
    key::SecretString                                # required, inside a nested struct
end
Base.@kwdef struct Limits
    low::Int = 1
    high::Int = 9
end
Base.@kwdef struct Optional                          # enough of them that no call can be split by their types
    a::Union{Nothing, String} = nothing
    b::Union{Nothing, Int} = nothing
    c::Union{Nothing, Float64} = nothing
    d::Union{Nothing, Bool} = nothing
    e::Union{Nothing, SecretString} = nothing
    f::Union{Nothing, Vector{String}} = nothing
end
Base.@kwdef struct ShopSettings
    name::String                                     # required
    page_size::Int = 50
    ratio::Float64 = 0.5
    tags::Vector{String} = ["new"]
    keys::Dict{String, SecretString} = Dict{String, SecretString}()
    note::Union{Nothing, String} = nothing
    limits::Limits = Limits(high = 20)               # a default that is itself a struct
    title::String = string("shop ", name)            # computed from another field
    mail::Mail
    optional::Optional = Optional()
end
Nitro.validate(l::Limits) = l.low < l.high
const AppConfig = Nitro.Settings{ShopSettings}

function report(config::AppConfig)
    s = config.custom
    println(Core.stdout, "server ", config.server.host, " ", config.server.port)
    println(Core.stdout, "name ", s.name, ", title ", s.title, ", page_size ", s.page_size)
    println(Core.stdout, "tags ", join(s.tags, " "), ", keys ", join(sort!(collect(keys(s.keys))), " "))
    println(Core.stdout, "ratio_is_two ", s.ratio == 2, ", note_is_set ", s.note !== nothing)
    println(Core.stdout, "limits ", s.limits.low, " ", s.limits.high, ", mail ", s.mail.from, " ", s.mail.retries)
    o = s.optional
    println(Core.stdout, "optional_b_is_2 ", o.b == 2, ", a_is_set ", o.a !== nothing)
    for entry in config.record.entries
        println(Core.stdout, "set ", entry.path, isempty(entry.variable) ? "" : " from " * entry.variable)
    end
end

function (@main)(args::Vector{String})::Cint
    if length(args) != 1
        println(Core.stderr, "usage: nitro-settings-<mode> <settings.toml>")
        return Cint(2)
    end
    config = try
        Nitro.load_settings(AppConfig, args[1]; env_names = ("custom.mail.key" => "MAIL_KEY",))
    catch e
        # An `ArgumentError` of the loader names paths and variables, never a value.
        text = e isa ArgumentError ? e.msg : "the loader failed"
        println(Core.stderr, text isa String ? text : "the loader failed")
        return Cint(1)
    end
    report(config)
    return Cint(0)
end
