# bench/h1-conn-budget (MEASUREMENT BRANCH ONLY): `main.jl` with the connection loop's V-dl variant.
using RealApp
import Nitro

function (@main)(args::Vector{String})::Cint
    Nitro.Core._H1_CONN_VARIANT[] = :dl
    RealApp.main(; host = "127.0.0.1", async = false)
    return Cint(0)
end
