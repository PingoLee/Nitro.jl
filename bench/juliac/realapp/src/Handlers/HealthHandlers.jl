module HealthHandlers

using HTTP
using Nitro

health(req::Request) = Res.json(Dict("status" => "ok"))

end # module
