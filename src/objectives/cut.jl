mutable struct _CutBuffers
    const capacity::Vector{Float64}
    const scratch::Vector{Float64}
    const offsets::Vector{Int}
end

# Monotone unsigned keys for non-NaN Float64, including signed zeros.
@inline function _cut_key(value)
    bits = reinterpret(UInt64, value)
    return signbit(value) ? ~bits : xor(bits, UInt64(1) << 63)
end

# Preserve the sorted summation order. The standard radix sort allocates
# fresh counters even with an explicit scratch vector.
function _sort_cut!(buffers)
    src = buffers.capacity
    if length(src) < 1024 || any(isnan, src)
        return sort!(src; alg = Base.Sort.QuickSort)
    end
    dest = resize!(buffers.scratch, length(src))
    offsets = fill!(resize!(buffers.offsets, 8 * 256), 0)
    @inbounds for v in src
        key = _cut_key(v)
        for pass in 0:7
            offsets[256 * pass + Int((key >> (8 * pass)) & 0xff) + 1] += 1
        end
    end
    @inbounds for pass in 0:7
        first = 256 * pass + 1
        start = 1
        for i in first:(first + 255)
            count = offsets[i]
            offsets[i] = start
            start += count
        end
        for v in src
            bucket = first + Int((_cut_key(v) >> (8 * pass)) & 0xff)
            dest[offsets[bucket]] = v
            offsets[bucket] += 1
        end
        src, dest = dest, src
    end
    return src
end

"""
    o_mincut(graph, values; interdiction = 0)

Sum capacities of arcs from vertices below the separator rank to vertices
above it. For a graph with `n` vertices, `values[n + 1]` is the separator.
Discard the largest `interdiction` crossing capacities before summing.
Repeated calls reuse a private buffer per task, growing it when needed.
"""
function o_mincut(graph, values; interdiction = 0)
    storage = task_local_storage()
    buffers = get(storage, o_mincut, nothing)::Union{Nothing, _CutBuffers}
    if isnothing(buffers)
        buffers = _CutBuffers(Float64[], Float64[], Int[])
    else
        # A custom array may itself evaluate a cut during indexing.
        storage[o_mincut] = nothing
    end
    capacity = empty!(buffers.capacity)
    try
        n = size(graph, 1)
        for j in 1:n
            values[n + 1] < values[j] || continue
            for i in 1:n
                values[i] < values[n + 1] && push!(capacity, graph[i, j])
            end
        end
        _sort_cut!(buffers)
        return sum(@view capacity[1:(end - interdiction)])
    finally
        storage[o_mincut] = buffers
    end
end
