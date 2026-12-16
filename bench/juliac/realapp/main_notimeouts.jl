# bench/h1-conn-budget (MEASUREMENT BRANCH ONLY): `main.jl` with both connection timeouts off
# (`read_header_timeout = 0, idle_timeout = 0`): no deadline work in the loop at all.
using RealApp

function (@main)(args::Vector{String})::Cint
    RealApp.main(; host = "127.0.0.1", async = false, read_header_timeout = 0, idle_timeout = 0)
    return Cint(0)
end
