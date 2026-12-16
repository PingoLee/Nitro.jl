@testitem "TimeZone extension" tags=[:extension, :network] setup=[NitroCommon] begin
using HTTP
using JSON
using TimeZones
using Nitro

# This is the default format given from JS when creating a new date and calling toISOString()
@testset "UTC ISO 8601 String Parsing Test" begin
    dt = parse(ZonedDateTime, "2025-01-01T20:30:20.620Z")
    @test dt isa ZonedDateTime
    @test year(dt) == 2025
    @test month(dt) == 1
    @test day(dt) == 1
    @test hour(dt) == 20
    @test minute(dt) == 30
    @test second(dt) == 20
    @test millisecond(dt) == 620
end

# For all other timezones, the offset is included in the string like this
@testset "Offset ISO 8601 String Parsing Test" begin 
    dt = parse(ZonedDateTime, "2025-02-02T22:25:31.035+07:00")
    @test dt isa ZonedDateTime
    @test year(dt) == 2025
    @test month(dt) == 2
    @test day(dt) == 2
    @test hour(dt) == 22
    @test minute(dt) == 25
    @test second(dt) == 31
    @test millisecond(dt) == 35
end

# Test using it directly as a path parameter
struct TimePayload
    time::ZonedDateTime
end

urlpatterns("",
    path("/time/{time}", function(req, time::ZonedDateTime)
        return "current date: $time" |> Res.send
    end, method="GET"),
    path("/time", function(req, payload::Json{TimePayload})
        return "The date is $(payload.payload.time)" |> Res.send
    end, method="POST"),
)

port = get_free_port()
localhost = "http://$HOST:$port"
serve(host=HOST, port=port, async=true, show_banner=false, access_log=nothing)

@testset "Test ZonedDateTime as a Path Param" begin 
    r = HTTP.get("$localhost/time/2025-02-02T22:25:31.035+07:00")
    @test r.status == 200
    @test HTTP.header(r, "Content-Type") == "text/plain; charset=utf-8"
    @test text(from_http(r)) == "current date: 2025-02-02T22:25:31.035+07:00"
end

@testset "Test ZonedDateTime within a json body" begin 
    r = HTTP.post("$localhost/time", ["Content-Type" => "application/json"],
                  JSON.json(Dict("time" => "2025-02-02T22:25:31.035+07:00")))
    @test r.status == 200
    @test HTTP.header(r, "Content-Type") == "text/plain; charset=utf-8"
    @test text(from_http(r)) == "The date is 2025-02-02T22:25:31.035+07:00"
end

terminate()

end