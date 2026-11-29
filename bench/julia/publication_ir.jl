# #618, session 12: the LLVM IR of the functions that publish a grown array into a global slot
# without the readers taking the lock: `rings_size` and `sstates_size` (the candidate) and
# `multiq_size` (stock). Prints each function's optimized IR, raw (with metadata), whole.
#   julia --startup-file=no bench/julia/publication_ir.jl
# Reads only; changes nothing. On a build without the candidate, only `multiq_size` is printed.
using InteractiveUtils
const P = Base.Partr
targets = Any[(:multiq_size, (Int8,))]
isdefined(P, :rings_size) && push!(targets, (:rings_size, (Int8,)))
isdefined(P, :sstates_size) && push!(targets, (:sstates_size, (Int,)))
println("# ", VERSION, " ", Base.GIT_VERSION_INFO.commit_short)
for (name, types) in targets
    println("--- LLVM IR of Base.Partr.", name, types)
    code_llvm(stdout, getfield(P, name), types; raw = true, optimize = true, debuginfo = :none)
    println("--- end of ", name)
end
