## Description #############################################################################
#
# Tests related to the file downloads.
#
# All the tests use a local HTTP server. Hence, they do not require internet access.
#
############################################################################################

# Function under test.
const _download_file = SatelliteToolboxBase.download_file

"""
    _http_date(timestamp::DateTime) -> String

Convert `timestamp` [UTC] to the format used in the HTTP headers.
"""
_http_date(timestamp::DateTime) = Dates.format(timestamp, Dates.RFC1123Format) * " GMT"

"""
    _with_server(f::Function, handler::Function) -> Any

Call `f(url, requests, server)` while a local HTTP server is running at `url`. The vector
`requests` stores the received requests as `"<METHOD> <TARGET>"`. The answer to each one is
obtained by calling `handler(method, target)`, which must return the status, the headers,
and the body.
"""
function _with_server(f::Function, handler::Function)
    port, server = listenany(ip"127.0.0.1", 0)
    requests = String[]

    @async while isopen(server)
        socket = try
            accept(server)
        catch
            # The server was closed.
            break
        end

        @async try
            method, target = split(readline(socket))

            # Skip the request headers.
            while !isempty(readline(socket))
            end

            push!(requests, "$method $target")
            status, headers, body = handler(method, target)

            write(socket, "HTTP/1.1 $status Status\r\nConnection: close\r\n")
            write(socket, "Content-Length: $(sizeof(body))\r\n")
            foreach(h -> write(socket, "$(first(h)): $(last(h))\r\n"), headers)
            write(socket, "\r\n")
            method == "HEAD" || write(socket, body)
        catch e
            # The client can close the connection before receiving the entire answer.
            e isa Base.IOError || rethrow()
        finally
            close(socket)
        end
    end

    try
        return f("http://127.0.0.1:$port", requests, server)
    finally
        close(server)
    end
end

"""
    _create_cached_file(directory::String, timestamp::Any) -> String

Create the cached file `file.txt` in `directory` with the content `old` and the recorded
`timestamp`. Return the path to the file.
"""
function _create_cached_file(directory::String, timestamp::Any)
    filepath = joinpath(directory, "file.txt")
    write(filepath, "old")
    write(filepath * ".timestamp", string(timestamp))
    return filepath
end

"""
    _recorded_timestamp(filepath::String) -> DateTime

Read the timestamp [UTC] recorded for the cached file at `filepath`.
"""
_recorded_timestamp(filepath::String) = DateTime(read(filepath * ".timestamp", String))

@testset "First Download" begin
    remote_timestamp = DateTime(2026, 1, 2, 3, 4, 5)

    # The header names are case-insensitive.
    for header in ("Last-Modified", "last-modified")
        handler(_, _) = (200, [header => _http_date(remote_timestamp)], "new")

        _with_server(handler) do url, requests, _
            mktempdir() do dir
                filepath = @test_logs (:info, r"Downloading the file 'file.txt'") begin
                    _download_file("$url/file.txt", dir)
                end

                @test filepath == joinpath(dir, "file.txt")
                @test read(filepath, String) == "new"
                @test _recorded_timestamp(filepath) == remote_timestamp
                @test requests == ["GET /file.txt"]
                @test sort(readdir(dir)) == ["file.txt", "file.txt.timestamp"]
            end
        end
    end
end

@testset "Expiration using the Remote Timestamp" begin
    # The recorded timestamp must be old enough so that the current time is always later
    # than the instant at which the file expires.
    timestamp = floor(now(UTC), Second) - Day(60)

    for (expiry_period, remote_age, expired) in (
        (Day(7), Day(0), false),
        (Day(7), Day(6), false),
        (Day(7), Day(7), false),
        (Day(7), Day(7) + Second(1), true),
        (Day(7), Day(30), true),
        (Day(31), Day(30), false),
        (Hour(12), Hour(13), true),
        (Day(0), Day(0), false),
        (Day(0), Second(1), true),
    )
        remote_timestamp = timestamp + remote_age
        handler(_, _) = (200, ["Last-Modified" => _http_date(remote_timestamp)], "new")

        _with_server(handler) do url, requests, _
            mktempdir() do dir
                filepath = _create_cached_file(dir, timestamp)
                logs = expired ? ((:info, r"Downloading"),) : ()

                @test_logs logs... _download_file(
                    "$url/file.txt", dir; expiry_period = expiry_period
                )

                if expired
                    @test requests == ["HEAD /file.txt", "GET /file.txt"]
                    @test read(filepath, String) == "new"
                    @test _recorded_timestamp(filepath) == remote_timestamp
                else
                    @test requests == ["HEAD /file.txt"]
                    @test read(filepath, String) == "old"
                    @test _recorded_timestamp(filepath) == timestamp
                end
            end
        end
    end
end

@testset "Expiration using the Current Time" begin
    # The remote timestamp must be ignored.
    handler(_, _) = (200, ["Last-Modified" => _http_date(DateTime(2020))], "new")

    for (age, expired) in ((Day(6), false), (Day(8), true))
        _with_server(handler) do url, requests, _
            mktempdir() do dir
                timestamp = now(UTC) - age
                filepath = _create_cached_file(dir, timestamp)
                logs = expired ? ((:info, r"Downloading"),) : ()

                @test_logs logs... _download_file(
                    "$url/file.txt", dir; use_remote_timestamp = false
                )

                if expired
                    @test requests == ["GET /file.txt"]
                    @test read(filepath, String) == "new"
                    @test abs(now(UTC) - _recorded_timestamp(filepath)) < Minute(1)
                else
                    @test isempty(requests)
                    @test read(filepath, String) == "old"
                    @test _recorded_timestamp(filepath) == timestamp
                end
            end
        end
    end
end

@testset "Network is not Accessed before the Expiration" begin
    handler(_, _) = (200, ["Last-Modified" => _http_date(now(UTC))], "new")

    _with_server(handler) do url, requests, server
        mktempdir() do dir
            filepath = _create_cached_file(dir, now(UTC) - Day(6))

            @test_logs _download_file("$url/file.txt", dir)
            @test isempty(requests)

            # The function must also work offline.
            close(server)
            @test_logs _download_file("$url/file.txt", dir)
            @test read(filepath, String) == "old"
        end
    end
end

@testset "Forced Download" begin
    handler(_, _) = (200, ["Last-Modified" => _http_date(DateTime(2026))], "new")

    _with_server(handler) do url, requests, _
        mktempdir() do dir
            filepath = _create_cached_file(dir, now(UTC))

            @test_logs (:info, r"Downloading") _download_file(
                "$url/file.txt", dir; force_download = true
            )

            @test requests == ["GET /file.txt"]
            @test read(filepath, String) == "new"
        end
    end
end

@testset "Corrupted Timestamp" begin
    handler(_, _) = (200, ["Last-Modified" => _http_date(DateTime(2026))], "new")

    for timestamp in ("", "corrupted")
        _with_server(handler) do url, requests, _
            mktempdir() do dir
                filepath = _create_cached_file(dir, timestamp)

                @test_logs (:info, r"Downloading") _download_file("$url/file.txt", dir)
                @test requests == ["GET /file.txt"]
                @test read(filepath, String) == "new"
                @test _recorded_timestamp(filepath) == DateTime(2026)
            end
        end
    end
end

@testset "Remote Timestamp not Available" begin
    # Missing or invalid header.
    for headers in (Pair{String, String}[], ["Last-Modified" => "invalid"])
        handler(_, _) = (200, headers, "new")

        _with_server(handler) do url, requests, _
            mktempdir() do dir
                filepath = _create_cached_file(dir, now(UTC) - Day(8))

                @test_logs(
                    (:info, r"Downloading"),
                    (:warn, r"did not provide a valid 'Last-Modified' header"),
                    _download_file("$url/file.txt", dir)
                )

                @test requests == ["HEAD /file.txt", "GET /file.txt"]
                @test read(filepath, String) == "new"
                @test abs(now(UTC) - _recorded_timestamp(filepath)) < Minute(1)
            end
        end
    end

    # The server rejects `HEAD` requests. The header in the rejection must be ignored.
    function no_head_handler(method, _)
        headers = ["Last-Modified" => _http_date(DateTime(2020))]
        return method == "HEAD" ? (405, headers, "") : (200, headers, "new")
    end

    _with_server(no_head_handler) do url, requests, _
        mktempdir() do dir
            filepath = _create_cached_file(dir, now(UTC) - Day(8))

            @test_logs (:info, r"Downloading") _download_file("$url/file.txt", dir)
            @test requests == ["HEAD /file.txt", "GET /file.txt"]
            @test read(filepath, String) == "new"
            @test _recorded_timestamp(filepath) == DateTime(2020)
        end
    end
end

@testset "Redirection" begin
    # The timestamp must be obtained from the final answer.
    function handler(_, target)
        target == "/file.txt" && return (
            302,
            ["Location" => "/new", "Last-Modified" => _http_date(DateTime(2020))],
            "",
        )

        return (200, Pair{String, String}[], "new")
    end

    _with_server(handler) do url, requests, _
        mktempdir() do dir
            filepath = @test_logs(
                (:info, r"Downloading"),
                (:warn, r"did not provide a valid 'Last-Modified' header"),
                _download_file("$url/file.txt", dir)
            )

            @test requests == ["GET /file.txt", "GET /new"]
            @test read(filepath, String) == "new"
            @test abs(now(UTC) - _recorded_timestamp(filepath)) < Minute(1)
        end
    end
end

@testset "Failed Downloads" begin
    handler(_, _) = (500, Pair{String, String}[], "error")

    _with_server(handler) do url, requests, server
        # == Without a Cached File =========================================================

        mktempdir() do dir
            @test_logs(
                (:info, r"Downloading"),
                (:warn, r"attempt 1 of 3"),
                (:warn, r"attempt 2 of 3"),
                @test_throws Downloads.RequestError _download_file(
                    "$url/file.txt", dir; retry_delays = [0]
                )
            )

            @test requests == fill("GET /file.txt", 3)
            @test isempty(readdir(dir))
        end

        # == With a Cached File ============================================================

        mktempdir() do dir
            timestamp = now(UTC) - Day(8)
            filepath = _create_cached_file(dir, timestamp)

            # Server with errors.
            @test_logs(
                (:info, r"Downloading"),
                (:warn, r"attempt 1 of 2"),
                (:warn, r"All attempts .* failed.*Using the cached version"s),
                _download_file("$url/file.txt", dir; max_attempts = 2, retry_delays = [0])
            )

            # Server offline.
            close(server)

            @test_logs(
                (:info, r"Downloading"),
                (:warn, r"All attempts .* failed.*Using the cached version"s),
                _download_file(
                    "$url/file.txt", dir; force_download = true, max_attempts = 1
                )
            )

            @test read(filepath, String) == "old"
            @test _recorded_timestamp(filepath) == timestamp
            @test sort(readdir(dir)) == ["file.txt", "file.txt.timestamp"]
        end
    end
end

@testset "User Interruption" begin
    received = Channel{Nothing}(1)
    release  = Channel{Nothing}(1)

    function handler(_, _)
        put!(received, nothing)
        take!(release)
        return (200, Pair{String, String}[], "new")
    end

    _with_server(handler) do url, requests, _
        mktempdir() do dir
            filepath = _create_cached_file(dir, now(UTC))

            @test_logs (:info, r"Downloading") begin
                task = @async _download_file(
                    "$url/file.txt",
                    dir;
                    force_download = true,
                    use_remote_timestamp = false,
                )

                # Interrupt the function while it is waiting for the answer.
                take!(received)
                schedule(task, InterruptException(); error = true)

                @test_throws TaskFailedException wait(task)
                @test task.result isa InterruptException
                put!(release, nothing)
            end

            @test requests == ["GET /file.txt"]
            @test read(filepath, String) == "old"
            @test sort(readdir(dir)) == ["file.txt", "file.txt.timestamp"]
        end
    end
end

@testset "Simultaneous Downloads" begin
    # The first download only finishes after the second one. We use a large body so that the
    # data is written to the disk in multiple steps.
    received = Channel{Nothing}(1)
    release  = Channel{Nothing}(1)
    bodies   = ("A"^1_000_000, "B"^1_000_000)

    function handler(_, target)
        target == "/second/file.txt" && return (200, Pair{String, String}[], bodies[2])

        put!(received, nothing)
        take!(release)
        return (200, Pair{String, String}[], bodies[1])
    end

    _with_server(handler) do url, _, _
        mktempdir() do dir
            download(path) = _download_file(
                "$url/$path/file.txt",
                dir;
                max_attempts = 1,
                use_remote_timestamp = false,
            )

            @test_logs (:info, r"Downloading") (:info, r"Downloading") begin
                first_download = @async download("first")
                take!(received)

                filepath = download("second")
                @test read(filepath, String) == bodies[2]

                put!(release, nothing)
                @test fetch(first_download) == filepath
                @test read(filepath, String) == bodies[1]
            end

            @test sort(readdir(dir)) == ["file.txt", "file.txt.timestamp"]
        end
    end
end

@testset "Filenames" begin
    get_filename = SatelliteToolboxBase._get_filename_from_url

    @test get_filename("https://test.com/file.txt") == "file.txt"
    @test get_filename("https://test.com/dir/file.txt") == "file.txt"
    @test get_filename("https://test.com/file.txt?a=1&b=c/d") == "file.txt"
    @test get_filename("https://test.com/file.txt#section/1") == "file.txt"
    @test get_filename("file:///dir/file.txt") == "file.txt"
    @test get_filename("https://test.com") == ""
    @test get_filename("https://test.com/") == ""
    @test get_filename("https://test.com/dir/") == ""
    @test get_filename("https://test.com?a=b/c") == ""

    # Filename provided by the user.
    handler(_, _) = (200, ["Last-Modified" => _http_date(DateTime(2026))], "new")

    _with_server(handler) do url, requests, _
        mktempdir() do dir
            filepath = @test_logs (:info, r"Downloading") _download_file(url, dir, "a.txt")
            @test filepath == joinpath(dir, "a.txt")
            @test read(filepath, String) == "new"
        end
    end
end

@testset "Other Protocols" begin
    mktempdir() do dir
        source = joinpath(dir, "source.txt")
        write(source, "new")

        # The path in Windows must start with `/` and use `/` as the separator.
        path = replace(source, '\\' => '/')
        url  = "file://" * (startswith(path, '/') ? path : "/" * path)

        filepath = @test_logs (:info, r"Downloading") _download_file(
            url, dir, "file.txt"; use_remote_timestamp = false
        )

        @test read(filepath, String) == "new"
    end
end

@testset "Invalid Inputs" begin
    url = "https://test.com/file.txt"

    mktempdir() do dir
        @test_throws ArgumentError _download_file("https://test.com", dir)
        @test_throws ArgumentError _download_file("https://test.com/", dir)
        @test_throws ArgumentError _download_file(url, joinpath(dir, "missing"))
        @test_throws ArgumentError _download_file(url, dir; max_attempts = 0)
        @test_throws ArgumentError _download_file(url, dir; retry_delays = Int[])
        @test_throws ArgumentError _download_file(url, dir; retry_delays = [1, -1])
        @test isempty(readdir(dir))
    end
end
