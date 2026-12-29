## Description #############################################################################
#
# Basic functionality to download files from the internet and cache them locally.
#
############################################################################################

"""
    download_file(
        url::String,
        directory::String,
        filename::String = "";
        kwargs...
    ) -> String

Download the file at `url`, save it to the existing `directory` using `filename`, and return
the path to the saved file. If `filename` is empty, it is extracted from `url`.

A cached file is reused until it expires. The expiration is always measured from the
timestamp recorded for the cached file: the file is downloaded again only if the timestamp
of the remote file, or the current time if `use_remote_timestamp` is `false`, is later than
the recorded timestamp plus `expiry_period`.

If all the download attempts fail, a warning is issued and the cached file is returned, even
if it has expired or if `force_download` is `true`. If there is no cached file, the function
throws. It also throws if the inputs are invalid or if `filename` is empty and `url` does
not contain a filename.

# Keywords

- `expiry_period::Union{DatePeriod, TimePeriod}`: Period added to the timestamp recorded for
    the cached file to obtain the instant at which it expires.
    (**Default**: `Day(7)`)
- `force_download::Bool`: If `true`, the file is downloaded even if the cached file has not
    expired.
    (**Default**: `false`)
- `max_attempts::Int`: Maximum number of attempts to download the file before giving up. It
    must be at least 1.
    (**Default**: `3`)
- `retry_delays::Vector{Int}`: Delays between the download attempts [s]. If the number of
    attempts exceeds the length of this vector, the last delay is used for all the
    subsequent attempts. It must have at least one element.
    (**Default**: `[1, 3]`)
- `use_remote_timestamp::Bool`: If `true`, the timestamp of the remote file is recorded for
    the cached file, which expires when the remote file is newer than it by more than
    `expiry_period`. If `false`, the download time is recorded, and the cached file expires
    when more than `expiry_period` has elapsed since then.
    (**Default**: `true`)

# Extended help

The timestamp [UTC] is recorded in a companion file with the same name as the downloaded
file and the additional extension `.timestamp`. If this file is missing or corrupted, the
cached file is considered expired.

The timestamp of the remote file is obtained from the `Last-Modified` header. If the server
does not provide a valid one, the current time is used instead, and a warning is issued when
the file is downloaded.

A remote file cannot be newer than the current time. Hence, the network is not accessed
until the current time is later than the recorded timestamp plus `expiry_period`, even if
`use_remote_timestamp` is `true`. After that, every call requests the timestamp of the
remote file, and the file itself is downloaded only if the cached file has expired.

## Throws

- `ArgumentError`: If `directory` does not exist, if `max_attempts` is lower than 1, if
    `retry_delays` is empty or has negative elements, or if `filename` is empty and `url`
    does not contain a filename.
- `Downloads.RequestError`: If all the download attempts fail and there is no cached file.

## Examples

```julia-repl
julia> SatelliteToolboxBase.download_file(
           "https://celestrak.org/SpaceData/SW-All.csv",
           "./"
       )
[ Info: Downloading the file 'SW-All.csv' from 'https://celestrak.org/SpaceData/SW-All.csv'...
"./SW-All.csv"

julia> SatelliteToolboxBase.download_file(
           "https://celestrak.org/SpaceData/SW-All.csv",
           "./",
           "space_weather.csv";
           expiry_period = Day(1),
           use_remote_timestamp = false
       )
[ Info: Downloading the file 'space_weather.csv' from 'https://celestrak.org/SpaceData/SW-All.csv'...
"./space_weather.csv"

shell> ls
SW-All.csv
SW-All.csv.timestamp
space_weather.csv
space_weather.csv.timestamp
```
"""
function download_file(
    url::String,
    directory::String,
    filename::String = "";
    expiry_period::Union{DatePeriod, TimePeriod} = Day(7),
    force_download::Bool = false,
    max_attempts::Int = 3,
    retry_delays::Vector{Int} = [1, 3],
    use_remote_timestamp::Bool = true,
)
    max_attempts < 1 &&
        throw(ArgumentError("The maximum number of attempts must be at least 1."))

    isempty(retry_delays) &&
        throw(ArgumentError("The vector with the retry delays must not be empty."))

    any(<(0), retry_delays) &&
        throw(ArgumentError("The retry delays must not be negative."))

    isdir(directory) || throw(ArgumentError("The directory '$directory' does not exist."))

    if isempty(filename)
        filename = _get_filename_from_url(url)

        isempty(filename) && throw(
            ArgumentError(
                "The URL '$url' does not contain a filename. Provide it explicitly."
            ),
        )
    end

    filepath  = joinpath(directory, filename)
    timestamp = _get_file_timestamp(filepath)

    # We need to verify if we must re-download the data.
    if !force_download &&
        !isnothing(timestamp) &&
        !_is_cached_file_expired(url, timestamp, expiry_period, use_remote_timestamp)
        @debug "The cached file '$filepath' ($timestamp) has not expired. Skipping the " *
            "download."

        return filepath
    end

    @info "Downloading the file '$filename' from '$url'..."

    for attempt in 1:max_attempts
        try
            _download_and_replace_file(url, filepath, use_remote_timestamp)
            break
        catch e
            # We must only retry if the download failed. Any other exception, such as a user
            # interruption or a file system error, is not solved by a new attempt.
            e isa Downloads.RequestError || rethrow()

            if attempt < max_attempts
                delay = retry_delays[min(attempt, length(retry_delays))]

                @warn "Failed to download the file '$filename' from '$url' " *
                    "(attempt $attempt of $max_attempts):\n" *
                    "$(sprint(showerror, e))\n" *
                    "Retrying in $delay s..."

                sleep(delay)
                continue
            end

            # All the attempts failed. If an old version of the file exists, we use it
            # instead of throwing an error. Notice that we do not update the recorded
            # timestamp in this case. Hence, the next call will try to download the file
            # again.
            isfile(filepath) || rethrow()

            timestamp_str = isnothing(timestamp) ? "an unknown timestamp" : "$timestamp UTC"

            @warn "All attempts to download the file '$filename' from '$url' failed:\n" *
                "$(sprint(showerror, e))\n" *
                "Using the cached version with $timestamp_str."
        end
    end

    return filepath
end

############################################################################################
#                                    Private Functions                                     #
############################################################################################

"""
    _download_and_replace_file(
        url::String,
        filepath::String,
        use_remote_timestamp::Bool
    ) -> Nothing

Download the file at `url`, replace the file at `filepath` with it, and record its
timestamp, which is the one of the remote file if `use_remote_timestamp` is `true` or the
current time otherwise. If the download fails, throw a `Downloads.RequestError` and keep the
file at `filepath` untouched.
"""
function _download_and_replace_file(
    url::String, filepath::String, use_remote_timestamp::Bool
)
    # We download to a temporary file because a failed download must not destroy a version
    # that was previously downloaded. Its name is unique to avoid conflicts between
    # simultaneous downloads, and it is in the same directory as the output file so that the
    # latter can be replaced atomically.
    tmp_filepath = tempname(dirname(filepath); cleanup = false)

    try
        # `Downloads.request` only returns a `RequestError` if it is called with
        # `throw = false`. Hence, we can assert the type of the output.
        response = Downloads.request(url; output = tmp_filepath)::Downloads.Response

        # `Downloads.request` does not throw if the server answers with an error.
        _is_response_ok(response) || throw(Downloads.RequestError(url, 0, "", response))

        timestamp = use_remote_timestamp ? _get_last_modified(response) : nothing

        if use_remote_timestamp && isnothing(timestamp)
            @warn "The server did not provide a valid 'Last-Modified' header for the " *
                "file '$url'. The current time will be used instead."
        end

        # We use `rename` instead of `mv` because the latter deletes the output file before
        # moving the new one in Julia 1.10.
        Base.rename(tmp_filepath, filepath)
        _set_file_timestamp(filepath, something(timestamp, now(UTC)))
    finally
        rm(tmp_filepath; force = true)
    end

    return nothing
end

"""
    _get_file_timestamp(filepath::String) -> Union{DateTime, Nothing}

Get the timestamp [UTC] recorded for the cached file at `filepath`. If the file does not
exist or if the timestamp file is missing or corrupted, return `nothing`.
"""
function _get_file_timestamp(filepath::String)
    timestamp_filepath = filepath * ".timestamp"

    (!isfile(filepath) || !isfile(timestamp_filepath)) && return nothing

    return tryparse(DateTime, strip(readline(timestamp_filepath)))
end

"""
    _get_filename_from_url(url::String) -> String

Get the filename in `url`, ignoring the host, the query, and the fragment. If `url` does not
contain a filename, return an empty string.
"""
function _get_filename_from_url(url::String)
    path = replace(url, r"^[A-Za-z][A-Za-z0-9+.-]*://[^/?#]*" => "", r"[?#].*$" => "")
    return basename(path)
end

"""
    _get_last_modified(response::Downloads.Response) -> Union{DateTime, Nothing}

Get the timestamp [UTC] in the `Last-Modified` header of `response`. If the header is
missing or cannot be parsed, return `nothing`.
"""
function _get_last_modified(response::Downloads.Response)
    # The names of the HTTP headers are case-insensitive.
    id = findlast(h -> lowercase(first(h)) == "last-modified", response.headers)

    isnothing(id) && return nothing

    return tryparse(
        DateTime, strip(last(response.headers[id])), dateformat"e, d u Y H:M:S G\MT"
    )
end

"""
    _get_remote_timestamp(url::String) -> Union{DateTime, Nothing}

Get the timestamp [UTC] of the remote file at `url` without downloading it. If the request
fails or if the server does not provide a valid timestamp, return `nothing`.
"""
function _get_remote_timestamp(url::String)
    response = try
        Downloads.request(url; method = "HEAD")::Downloads.Response
    catch e
        e isa Downloads.RequestError || rethrow()

        @debug "Failed to obtain the timestamp of the remote file '$url':\n" *
            "$(sprint(showerror, e))"

        return nothing
    end

    # The server can reject `HEAD` requests. In this case, the headers are not related to
    # the remote file.
    return _is_response_ok(response) ? _get_last_modified(response) : nothing
end

"""
    _is_cached_file_expired(
        url::String,
        timestamp::DateTime,
        expiry_period::Union{DatePeriod, TimePeriod},
        use_remote_timestamp::Bool
    ) -> Bool

Check if the cached version of the file at `url`, which has the recorded `timestamp` [UTC],
has expired. This happens if the timestamp of the remote file, or the current time if
`use_remote_timestamp` is `false`, is later than `timestamp` plus `expiry_period`. If the
timestamp of the remote file is not available, the current time is used.
"""
function _is_cached_file_expired(
    url::String,
    timestamp::DateTime,
    expiry_period::Union{DatePeriod, TimePeriod},
    use_remote_timestamp::Bool,
)
    expiry_timestamp = timestamp + expiry_period

    # The remote file cannot be newer than the current time. Hence, if the cached file has
    # not expired with respect to the current time, it has not expired with respect to the
    # remote file either, and we do not need to access the network.
    now(UTC) <= expiry_timestamp && return false

    use_remote_timestamp || return true

    remote_timestamp = _get_remote_timestamp(url)

    return isnothing(remote_timestamp) || (remote_timestamp > expiry_timestamp)
end

"""
    _is_response_ok(response::Downloads.Response) -> Bool

Check if `response` indicates that the request succeeded. Only the HTTP protocol has a
status code. For the others, the request throws if it fails.
"""
function _is_response_ok(response::Downloads.Response)
    proto = response.proto
    is_http = !isnothing(proto) && startswith(lowercase(proto), "http")

    return !is_http || (200 <= response.status < 300)
end

"""
    _set_file_timestamp(filepath::String, timestamp::DateTime) -> Nothing

Record `timestamp` [UTC] for the cached file at `filepath`. This function creates or
overwrites the companion file with the additional extension `.timestamp`.
"""
function _set_file_timestamp(filepath::String, timestamp::DateTime)
    write(filepath * ".timestamp", string(timestamp))
    return nothing
end
