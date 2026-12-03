module DefaultsHandlers

# Handlers only, no routes: `DefaultsHost` registers them from its own module body and workload,
# while this module is closed (#971).

using Nitro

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

end # module
