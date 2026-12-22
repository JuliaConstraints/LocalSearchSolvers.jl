"""
Interface marker for nonempty solution-pool implementations. `EmptyPool` is a separate sentinel rather than a subtype.
"""
abstract type AbstractPool end

"""
Sentinel used before any configuration has been admitted. It has no best configuration; query `is_empty` or `has_solution` before accessing pool values.
"""
struct EmptyPool end

"""
Pool classification enum: `empty_pool=0`, `halfway_pool=1`, `unsat_pool=2`, `mixed_pool=3`, `full_pool=4`. These are stored compatibility labels; current admission constructs `full_pool` even for infeasible candidates, so use cached configuration feasibility for solution queries.
"""
@enum PoolStatus empty_pool=0 halfway_pool unsat_pool mixed_pool full_pool

"""
Published pool snapshot containing owned configuration copies, the best index, a status and the cached normalized score. Readers must treat published snapshots as immutable; admission creates a replacement.
"""
mutable struct _Pool{T} <: AbstractPool
    best::Int
    configurations::Union{Tuple{Configuration{T}}, Vector{Configuration{T}}}
    status::PoolStatus
    value::Float64
end

const Pool = Union{EmptyPool, _Pool}

"""
    pool([configuration])

Return `EmptyPool()` without an argument, or a one-configuration pool holding an owned copy of `configuration`. The copied score and solution flag are trusted rather than recomputed.
"""
pool() = EmptyPool()
function _copy_pool_configuration(configuration, memo)
    Base.deepcopy_internal(configuration, memo)::typeof(configuration)
end
function _copy_admitted_configuration(config::Configuration{T}) where {T}
    if isbitstype(T) || Base.isbitsunion(T)
        return Configuration(config.solution, config.value, copy(config.values))
    end
    return _copy_pool_configuration(config, IdDict{Any, Any}())
end

function _copy_admitted_configuration(config::Configuration{T}, current::_Pool{T}) where {T}
    if isbitstype(T) || Base.isbitsunion(T)
        # The published indices are detached from the search state and read-only.
        # Preserve the incoming iteration order and allocate only its new values.
        indices = keys(best_values(current))
        incoming = keys(config.values)
        if length(indices) == length(incoming) &&
           all(pair -> isequal(pair...), zip(indices, incoming))
            values = copyto!(similar(indices, T), config.values)
            return Configuration(config.solution, config.value, values)
        end
    end
    return _copy_admitted_configuration(config)
end
_copy_admitted_configuration(config, current) = _copy_admitted_configuration(config)
function pool(config::Configuration)
    _owned_configuration_pool(_copy_admitted_configuration(config))
end

"Build a pool from a detached configuration whose ownership is transferred by the caller."
_owned_configuration_pool(config::Configuration{T}) where {T} = _Pool{T}(
    1, (config,), full_pool, get_value(config))
"""
    pool!(solver)

Draw an assignment when needed, recompute the active cost caches, and attempt to admit that configuration to the solver's shared pool. Admission respects its solution capacity.
"""
function pool!(s)
    has_solution(s) || _draw!(s)
    # Drawing changes the active configuration after `state(s)` computed its
    # aggregate cost. Synchronize all cost caches before snapshotting the pool.
    _compute!(s)
    return _consider_configuration!(s, s.state.configuration)
end

"""
Return whether a pool contains no configurations. The `EmptyPool` sentinel always returns `true`.
"""
is_empty(::EmptyPool) = true
is_empty(pool) = isempty(pool.configurations)
"""
Return the stored best configuration by reference. Requires a nonempty pool; callers must not mutate a published snapshot.
"""
best_config(pool) = pool.configurations[pool.best]
"""
Return the cached normalized best score of a nonempty pool, or the corresponding solver's pool. Feasible minimization scores and infeasible violation scores share this field.
"""
best_value(pool) = pool.value
"""
Return the best configuration's stored assignment dictionary by reference. Requires a nonempty pool; copy it before modification.
"""
best_values(pool) = get_values(best_config(pool))

"""
Return the cached feasibility flag of a configuration, solver state or best pool configuration. `EmptyPool` returns `false`; this query does not re-evaluate constraints.
"""
has_solution(::EmptyPool) = false
has_solution(pool::_Pool) = is_solution(best_config(pool))

# Published pools are immutable by convention: writers build owned snapshots and
# publish with release ordering; readers acquire an immutable, fully built snapshot.
# Readers never contend with the writer while checking a neighboring trajectory.
"""
Acquire-load the solver's published pool reference. The returned snapshot is immutable by convention and may be superseded by another writer.
"""
@inline _pool_snapshot(s) = @atomic :acquire s.pool
"""
Publish a supplied pool reference under the solver's pool lock with release ordering, then return that reference. The caller must supply a fully built snapshot.
"""
function _replace_pool!(s, value)
    lock(s.pool_lock) do
        @atomic :release s.pool=value
    end
    return value
end
"""
Count cached feasible configurations in a pool, returning zero for an empty pool.
"""
_solution_count(p) = is_empty(p) ? 0 : count(is_solution, p.configurations)
"""
Compare the acquired pool's feasible configuration count with the configured `solutions` limit.
"""
_solution_limit_reached(s) = _solution_count(_pool_snapshot(s)) >=
                             get_option(s, Val(:solutions))
"""
Compare the stored assignment dictionaries of two configurations for equality.
"""
_same_assignment(a, b) = get_values(a) == get_values(b)
_exclusive_pool(s, candidate) = nothing

# Local prepared sessions serialize readers and writers under their session
# lock. All other solvers continue to publish detached, immutable snapshots.
struct _ExclusiveFrontier
    slots::Vector{Configuration{Int}}
    published::_Pool{Int}
end

function _store_assignment!(dest, source)
    for id in keys(dest.values)
        dest.values[id] = source.values[id]
    end
    dest.solution = source.solution
    dest.value = source.value
    return dest
end

function _publish_frontier!(bank::_ExclusiveFrontier, n)
    p = bank.published
    rows = p.configurations::Vector{Configuration{Int}}
    resize!(rows, n)
    for i in 1:n
        rows[i] = bank.slots[i]
    end
    p.value = bank.slots[1].value
    return p
end

function _admit_frontier!(bank, current, candidate, capacity)
    slots = bank.slots
    length(slots) == capacity || throw(ArgumentError("Exclusive pool capacity changed"))
    if !is_solution(candidate) || !has_solution(current)
        _store_assignment!(slots[1], candidate)
        return _publish_frontier!(bank, 1)
    end
    rows = current.configurations
    n = length(rows)
    # A reset may have restored a detached snapshot.
    if current !== bank.published
        for i in 1:n
            _store_assignment!(slots[i], rows[i])
        end
    end
    # Ordinary admission stable-sorts [candidate; distinct incumbents].
    # Replace a duplicate or the worst entry, inserting before equal scores.
    index = min(n + 1, capacity)
    for i in 1:n
        if _same_assignment(slots[i], candidate)
            index = i
            break
        end
    end
    incoming = _store_assignment!(slots[index], candidate)
    count = max(n, index)
    while index > 1 && !isless(slots[index - 1].value, incoming.value)
        slots[index] = slots[index - 1]
        index -= 1
    end
    slots[index] = incoming
    return _publish_frontier!(bank, count)
end
"""
Decide whether a candidate merits admission: reject NaN scores, prefer feasibility, then compare normalized scores and duplicate assignments within the requested capacity. No callbacks are evaluated.
"""
function _configuration_improves(current, candidate, capacity)
    isnan(get_value(candidate)) && return false
    is_empty(current) && return true
    feasible = is_solution(candidate)
    incumbent_feasible = has_solution(current)
    feasible != incumbent_feasible && return feasible
    capacity == 1 && return get_value(candidate) < best_value(current)
    duplicate = findfirst(c -> _same_assignment(c, candidate), current.configurations)
    duplicate !== nothing &&
        return get_value(candidate) < get_value(current.configurations[duplicate])
    get_value(candidate) < best_value(current) && return true
    return feasible && capacity > 1 &&
           (length(current.configurations) < capacity ||
            get_value(candidate) < get_value(last(current.configurations)))
end
"""
Try to admit a configuration using a quick snapshot check and recheck under the lock if the snapshot changed. Retain at most the configured number of best distinct feasible assignments. With `take_ownership=true`, the caller transfers a detached candidate and must no longer modify it. Return whether publication occurred.
"""
function _consider_configuration!(s, candidate; take_ownership::Bool = false)
    capacity = get_option(s, Val(:solutions))
    observed = _pool_snapshot(s)
    _configuration_improves(observed, candidate, capacity) || return false
    lock(s.pool_lock)
    try
        current = _pool_snapshot(s)
        current === observed || _configuration_improves(current, candidate, capacity) ||
            return false
        @ls_diagnostic s :summary :pool_replace reason=:admission proposed_score=get_value(candidate) proposed_values=collect(
            get_values(candidate)
        )
        resident = _exclusive_pool(s, candidate)
        if resident isa _ExclusiveFrontier
            @atomic :release s.pool=_admit_frontier!(resident, current, candidate, capacity)
            return true
        elseif resident !== nothing && capacity == 1
            config = best_config(resident)
            for id in keys(config.values)
                config.values[id] = candidate.values[id]
            end
            config.solution = candidate.solution
            config.value = resident.value = candidate.value
            @atomic :release s.pool=resident
            return true
        end
        owned = take_ownership ? candidate :
                _copy_admitted_configuration(candidate, current)
        replacement = if capacity > 1
            retained = [owned]
            if is_solution(candidate) && has_solution(current)
                for configuration in current.configurations
                    _same_assignment(configuration, candidate) && continue
                    push!(retained, configuration)
                end
                sort!(retained; by = get_value, alg = Base.Sort.MergeSort)
                resize!(retained, min(capacity, length(retained)))
                # Copy only the surviving incumbents and preserve aliases among them.
                memo = IdDict{Any, Any}()
                for index in eachindex(retained)
                    configuration = retained[index]
                    configuration === owned && continue
                    retained[index] = _copy_pool_configuration(configuration, memo)
                end
            end
            _Pool(1, retained, full_pool, get_value(first(retained)))
        else
            _owned_configuration_pool(owned)
        end
        @atomic :release s.pool=replacement
        return true
    finally
        unlock(s.pool_lock)
    end
end
"""
Return whether any configuration in a nonempty incoming pool would improve the current pool under the supplied capacity.
"""
function _pool_improves(current, incoming, capacity = 1)
    return !is_empty(incoming) &&
           any(c -> _configuration_improves(current, c, capacity), incoming.configurations)
end
