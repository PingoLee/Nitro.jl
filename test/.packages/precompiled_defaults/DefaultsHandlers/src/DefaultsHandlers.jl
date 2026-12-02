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

valid_item(item::ItemIn) = counted(item.quantity >= 0)

# Untyped parameters defaulting to an extractor: the shape #971 reports. The first one's validator
# is a closure (lowered as `%new` of its type), the second a named function (a `GlobalRef`).
create_item(req, body = Json{ItemIn}(item -> counted(item.quantity >= 0))) =
    Dict("name" => body.payload.name)
create_item_named(req, body = Json{ItemIn}(valid_item)) = Dict("name" => body.payload.name)
# A conditional default (#974): `STRICT` picks the validating extractor. Before #974 both branches
# ran at registration and the last one, without a validator, was bound.
const STRICT = true
create_item_strict(req, body = STRICT ? Json{ItemIn}(valid_item) : Json{ItemIn}()) =
    Dict("name" => body.payload.name)

end # module
