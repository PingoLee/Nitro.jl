module DefaultsHost

# Registers `DefaultsHandlers`' handlers in its module body and requests them from its precompile
# workload. While this package precompiles, `DefaultsHandlers` is a closed module, so a default
# cannot be evaluated in the handler's module either (#971).

using Nitro
using PrecompileTools: @compile_workload
using DefaultsHandlers: DefaultsHandlers, VALIDATIONS, create_item, create_item_named, create_item_strict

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
