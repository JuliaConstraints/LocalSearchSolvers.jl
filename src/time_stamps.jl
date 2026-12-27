"""
Mutable wall-clock timestamps for model, initialization, thread/process startup, local run and shutdown phases. The one-argument constructor sets `ts0` and initializes the other six fields to zero.
"""
mutable struct TimeStamps # seconds
    ts0::Float64 # model construction start
    ts1::Float64 # ts1 ≤ _init!
    ts2::Float64 # _init! ≤ ts2 ≤ @threads
    ts3::Float64 # @threads ≤ ts3 ≤ remote_start
    ts4::Float64 # remote_start ≤ ts4 ≤ main_run
    ts5::Float64 # main_run ≤ ts5 ≤ remote_stop
    ts6::Float64 # remote_stop ≤ ts6
end

function TimeStamps(ts::Float64 = zero(Float64))
    t = zero(Float64)
    return TimeStamps(ts, t, t, t, t, t, t)
end
TimeStamps(model::_Model) = TimeStamps(get_time_stamp(model))

add_time!(stamps::TimeStamps, ts, ::Val{1}) = stamps.ts1 = ts
add_time!(stamps::TimeStamps, ts, ::Val{2}) = stamps.ts2 = ts
add_time!(stamps::TimeStamps, ts, ::Val{3}) = stamps.ts3 = ts
add_time!(stamps::TimeStamps, ts, ::Val{4}) = stamps.ts4 = ts
add_time!(stamps::TimeStamps, ts, ::Val{5}) = stamps.ts5 = ts
add_time!(stamps::TimeStamps, ts, ::Val{6}) = stamps.ts6 = ts

@inline add_time!(stamps::TimeStamps, i) = add_time!(stamps, time(), Val(i))

"""
Read a recorded phase timestamp by integer or `Val` index. Legacy index zero returns `ts1`, just like index one; unsupported indices have no method.
"""
get_time(stamps::TimeStamps, ::Val{0}) = stamps.ts1
get_time(stamps::TimeStamps, ::Val{1}) = stamps.ts1
get_time(stamps::TimeStamps, ::Val{2}) = stamps.ts2
get_time(stamps::TimeStamps, ::Val{3}) = stamps.ts3
get_time(stamps::TimeStamps, ::Val{4}) = stamps.ts4
get_time(stamps::TimeStamps, ::Val{5}) = stamps.ts5
get_time(stamps::TimeStamps, ::Val{6}) = stamps.ts6

get_time(stamps::TimeStamps, i) = get_time(stamps, Val(i))

"""
Return phase durations in seconds from recorded timestamps. Values are arithmetic differences, not validated monotonic measurements; the legacy model duration is zero because indices zero and one both read `ts1`.
"""
function time_info(stamps::TimeStamps)
    info = Dict([
        :model => get_time(stamps, 1) - get_time(stamps, 0),
        :init => get_time(stamps, 2) - get_time(stamps, 1),
        :threads_start => get_time(stamps, 3) - get_time(stamps, 2),
        :remote_start => get_time(stamps, 4) - get_time(stamps, 3),
        :local_run => get_time(stamps, 5) - get_time(stamps, 4),
        :remote_stop => get_time(stamps, 6) - get_time(stamps, 5),
        :total_run => get_time(stamps, 6) - get_time(stamps, 1),
        :model_and_run => get_time(stamps, 6) - get_time(stamps, 0)
    ])
    return info
end
