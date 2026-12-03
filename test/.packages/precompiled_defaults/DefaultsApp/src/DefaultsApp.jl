module DefaultsApp

# The handlers and their routes in one package, registered in the module body and requested from
# the precompile workload, as docs/src/tutorial/deployment.md teaches (#971).

using Nitro
using PrecompileTools: @compile_workload

struct ItemIn
    name::String
    quantity::Int
end

# How many times a validator ran: an invalid body must be refused BY the validator, and the
# response alone cannot say so -- every `ValidationError` answers the same generic 400.
const VALIDATIONS = Threads.Atomic{Int}(0)
counted(ok::Bool) = (Threads.atomic_add!(VALIDATIONS, 1); ok)

# The check is on the type (#984): `Nitro.validate(::ItemIn)` runs for every route that binds an
# `ItemIn`, and a stricter check for one route is a wrapper type with a `validate` of its own.
Nitro.validate(item::ItemIn) = counted(item.quantity >= 0)
struct StrictItemIn
    name::String
    quantity::Int
end
Nitro.validate(item::StrictItemIn) = counted(item.quantity >= 0 && !isempty(item.name))

# The extractor declared by its type, positionally and as a keyword (#987), and a wrapper type.
create_item(req, body::Json{ItemIn}) = Dict("name" => body.payload.name)
create_item_named(req; body::Json{ItemIn}) = Dict("name" => body.payload.name)
create_item_strict(req, body::Json{StrictItemIn}) = Dict("name" => body.payload.name)

const app = App(mod = @__MODULE__)
urlpatterns(app, "",
    path("/items", create_item; method = "POST"),
    path("/items/named", create_item_named; method = "POST"),
    path("/items/strict", create_item_strict; method = "POST"))

const TARGETS = ("/items", "/items/named", "/items/strict")
const BODIES = (valid = """{"name":"widget","quantity":3}""",
                invalid = """{"name":"widget","quantity":-1}""")

item_request(target, body) = Nitro.precompile_request("POST", target;
    headers = ["Content-Type" => "application/json"], body)

# (status, validator runs) per "<target> <label>", filled by the workload and serialized with the
# module into its package image.
const WORKLOAD = Dict{String, Tuple{Int, Int}}()

@compile_workload begin
    for target in TARGETS, label in keys(BODIES)
        before = VALIDATIONS[]
        status = Nitro.internalrequest(app, item_request(target, BODIES[label])).status
        WORKLOAD["$target $label"] = (status, VALIDATIONS[] - before)
    end
end

end # module
