# Included inside LocalSearchSolversMetaStrategistExt.
"""
Resolve runtime/auto/full/incremental policy against initialized invariant support. Explicit full/incremental policy contradictions raise `ArgumentError` to prevent stale caches.
"""
function select_cost_update(policy, state)
    incremental = LS._has_incremental(state)
    policy == :runtime && return LS.RuntimeCostUpdate()
    policy == :auto && return incremental ? LS.IncrementalCostUpdate() : LS.FullCostUpdate()
    # Mixing a full update with stateful invariants can invalidate their caches.
    (policy == :incremental) == incremental ||
        throw(ArgumentError("cost update policy contradicts initialized invariant contract"))
    return incremental ? LS.IncrementalCostUpdate() : LS.FullCostUpdate()
end

"""
Build a bounded-depth provenance description, excluding runtime counters/tables. Mutable arrays/dictionaries and excessive nesting become explicit unknown descriptors rather than being serialized.
"""
function component_value(x, depth = 0)
    x isa Union{Nothing, Bool, Symbol, String, Integer, AbstractFloat} && return x
    x isa Tuple && return map(v -> component_value(v, depth + 1), x)
    depth > 8 && return (; status = :unknown, reason = :nested_component)
    if x isa AbstractArray || x isa AbstractDict
        return (; status = :unknown, reason = :mutable_configuration_requires_descriptor)
    end
    return component_record(x, depth)
end

@generated function component_record(x::T, depth::Int) where {T}
    excluded = (:description, :tabu_list, :index, :current, :last_restart,
        :resets, :pending, :refresh, :current_objective)
    # Built-in exclusion scratch belongs to the runtime owner, not its policy
    # configuration/provenance. Keep user-defined component descriptors intact.
    T <: Union{LS.KeenTabu, LS.WeakTabu, LS.EventTabu} &&
        (excluded = (excluded..., :workspace))
    names = Tuple(name for name in fieldnames(T) if !(name in excluded))
    parameters = Tuple(p isa Union{Bool, Symbol, Number} ? p : string(p)
    for p in T.parameters)
    fields = [:(component_value(getfield(x, $(QuoteNode(name))), depth + 1))
              for name in names]
    return :((implementation = $(string(parentmodule(T), '.', nameof(T))),
        type_configuration = $(QuoteNode(parameters)), parameters = NamedTuple{$(QuoteNode(names))}(($(fields...),))))
end
"""
Return a component's configuration descriptor through `component_value`. Custom mutable components should provide their own descriptor overload.
"""
LS.strategy_descriptor(strategy) = component_value(strategy)
"""
Combine the strategy's declared plan with descriptors of the six actually bound policy components.
"""
function component_description(strategy)
    return (; declared = strategy.description,
        bound = NamedTuple{(
            :selection, :neighborhood, :depth, :acceptance, :restart, :tabu)}(
            map(
            LS.strategy_descriptor,
            (strategy.variable_selection, strategy.neighborhood, strategy.depths,
                strategy.acceptance, strategy.restart, strategy.tabu)
        )))
end

# The registries prevent concurrent ownership without retaining solvers.
"Weak identity keys with explicit pruning; no dynamic equality or GC finalizer callbacks."
mutable struct WeakIdentityRegistry{V}
    entries::Vector{Tuple{WeakRef, V}}
end
WeakIdentityRegistry{V}() where {V} = WeakIdentityRegistry{V}(Tuple{WeakRef, V}[])

# These internal registries are always accessed under solver_owners_lock.
function registry_index(registry::WeakIdentityRegistry, key)
    index = 1
    found = 0
    while index <= length(registry.entries)
        referent = getfield(registry.entries[index][1], :value)
        if referent === nothing
            deleteat!(registry.entries, index)
        else
            referent === key && (found = index)
            index += 1
        end
    end
    return found
end
Base.haskey(registry::WeakIdentityRegistry, key) = registry_index(registry, key) != 0
function Base.get(registry::WeakIdentityRegistry, key, default)
    index = registry_index(registry, key)
    return index == 0 ? default : registry.entries[index][2]
end
function Base.setindex!(registry::WeakIdentityRegistry{V}, value::V, key) where {V}
    index = registry_index(registry, key)
    entry = (WeakRef(key), value)
    if index == 0
        push!(registry.entries, entry)
    else
        registry.entries[index] = entry
    end
    return value
end
function Base.delete!(registry::WeakIdentityRegistry, key)
    index = registry_index(registry, key)
    index == 0 || deleteat!(registry.entries, index)
    return registry
end

const solver_owners = WeakIdentityRegistry{Task}()
const prepared_owners = WeakIdentityRegistry{WeakRef}()
const solver_owners_lock = ReentrantLock()
"""
Claim active-episode ownership under the weak registry lock. Reject a solver owned by another prepared unit or already executing; record the current task.
"""
function claim_solver!(s; unit = nothing)
    lock(solver_owners_lock) do
        prepared_index = registry_index(prepared_owners, s)
        if prepared_index != 0
            owner = prepared_owners.entries[prepared_index][2].value
            owner !== nothing && owner !== unit &&
                throw(ArgumentError("solver belongs to a prepared unit; use its episode API or release it"))
        end
        haskey(solver_owners, s) &&
            throw(ArgumentError("solver already belongs to an active episode"))
        # A prepared solver keeps its key while successive episodes acquire and
        # release only the active claim. Use that key under the same registry lock.
        reference = prepared_index == 0 ? WeakRef(s) :
                    prepared_owners.entries[prepared_index][1]
        task = current_task()
        push!(solver_owners.entries, (reference, task))
        return task
    end
end
"""
Remove a solver's active-episode claim under the ownership lock. Does not release its separate prepared-unit ownership.
"""
function release_solver!(s)
    lock(solver_owners_lock) do
        return delete!(solver_owners, s)
    end
end
"""
Reject a solver still registered as executing an episode. This does not itself wait or join a running task.
"""
function assert_idle(s)
    lock(solver_owners_lock) do
        return haskey(solver_owners, s) &&
               throw(ArgumentError("suspend and join the active episode before changing its unit"))
    end
end
"""
Claim an ordinary prepared-builder solve and acquire its model read lease. If leasing fails, release the solver claim before rethrowing.
"""
function LS._solve_lease(::ExecutionBuilder, s)
    claim_solver!(s)
    try
        return (s, LS._lease_model!(s.model))
    catch
        release_solver!(s)
        rethrow()
    end
end
"""
Release the prepared-builder solve's model lease and active solver claim. Requires the tuple returned by the matching lease hook.
"""
function LS._solve_release(lease::Tuple{LS.AbstractSolver, LS.ModelLifecycle})
    LS._release_model!(lease[2])
    release_solver!(lease[1])
    return nothing
end
"""
Require exact prepared solver/state/model/strategy/logger/tracker identities and unchanged incremental capability. Revision validation is performed separately by the lease.
"""
function validate_context(ctx::ExecutionContext, s)
    ctx.frame.solver === s && ctx.state === s.state && ctx.model === s.model &&
        ctx.strategy === s.strategies && ctx.logger === s.logger &&
        ctx.progress === s.progress_tracker ||
        throw(ArgumentError("prepared context bindings are stale; prepare or restore the unit again"))
    ctx.incremental == LS._has_incremental(s.state) ||
        throw(ArgumentError("invariant contract changed; prepare again"))
    return nothing
end
"""
Exclusively execute a callback with validated context and revision-matched model read lease. Assign sink ownership to the current task and release lock/lease in `finally`.
"""
function with_context(f, ctx::ExecutionContext, s)
    trylock(ctx.lock) || throw(ArgumentError("context is already executing"))
    lease = nothing
    try
        validate_context(ctx, s)
        lease = LS._lease_model!(s.model, ctx.revision)
        ctx.sink === nothing || (ctx.sink.owner = current_task())
        f()
    finally
        lease === nothing || LS._release_model!(lease)
        unlock(ctx.lock)
    end
end
"""
Run the common bounded search loop inside the context lock and revision-checked model lease.
"""
function LS._run_prepared_loop!(ctx::ExecutionContext, s, stop, sat, iter, st)
    return with_context(() -> LS._solve_while_loop!(s, stop, sat, iter, st, ctx), ctx, s)
end

"Owned local trajectory. Kernels are relinked on restoration; RNG belongs to the unit."
mutable struct PreparedUnit{S, R, E, C, B, O}
    solver::S
    rng::R
    builder::E
    context::C
    baseline::B
    lock::ReentrantLock
    stop::Threads.Atomic{Bool}
    receipts::Vector{NamedTuple}
    status::Symbol
    identity::String
    borrowed::O
    const rng_checkpoint::R
    snapshot_memo_entries::Int
end

LS.unit_storage(::PreparedUnit{S, R, E, Any, Any}) where {S, R, E} = :dynamic
LS.unit_storage(::PreparedUnit) = :concrete
"""
Temporarily replace the task's default RNG state with the unit RNG, then save
consumed state back and restore the outer RNG in `finally`. An active unit can
reuse its checkpoint while it holds exclusive episode ownership.
"""
function with_rng(f, rng, checkpoint = nothing)
    task_rng = Random.default_rng()
    outer = checkpoint === nothing ? copy(task_rng) : copy!(checkpoint, task_rng)
    copy!(task_rng, rng)
    try
        f()
    finally
        copy!(rng, task_rng)
        copy!(task_rng, outer)
    end
end
"""
Deep-copy a unit graph while preserving solver/model/current-task identities and explicitly borrowed objects. This retains internal aliases among copied state, strategy and observers.
"""
function copy_unit_graph(graph, s, borrowed, builder = nothing, shared = IdDict{Any, Any}())
    shared[s] = s
    shared[s.model] = s.model
    task = current_task()
    shared[task] = task
    for object in borrowed
        shared[object] = object
    end
    hasproperty(graph, :sink) && graph.sink !== nothing &&
        (shared[graph.sink.owner] = graph.sink.owner)
    return builder isa ExecutionBuilder && builder.layout !== nothing ?
           copy_prepared_graph(graph, shared, PreparedGraphCopy(builder, s.model)) :
           Base.deepcopy_internal(graph, shared)
end

"Closed prepared copy policy; the program builder is an anchored lifetime, not search state."
struct PreparedGraphCopy{B, M}
    builder::B
    model::M
end
PreparedGraphCopy(builder) = PreparedGraphCopy(builder, nothing)
function LS._copy_pool_configuration(value::LS.Configuration{Int}, memo::IdDict{Any, Any})
    copy_prepared_graph(value, memo, PreparedGraphCopy(nothing))
end
function copy_prepared_graph(
        value::T, memo::IdDict{Any, Any}, policy::PreparedGraphCopy) where {T <: LS._Model}
    value === policy.model && return policy.model::T
    haskey(memo, value) && return memo[value]::T
    throw(ArgumentError("An unanchored model cannot enter a prepared trajectory snapshot; declare its ownership explicitly."))
end
# Options has one deliberately open desktop field. The prepared ownership policy
# closes that field to its declared builder, without copying a process handle or
# asking generated tuple inference to traverse the unrestricted desktop layout.
@assert all(
    name -> name in (:execution_builder, :diagnostics, :process_threads_map) ||
        fieldtype(LS.Options, name) <:
        Union{Bool, Int, Float64, Symbol, String, Tuple{Bool, Int}, Tuple{Bool, Float64}},
    fieldnames(LS.Options)) "Declare ownership for new mutable Options fields before native preparation"
@eval function copy_prepared_options(
        value::LS.Options, memo::IdDict{Any, Any}, policy::PreparedGraphCopy)
    haskey(memo, value) && return memo[value]::LS.Options
    bound = value.execution_builder
    (bound === nothing || bound === policy.builder) ||
        throw(ArgumentError("Prepared options changed their execution builder; reprepare explicitly."))
    result = ccall(:jl_new_struct_uninit, Any, (Any,), LS.Options)::LS.Options
    memo[value] = result
    # Scalar/immutable values need no recursive graph traversal. DiagnosticLog is
    # an explicitly borrowed observer; only the mutable worker map is owned.
    $([:(setfield!(result,
           $(QuoteNode(name)),
           $(name === :process_threads_map ?
             :(copy_prepared_graph(value.process_threads_map, memo, policy)) :
             :(getfield(value, $(QuoteNode(name)))))))
       for name in fieldnames(LS.Options) if name !== :execution_builder]...)
    result.execution_builder = bound === nothing ? nothing : policy.builder
    return result
end
function copy_prepared_graph(
        value::LS.Options, memo::IdDict{Any, Any}, policy::PreparedGraphCopy)
    copy_prepared_options(value, memo, policy)
end
@generated function copy_prepared_graph(value::T, memo::IdDict{Any, Any},
        policy::PreparedGraphCopy)::T where {T <: Union{Tuple, NamedTuple}}
    isconcretetype(T) ||
        return :(throw(ArgumentError("Prepared tuple fields require a closed layout; prepare explicitly.")))
    fields = [fieldtype(T, index) === LS.Options ?
              :(copy_prepared_options(getfield(value, $index), memo, policy)) :
              :(copy_prepared_graph(getfield(value, $index), memo, policy))
              for index in 1:fieldcount(T)]
    return Expr(:call, T, Expr(:tuple, fields...))
end
function copy_prepared_graph(
        value::LS.DiagnosticLog, memo::IdDict{Any, Any}, policy::PreparedGraphCopy)
    value
end
function copy_prepared_graph(
        value::Base.AbstractLock, memo::IdDict{Any, Any}, policy::PreparedGraphCopy)
    Base.deepcopy_internal(value, memo)
end
function copy_prepared_graph(
        value::Memory{T}, memo::IdDict{Any, Any}, policy::PreparedGraphCopy) where {T}
    haskey(memo, value) && return memo[value]::Memory{T}
    if isbitstype(T)
        result = copy(value)
        memo[value] = result
        return result
    end
    result = Memory{T}(undef, length(value))
    memo[value] = result
    for index in eachindex(value)
        isassigned(value, index) &&
            (result[index] = copy_prepared_graph(value[index], memo, policy))
    end
    return result
end
function copy_prepared_graph(value::Core.GenericMemoryRef{K, T, A}, memo::IdDict{Any, Any},
        policy::PreparedGraphCopy) where {K, T, A}
    memory = copy_prepared_graph(getfield(value, :mem), memo, policy)
    reference = Base.memoryref(memory)
    offset = Base.memoryrefoffset(value)
    return offset == 1 ? reference : Core.memoryrefnew(reference, offset, true)
end
function copy_prepared_graph(
        value::Array{T, N}, memo::IdDict{Any, Any}, policy::PreparedGraphCopy) where {T, N}
    haskey(memo, value) && return memo[value]::Array{T, N}
    result = Array{T, N}(undef, ntuple(_ -> 0, Val(N)))
    memo[value] = result
    setfield!(result, :ref, copy_prepared_graph(getfield(value, :ref), memo, policy))
    setfield!(result, :size, size(value))
    return result
end
function copy_prepared_graph(
        value::Dict{K, V}, memo::IdDict{Any, Any}, policy::PreparedGraphCopy) where {K, V}
    haskey(memo, value) && return memo[value]::Dict{K, V}
    result = Dict{K, V}()
    memo[value] = result
    for (key, item) in value
        result[copy_prepared_graph(key, memo, policy)] = copy_prepared_graph(
            item, memo, policy)
    end
    return result
end

function copy_prepared_graph(
        value::LS.Indices{K}, memo::IdDict{Any, Any}, policy::PreparedGraphCopy) where {K}
    haskey(memo, value) && return memo[value]::LS.Indices{K}
    result = ccall(:jl_new_struct_uninit, Any, (Any,), LS.Indices{K})::LS.Indices{K}
    memo[value] = result
    setfield!(result, :slots, copy_prepared_graph(getfield(value, :slots), memo, policy))
    setfield!(result, :hashes, copy_prepared_graph(getfield(value, :hashes), memo, policy))
    setfield!(result, :values, copy_prepared_graph(getfield(value, :values), memo, policy))
    setfield!(result, :holes, getfield(value, :holes))
    return result
end
function copy_prepared_graph(value::LS.Dictionary{K, V}, memo::IdDict{Any, Any},
        policy::PreparedGraphCopy) where {K, V}
    haskey(memo, value) && return memo[value]::LS.Dictionary{K, V}
    result = LS.Dictionary{K, V}(
        copy_prepared_graph(getfield(value, :indices), memo, policy),
        copy_prepared_graph(getfield(value, :values), memo, policy), nothing)
    memo[value] = result
    return result
end
function copy_prepared_graph(
        value::LS.WeakTabu, memo::IdDict{Any, Any}, policy::PreparedGraphCopy)
    haskey(memo, value) && return memo[value]::LS.WeakTabu
    result = LS.WeakTabu(value.tabu_tenure, value.pick_tenure,
        copy_prepared_graph(value.tabu_list, memo, policy),
        copy_prepared_graph(value.workspace, memo, policy))
    memo[value] = result
    return result
end

# Fluct's public constructor resets deltas. A snapshot must keep its actual
# deltas, just as deepcopy does, instead of invoking that reset constructor.
@eval function copy_prepared_graph(
        value::LS.Fluct, memo::IdDict{Any, Any}, policy::PreparedGraphCopy)
    haskey(memo, value) && return memo[value]::LS.Fluct
    result = $(Expr(:new, LS.Fluct, :(copy_prepared_graph(value.cons, memo, policy)),
        :(copy_prepared_graph(value.vars, memo, policy))))
    memo[value] = result
    return result
end

function copy_prepared_graph(value::LS._State{T, I, D}, memo::IdDict{Any, Any},
        policy::PreparedGraphCopy) where {T, I, D}
    haskey(memo, value) && return memo[value]::LS._State{T, I, D}
    result = ccall(
        :jl_new_struct_uninit, Any, (Any,), LS._State{T, I, D})::LS._State{T, I, D}
    memo[value] = result
    setfield!(
        result, :configuration, copy_prepared_graph(value.configuration, memo, policy))
    setfield!(result, :cons_costs, copy_prepared_graph(value.cons_costs, memo, policy))
    setfield!(result, :fluct, copy_prepared_graph(value.fluct, memo, policy))
    setfield!(result, :constraint_input,
        copy_prepared_graph(value.constraint_input, memo, policy))
    setfield!(result, :icn_computations,
        copy_prepared_graph(value.icn_computations, memo, policy))
    setfield!(result, :icn_events, copy_prepared_graph(value.icn_events, memo, policy))
    setfield!(result, :neighborhood, copy_prepared_graph(value.neighborhood, memo, policy))
    setfield!(result, :invariants, copy_prepared_graph(value.invariants, memo, policy))
    setfield!(result, :indexing, value.indexing)
    setfield!(result, :has_incremental, value.has_incremental)
    setfield!(result, :optimizing, value.optimizing)
    setfield!(result, :last_improvement, value.last_improvement)
    setfield!(result, :vars_costs, copy_prepared_graph(value.vars_costs, memo, policy))
    return result
end

@generated function copy_prepared_graph(
        value::T, memo::IdDict{Any, Any}, policy::PreparedGraphCopy)::T where {T}
    (isbitstype(T) || T <: Union{String, Symbol, Type, Task, Regex}) && return :(value)
    isconcretetype(T) ||
        return :(throw(ArgumentError("Prepared graph fields must have an owned concrete layout; reprepare explicitly.")))
    fields = Any[]
    for (index, name) in enumerate(fieldnames(T))
        original = :(getfield(value, $(QuoteNode(name))))
        copied = if T === LS.Options && name === :execution_builder
            quote
                bound = $original
                bound === nothing ? nothing :
                bound === policy.builder ? policy.builder :
                throw(ArgumentError("Prepared options changed their execution builder; reprepare explicitly."))
            end
        else
            :(copy_prepared_graph($original, memo, policy))
        end
        push!(fields, (name, index, copied))
    end
    if ismutabletype(T)
        assignments = [:(isdefined(value, $index) &&
                         ccall(:jl_set_nth_field, Cvoid, (Any, Csize_t, Any),
                           result, $(index - 1), $copied))
                       for (_, index, copied) in fields]
        return quote
            haskey(memo, value) && return memo[value]::T
            result = ccall(:jl_new_struct_uninit, Any, (Any,), T)::T
            memo[value] = result
            $(assignments...)
            return result
        end
    end
    constructor = Expr(:new, T, (copied for (_, _, copied) in fields)...)
    return quote
        haskey(memo, value) && return memo[value]::T
        result = $constructor
        memo[value] = result
        return result
    end
end
"""
Deep-copy a prepared kernel while anchoring the current solver/model/state/strategy/logger/tracker/sink and borrowed objects, so phases share the intended runtime objects.
"""
function own_kernel(kernel, s, sink, borrowed, builder = nothing)
    anchors = IdDict{Any, Any}()
    for object in (
        s, s.model, s.state, s.strategies, s.logger, s.progress_tracker, sink, borrowed...)
        anchors[object] = object
    end
    return builder isa ExecutionBuilder && builder.layout !== nothing ?
           copy_prepared_graph(kernel, anchors, PreparedGraphCopy(builder, s.model)) :
           Base.deepcopy_internal(kernel, anchors)
end
"""
Capture an owned deep copy of state, pool, strategy, tracker/logger, options, iteration count and prepared kernel/sink as one alias-preserving graph.
"""
unit_graph(u) = unit_graph(u.solver, u.context, u.borrowed, u.builder)
function unit_graph(s, context, borrowed, builder = nothing, memo = IdDict{Any, Any}())
    # Preserve aliases across state, pool, strategy, observers and progress together.
    graph = (;
        state = context.state, pool = LS._pool_snapshot(s), strategy = context.strategy,
        progress = context.progress, logger = context.logger, iterations = LS.iterations(s), options = s.options,
        kernel = context.kernel, sink = context.sink)
    # Concrete snapshot storage is independent of the builder's layout policy.
    # Keep one field layout for empty and populated pools in both cases.
    types = Tuple{
        typeof(context.state), fieldtype(typeof(s), :pool), typeof(context.strategy),
        typeof(context.progress), typeof(context.logger), Int, typeof(s.options),
        typeof(context.kernel), typeof(context.sink)}
    graph = NamedTuple{
        (:state, :pool, :strategy, :progress, :logger,
            :iterations, :options, :kernel, :sink),
        types}(graph)
    return copy_unit_graph(
        graph, s, borrowed, builder, memo)
end

"Copy a detached snapshot and count its memo entries when the execution layout is fixed."
function unit_snapshot(s, rng, builder, context, borrowed, receipt, memo_entries = 0)
    validate_context(context, s)
    context.revision == LS.model_revision(s.model) || throw(ArgumentError("stale unit"))
    memo = sizehint!(IdDict{Any, Any}(), memo_entries)
    snapshot = (; schema = "local-unit/1", model = s.model, revision = context.revision,
        graph = unit_graph(s, context, borrowed, builder, memo), rng = copy(rng), receipt, template = builder.template,
        execution_key = builder.template.semantic_key, mode = builder.mode)
    return snapshot, builder.layout === nothing ? 0 : length(memo)
end
"""
Under ownership and model locks, reject active/already-prepared solvers and create one owned static local trajectory. The returned unit retains exclusive prepared ownership until released.
"""
function LS.prepare_unit(s; kwargs...)
    lock(solver_owners_lock)
    try
        assert_idle(s)
        owner = get(prepared_owners, s, nothing)
        owner !== nothing && owner.value !== nothing &&
            throw(ArgumentError("solver already owns a prepared unit"))
        lock(s.model.lifecycle.lock)
        try
            s.model.lifecycle.readers == 0 || throw(ArgumentError("model still in use"))
            return prepare_owned_unit(s; kwargs...)
        finally
            unlock(s.model.lifecycle.lock)
        end
    finally
        unlock(solver_owners_lock)
    end
end
_unit_storage_policy(::Val{:dynamic}) = Val(:dynamic)
_unit_storage_policy(::Val{:concrete}) = Val(:concrete)
function _unit_storage_policy(storage::Symbol)
    storage === :dynamic && return Val(:dynamic)
    storage === :concrete && return Val(:concrete)
    throw(ArgumentError("unit storage must be :dynamic or :concrete"))
end
function _unit_storage_policy(storage)
    throw(ArgumentError("unit storage must be :dynamic or :concrete"))
end

function _stored_prepared_unit(args, ::Val{:dynamic})
    PreparedUnit{typeof(args[1]), typeof(args[2]), ExecutionBuilder, Any, Any, Tuple}(args...)
end
_stored_prepared_unit(args, ::Val{:concrete}) = PreparedUnit(args...)

"""
Require static single-thread/single-process options, initialize under a private Xoshiro RNG when requested, install the builder and save a baseline snapshot. Retains the supplied builder and explicitly borrowed objects. Symbol storage keywords remain compatible; Val(:concrete) closes the representation for AOT callers.
"""
function prepare_owned_unit(
        s; builder = LS.execution_builder(), seed = 0, initialize = true, borrowed = (),
        storage = :dynamic)
    policy = _unit_storage_policy(storage)
    assert_idle(s)
    LS.get_option(s, Val(:dynamic)) &&
        throw(ArgumentError("owned units require dynamic=false"))
    LS.get_option(s, Val(:threads)) == 1 ||
        throw(ArgumentError("prepare one trajectory per unit; set process_threads_map=Dict(1=>1)"))
    length(LS.get_option(s, Val(:process_threads_map))) == 1 ||
        throw(ArgumentError("prepare units inside each process"))
    rng = Random.Xoshiro(seed)
    with_rng(rng) do
        return initialize && initialize_owned_solver!(s, builder.layout)
    end
    LS.set_option!(s, Val(:execution_builder), builder)
    owned_borrowed = Tuple(borrowed)
    ctx = with_rng(() -> builder(s; borrowed = owned_borrowed), rng)
    receipt = ctx.receipt
    identity = getfield(receipt, :unit)::String
    baseline, memo_entries = unit_snapshot(s, rng, builder, ctx, owned_borrowed, receipt)
    args = (s, rng, builder, ctx, baseline, ReentrantLock(), Threads.Atomic{Bool}(false),
        NamedTuple[receipt], :prepared, identity, owned_borrowed, copy(rng), memo_entries)
    # Val keeps a prepared AOT caller's representation in the dispatch type;
    # ordinary callers retain the existing Symbol keyword and default storage.
    u = _stored_prepared_unit(args, policy)
    # Admission holds solver_owners_lock. Reserve one concurrent claim for
    # each prepared trajectory before any of them runs its first episode.
    sizehint!(solver_owners.entries, length(prepared_owners.entries) + 1; shrink = false)
    prepared_owners[s] = WeakRef(u)
    return u
end

initialize_owned_solver!(solver, ::Nothing) = LS._init!(solver)
function initialize_owned_solver!(solver, ::ExecutionLayout)
    # prepare_owned_unit has validated a single independent trajectory. With one
    # thread the historical :meta initialization only empties this vector; it
    # must not pull distributed/nested-solver constructors into a native unit.
    LS.get_option(solver, Val(:threads)) == 1 ||
        throw(ArgumentError("Prepare one independent trajectory per unit."))
    initialize_owned_global!(solver, solver.model)
    LS._init!(solver, Val(:remote))
    empty!(solver.subs)
    return LS._init!(solver, Val(:local))
end

function initialize_owned_global!(solver, model)
    LS.is_specialized(model) || return LS._init!(solver, Val(:global))
    LS._check_local_communication(solver.options)
    isempty(solver.remotes) && isempty(solver.remote_runs) ||
        throw(ArgumentError("Local trajectories cannot own remote runs."))
    empty!(solver.remote_results)
    setfield!(solver, :rc_stop, Channel{Nothing}(1))
    setfield!(solver, :status, :not_called)
    return LS._replace_pool!(solver, LS.pool())
end
"""
Run a unit mutation only after acquiring its lock and proving the solver/model have no active episode/read leases. Released units are rejected; locks are released on callback failure.
"""
function idle_unit(f, u::PreparedUnit)
    trylock(u.lock) || throw(ArgumentError("unit is running; suspend and join first"))
    try
        u.status == :released && throw(ArgumentError("unit has been released"))
        lock(solver_owners_lock) do
            assert_idle(u.solver)
            lock(u.solver.model.lifecycle.lock) do
                u.solver.model.lifecycle.readers == 0 ||
                    throw(ArgumentError("model still in use by another episode"))
                return f()
            end
        end
    finally
        unlock(u.lock)
    end
end
"""
Snapshot an idle unit's alias-preserving graph and RNG after checking context/revision. Retain model and builder-template identities, so restoration requires the same local objects.
"""
function LS.snapshot_unit(u::PreparedUnit)
    idle_unit(u) do
        snapshot, u.snapshot_memo_entries = unit_snapshot(
            u.solver, u.rng, u.builder, u.context, u.borrowed,
            last(u.receipts), u.snapshot_memo_entries)
        return snapshot
    end
end
"""
Rebuild or restore a unit context against its solver, append a preparation receipt, set status to prepared and clear cancellation.
"""
function relink!(u; restored = nothing)
    LS.set_option!(u.solver, Val(:execution_builder), u.builder)
    u.context = with_rng(
        () -> u.builder(u.solver; unit_id = u.identity, restored, borrowed = u.borrowed),
        u.rng)
    push!(u.receipts, last(u.builder.last_decisions).receipt)
    u.status = :prepared
    u.stop[] = false
    return u
end
"""
Validate a local snapshot's schema, model identity/revision, execution key/mode and template identity, then restore copied runtime graph and RNG and relink observers. No cross-process portability is promised.
"""
LS.restore_unit!(u::PreparedUnit, snapshot) = restore_unit_snapshot!(u, snapshot, false)

function install_unit_graph!(u::PreparedUnit, graph, rng)
    s = u.solver
    s.state = graph.state
    s.strategies = graph.strategy
    s.progress_tracker = graph.progress
    s.logger = graph.logger
    s.options = graph.options
    LS._replace_pool!(s, graph.pool)
    LS._iterations!(s, graph.iterations)
    copy!(u.rng, rng)
    return nothing
end

function restore_unit_snapshot!(u::PreparedUnit, snapshot, reuse_receipt::Bool)
    idle_unit(u) do
        if LS.unit_storage(u) == :concrete
            typeof(snapshot) === fieldtype(typeof(u), :baseline) ||
                throw(ArgumentError("snapshot layout differs from the concrete unit; reprepare explicitly"))
        end
        snapshot.schema == "local-unit/1" || throw(ArgumentError("unknown unit snapshot"))
        snapshot.model === u.solver.model &&
            snapshot.revision == LS.model_revision(u.solver.model) ||
            throw(ArgumentError("snapshot model or revision differs; reconfigure instead"))
        snapshot.execution_key == u.builder.template.semantic_key &&
            snapshot.mode == u.builder.mode ||
            throw(ArgumentError("snapshot execution differs; reconfigure instead"))
        snapshot.template === u.builder.template ||
            throw(ArgumentError("snapshot factories differ; reconfigure instead"))
        memo = sizehint!(IdDict{Any, Any}(), u.snapshot_memo_entries)
        g = copy_unit_graph(snapshot.graph, u.solver, u.borrowed, u.builder, memo)
        s = u.solver
        context = if reuse_receipt
            isnothing(g.sink) ||
                throw(ArgumentError("receipt reuse requires a unit without a telemetry sink"))
            ExecutionContext(
                g.kernel, LS.PreparedStepState(s, false), g.progress, g.state, s.model,
                g.strategy, g.logger, snapshot.revision, LS._has_incremental(g.state), u.context.lock,
                nothing, snapshot.receipt)
        end
        install_unit_graph!(u, g, snapshot.rng)
        isnothing(context) && return relink!(u;
            restored = (; kernel = g.kernel, sink = g.sink,
                mode = snapshot.receipt.execution.effective))
        LS.set_option!(s, Val(:execution_builder), u.builder)
        u.context = context
        u.receipts[end] = snapshot.receipt
        u.status = :prepared
        u.stop[] = false
        return u
    end
end
"""
Restore an idle unit from the baseline captured by preparation or reconfiguration.
"""
LS.reset_unit!(u::PreparedUnit) = LS.restore_unit!(u, u.baseline)

"Restore a unit without a telemetry sink using its existing preparation receipt."
LS.reset_unit!(u::PreparedUnit, ::Val{:reuse_receipt}) = restore_unit_snapshot!(
    u, u.baseline, true)
"""
Return the last stored preparation receipt for an owned unit.
"""
LS.unit_receipt(u::PreparedUnit) = last(u.receipts)
"Request a stop at the next iteration boundary. Join the running task before restore/edit."
LS.suspend!(u::PreparedUnit) = (u.stop[] = true; nothing)
"""
Validate an idle unit's retained bindings and model revision, clear its stop flag, set prepared status and return it. Does not launch an episode.
"""
function LS.resume_unit!(u::PreparedUnit)
    idle_unit(u) do
        validate_context(u.context, u.solver)
        u.context.revision == LS.model_revision(u.solver.model) ||
            throw(ArgumentError("stale unit"))
        u.stop[] = false
        u.status = :prepared
        return u
    end
end
"""
Remove prepared ownership while idle, mark the unit released and return its solver. Subsequent unit episode/mutation operations reject it.
"""
function LS.release_unit!(u::PreparedUnit)
    idle_unit(u) do
        delete!(prepared_owners, u.solver)
        u.status = :released
        return u.solver
    end
end
"""
Run at most `n` prepared steps, incrementing the solver iteration count and stopping on cancellation or a satisfaction result. A previously reached satisfaction solution limit returns immediately.
"""
_episode_stopped(stop, ::Nothing) = stop[]
_episode_stopped(stop, cancellation::Threads.Atomic{Bool}) = stop[] || cancellation[]
_episode_stopped(stop, cancellation, ::Nothing) = _episode_stopped(stop, cancellation)
function _episode_stopped(stop, cancellation, deadline::LS.EpisodeDeadline)
    _episode_stopped(stop, cancellation) ||
        (time_ns() - deadline.started) / 1e9 >= deadline.seconds
end

function episode_loop!(ctx, s, stop, cancellation, deadline, n)
    completed = 0
    found = false
    LS.is_sat(s) && LS._solution_limit_reached(s) &&
        return (; iterations = 0, found = true,
            interrupted = _episode_stopped(stop, cancellation, deadline))
    for _ in 1:n
        _episode_stopped(stop, cancellation, deadline) && break
        found = LS._context_step!(ctx, s)
        completed += 1
        LS._iterations!(s, LS.iterations(s) + 1)
        found && LS.is_sat(s) && break
    end
    return (; iterations = completed, found,
        interrupted = _episode_stopped(stop, cancellation, deadline))
end
"""
Execute a nonnegative bounded episode under unit/solver/context ownership with private RNG state. Set completed/suspended/failed status, propagate errors and always release active ownership.
The caller's optional cancellation flag and deadline are polled along with the unit's stop flag.
"""
LS.run_episode!(u::PreparedUnit; iterations::Integer) = LS.run_episode!(
    u, nothing; iterations)

function LS.run_episode!(
        u::PreparedUnit, cancellation::Union{Nothing, Threads.Atomic{Bool}};
        iterations::Integer)
    return LS.run_episode!(u, cancellation, nothing; iterations)
end

function LS.run_episode!(
        u::PreparedUnit, cancellation::Union{Nothing, Threads.Atomic{Bool}},
        deadline::Union{Nothing, LS.EpisodeDeadline}; iterations::Integer)
    iterations >= 0 || throw(ArgumentError("negative episode budget"))
    trylock(u.lock) || throw(ArgumentError("unit is already running"))
    claimed = false
    try
        u.status == :released && throw(ArgumentError("unit has been released"))
        claim_solver!(u.solver; unit = u)
        claimed = true
        u.status = :running
        result = with_rng(u.rng, u.rng_checkpoint) do
            with_context(u.context, u.solver) do
                return episode_loop!(
                    u.context, u.solver, u.stop, cancellation, deadline, iterations)
            end
        end
        u.status = result.interrupted ? :suspended : :completed
        result
    catch
        u.status == :released || (u.status = :failed)
        rethrow()
    finally
        claimed && release_solver!(u.solver)
        unlock(u.lock)
    end
end
"""
While idle, lock the new model, replace model/strategy/builder, reseed/reinitialize, relink the graph and replace the baseline. Reject active model leases; partial callback failures are not transactional.
"""
function LS.reconfigure_unit!(u::PreparedUnit; model = u.solver.model,
        strategy = deepcopy(u.baseline.graph.strategy),
        builder = u.builder, seed = 0)
    LS.unit_storage(u) == :concrete && throw(ArgumentError(
        "concrete units retain their prepared layout; assign reprepare_unit's result and release the previous unit"))
    idle_unit(u) do
        # idle_unit guards the old model; retain the new model's lock throughout
        # initialization too, so an edit cannot slip between validation and binding.
        lock(model.lifecycle.lock) do
            model.lifecycle.readers == 0 || throw(ArgumentError("model still leased"))
            u.solver.model = model
            u.solver.strategies = strategy
            u.builder = builder
            Random.seed!(u.rng, seed)
            with_rng(u.rng) do
                return LS._init!(u.solver)
            end
            relink!(u)
            u.baseline = LS.snapshot_unit(u)
            return u
        end
    end
end

"""
Prepare a replacement with an owned model/options/strategy and a fresh RNG/context.
The old unit stays valid and owned, including when preparation fails. Callers explicitly
admit the returned unit and release the old one. This supports changed domains,
constraints, objectives or kernel layouts without broadening concrete storage fields.
The supplied builder and explicitly borrowed objects retain their normal shared identities.
"""
function LS.reprepare_unit(u::PreparedUnit; model = u.solver.model,
        strategy = deepcopy(u.baseline.graph.strategy), builder = u.builder, seed = 0,
        storage = LS.unit_storage(u))
    return idle_unit(u) do
        candidate = LS.solver(deepcopy(model); options = deepcopy(u.solver.options),
            strategies = deepcopy(strategy), communication = LS.communication_mode(u.solver))
        return LS.prepare_unit(candidate; builder, seed, storage, borrowed = u.borrowed)
    end
end

function retarget_storage_value(::Type{T}, domain, value) where {T}
    return convert(T, value)
end

function retarget_storage_value(
        ::Type{T}, ::Union{
            LS.ConstraintDomains.Intervals{D}, LS.ConstraintDomains.DiscreteDomain{D}},
        value
) where {T, D}
    return convert(T, convert(D, value))
end

function retarget_configuration(model, ids, values, scratch, ::Type{T}) where {T}
    length(values) == length(ids) ||
        throw(ArgumentError("retarget assignment arity changed"))
    variables = LS.get_variables(model)
    stored = Vector{T}(undef, length(ids))
    for (index, (id, value)) in enumerate(zip(ids, values))
        domain = variables[id].domain
        value in domain ||
            throw(ArgumentError("retarget assignment lies outside the new domains"))
        converted = try
            retarget_storage_value(T, domain, value)
        catch error
            error isa InexactError || rethrow()
            throw(ArgumentError("retarget assignment is not representable in the retained state"))
        end
        converted == value && converted in domain ||
            throw(ArgumentError("retarget assignment is not representable in the retained state"))
        stored[index] = converted
    end
    # Build private indices and values. The dictionary can retain its inputs.
    assignment = LS.Dictionary((id for id in ids), stored)
    error = LS.compute_costs(model, assignment, scratch)
    isfinite(error) && error >= 0 ||
        throw(ArgumentError("retarget constraint score is invalid"))
    feasible = error ≈ 0.0
    score = feasible && !LS.is_sat(model) ?
            LS.sense(model) * LS.compute_objective(model, stored) : error
    isfinite(score) || throw(ArgumentError("retarget objective score is invalid"))
    return LS.Configuration(feasible, Float64(score), assignment)
end

"Compare fixed-layout IDs in iteration order without creating comparison-only vectors."
function same_retarget_ids(left, right)
    length(left) == length(right) || return false
    for (a, b) in zip(left, right)
        a == b || return false
    end
    return true
end

"""
    retarget_unit!(unit, owned_model; values, candidates=())

At an episode boundary, replace fixed-layout domain/evaluator data and recompute
all supplied configurations. Keep the exact solver, unit, model, kernel, state,
strategy and private RNG objects; never initialize, reseed or restart the search.
`owned_model` must be an unshared prospective model. Variable/constraint/objective
ids, scopes, evaluator types and incremental capability cannot change. Unsupported
layouts and invalid assignments are rejected before editing the retained model.

All pool scores are recomputed on the prospective data. Only cost-derived caches
are refreshed; tabu/restart history and iteration counters remain owned and intact.
An unexpected failure after committing data leaves a stale context that refuses
further episodes rather than executing old cached costs. This first contract
deliberately rejects incremental invariants that need their own retarget protocol.
"""
LS.retarget_unit!(u::PreparedUnit, replacement; values, candidates = ()) = retarget_prepared_unit!(
    u, replacement, true; values, candidates)

"Retarget for a session that prepares its own reset baseline after a revision change."
LS.retarget_unit!(u::PreparedUnit, replacement, ::Val{:defer_seed_reset}; values, candidates = ()) = retarget_prepared_unit!(
    u, replacement, false; values, candidates)

check_retarget_domain(domain) = nothing
function check_retarget_domain(domain::LS.ConstraintDomains.Intervals{<:AbstractFloat})
    LS._check_proposal_domain(domain)
end

function retarget_prepared_unit!(u::PreparedUnit, replacement, checkpoint::Bool;
        values, candidates, checkpoint_snapshot = unit_snapshot)
    return idle_unit(u) do
        s = u.solver
        model = s.model
        typeof(replacement) === typeof(model) ||
            throw(ArgumentError("retarget model type changed"))
        replacement === model &&
            throw(ArgumentError("retarget needs an owned prospective model"))
        model.best_bound === nothing && replacement.best_bound === nothing ||
            throw(ArgumentError("retarget of a model with an external best bound is unsupported"))
        model.kind == replacement.kind ||
            throw(ArgumentError("retarget model kind changed"))
        LS._has_incremental(s.state) &&
            throw(ArgumentError("incremental retarget requires an explicit invariant update contract"))
        ids = keys(LS.get_variables(model))
        same_retarget_ids(ids, keys(LS.get_variables(replacement))) ||
            throw(ArgumentError("retarget variable layout changed"))
        same_retarget_ids(keys(model.constraints), keys(replacement.constraints)) &&
            same_retarget_ids(keys(model.objectives), keys(replacement.objectives)) ||
            throw(ArgumentError("retarget evaluator layout changed"))
        for id in keys(model.constraints)
            model.constraints[id].vars == replacement.constraints[id].vars ||
                throw(ArgumentError("retarget constraint scope changed"))
            typeof(model.constraints[id].f) === typeof(replacement.constraints[id].f) ||
                throw(ArgumentError("retarget evaluator type changed"))
        end
        for id in ids
            domain = replacement.variables[id].domain
            check_retarget_domain(domain)
        end
        s.strategies.acceptance isa
        Union{LS.BestImprovingAcceptance, LS.GreedyPlateauAcceptance} ||
            throw(ArgumentError("retarget acceptance cache needs an explicit refresh contract"))
        rows, columns = LS._icn_workspace_dimensions(replacement)
        size(s.state.icn_computations, 1) >= rows &&
            size(s.state.icn_computations, 2) >= columns ||
            throw(ArgumentError("retarget ICN scratch exceeds the prepared capacity"))
        for constraint in LS.get_constraints(replacement)
            LS._workspace_kind(constraint.f) === :events || continue
            arity = length(constraint.vars)
            workspace = get(s.state.icn_events, arity, nothing)
            !isnothing(workspace) &&
                length(workspace.events) == LS._icn_event_capacity(arity) ||
                throw(ArgumentError("retarget ICN event scratch differs from the prepared capacity"))
        end
        # Evaluate before committing any model data; no historical feasibility or
        # objective cache is accepted as evidence for the new problem.
        value_type = eltype(LS.get_values(s.state))
        scratch = LS._icn_workspace(s.state)
        active = retarget_configuration(replacement, ids, values, scratch, value_type)
        rescored = [retarget_configuration(
                        replacement, ids, candidate, scratch, value_type)
                    for candidate in candidates]
        workspace = LS._neighborhood_workspace(s.state)
        ctx = u.context
        previous = if checkpoint
            snapshot = first(unit_snapshot(
                s, u.rng, u.builder, ctx, u.borrowed, ctx.receipt, u.snapshot_memo_entries))
            (; snapshot, domains = [model.variables[id].domain for id in ids],
                constraints = collect(model.constraints), objectives = collect(model.objectives), sense = model.sense[])
        end
        try
            LS._reserve_continuous_neighbors!(workspace.neighbor_values, replacement)
            LS._reserve_sequence_edit_rows!(
                workspace.edit_previous, workspace.edit_current, replacement)
            model.lifecycle.revision += 1
            for id in ids
                model.variables[id].domain = replacement.variables[id].domain
            end
            for id in keys(model.constraints)
                LS.set!(model.constraints, id, replacement.constraints[id])
            end
            for id in keys(model.objectives)
                LS.set!(model.objectives, id, replacement.objectives[id])
            end
            model.sense[] = replacement.sense[]
            for id in ids
                LS._set!(s.state, id, active.values[id])
            end
            LS._replace_pool!(s, LS.pool())
            LS._compute!(s)
            for candidate in rescored
                LS._consider_configuration!(s, candidate; take_ownership = true)
            end
            LS.copy_to!(s.state.fluct, LS._cons_costs(s.state), LS._vars_costs(s.state))
            s.strategies.acceptance isa LS.GreedyPlateauAcceptance &&
                LS._reset_proposal_acceptance!(s.strategies.acceptance, model, s.state)
            LS._selection_result!(s.strategies.variable_selection, :reset)
            u.context = typeof(ctx)(
                ctx.kernel, ctx.frame, ctx.progress, ctx.state, ctx.model,
                ctx.strategy, ctx.logger, model.lifecycle.revision,
                ctx.incremental, ctx.lock, ctx.sink, ctx.receipt)
            if checkpoint
                # The live context preserves the concrete receipt type needed by native snapshots.
                u.baseline, u.snapshot_memo_entries = checkpoint_snapshot(
                    s, u.rng, u.builder, u.context, u.borrowed,
                    u.context.receipt, u.snapshot_memo_entries)
            end
            return u
        catch
            if checkpoint
                for (id, domain) in zip(ids, previous.domains)
                    model.variables[id].domain = domain
                end
                for (id, constraint) in zip(keys(model.constraints), previous.constraints)
                    LS.set!(model.constraints, id, constraint)
                end
                for (id, objective) in zip(keys(model.objectives), previous.objectives)
                    LS.set!(model.objectives, id, objective)
                end
                model.sense[] = previous.sense
                model.lifecycle.revision = previous.snapshot.revision
                graph = previous.snapshot.graph
                install_unit_graph!(u, graph, previous.snapshot.rng)
                u.context = typeof(ctx)(
                    graph.kernel, ctx.frame, graph.progress, graph.state, model,
                    graph.strategy, graph.logger, ctx.revision, ctx.incremental,
                    ctx.lock, graph.sink, ctx.receipt)
            else
                u.context = ctx
                u.status = :failed
            end
            rethrow()
        end
    end
end
"Collect every stopped local unit; remote processes export their own result separately."
function LS.take_strategy_events!(s::LS.AbstractSolver)
    assert_idle(s)
    units = hasproperty(s, :subs) ? (s, s.subs...) : (s,)
    return Tuple(
        (; unit = x.meta_local_id,
            data = LS.take_strategy_events!(LS.get_option(x, Val(:execution_builder))))
    for x in units if LS.get_option(x, Val(:execution_builder)) isa ExecutionBuilder
    )
end
"""
Drain stopped local solver/unit preparation telemetry into the result transported by a distributed lead.
"""
LS._strategy_run_records(::ExecutionBuilder, s) = LS.take_strategy_events!(s)

# Exclusive scene trajectories own the model and both assignment buffers. Refresh
# the saved incumbent first, then restore and evaluate the active assignment. The
# old scores must never participate in a decision under the replacement data.
function LS.retarget_unit!(
        u::PreparedUnit, refresh!, ::Val{:exclusive}, scratch::AbstractVector{Int})
    return idle_unit(u) do
        s = u.solver
        model = s.model
        ctx = u.context
        s.exclusive_incumbent isa LS._Pool{Int} && model.best_bound === nothing &&
            !LS._has_incremental(s.state) && model.lifecycle.revision == ctx.revision &&
            s.strategies.acceptance isa
            Union{LS.BestImprovingAcceptance, LS.GreedyPlateauAcceptance} ||
            return false
        ids = keys(LS.get_variables(model))
        length(scratch) == length(ids) || throw(DimensionMismatch("Wrong retarget buffer"))
        for id in ids
            scratch[id] = LS.get_values(s.state)[id]
        end
        model.lifecycle.revision += 1
        refresh!(model)
        old = LS._pool_snapshot(s)
        LS._replace_pool!(s, LS.pool())
        if !LS.is_empty(old)
            project_scene!(s, ids, LS.best_config(old).values)
        end
        project_scene!(s, ids, scratch)
        LS.copy_to!(s.state.fluct, LS._cons_costs(s.state), LS._vars_costs(s.state))
        s.strategies.acceptance isa LS.GreedyPlateauAcceptance &&
            LS._reset_proposal_acceptance!(s.strategies.acceptance, model, s.state)
        LS._selection_result!(s.strategies.variable_selection, :reset)
        u.context = typeof(ctx)(ctx.kernel, ctx.frame, ctx.progress, ctx.state, ctx.model,
            ctx.strategy, ctx.logger, model.lifecycle.revision,
            ctx.incremental, ctx.lock, ctx.sink, ctx.receipt)
        return true
    end
end

function project_scene!(s, ids, values)
    for id in ids
        domain = s.model.variables[id].domain
        old = values[id]
        chosen = old
        if !(old in domain)
            distance = Inf
            for x in LS.ConstraintDomains.get_domain(domain)
                candidate = abs(Float64(x) - Float64(old))
                if candidate < distance
                    chosen, distance = x, candidate
                end
            end
        end
        LS._set!(s.state, id, chosen)
    end
    LS._compute!(s)
    LS._consider_configuration!(s, s.state.configuration)
    return nothing
end

# Fixed-domain integer scenes own a pair of prospective evaluator graphs.
# Keep the ordinary ordering (current, incumbent, archive), including on ties.
function _score_parameter_candidate!(config, source, model, input, scratch, objective_input)
    for id in eachindex(objective_input)
        value = source[id]
        value in model.variables[id].domain ||
            throw(ArgumentError("candidate outside retained domain"))
        config.values[id] = objective_input[id] = value
    end
    error = sum(c -> LS.compute_cost(c, config.values, scratch, input),
        LS.get_constraints(model); init = 0.0)
    isfinite(error) && error >= 0 || throw(ArgumentError("invalid prospective cost"))
    config.solution = error ≈ 0.0
    config.value = config.solution && !LS.is_sat(model) ?
                   LS.sense(model) * LS.compute_objective(model, objective_input) : error
    isfinite(config.value) || throw(ArgumentError("invalid prospective objective"))
    return nothing
end

"""
    retarget_unit!(unit, replacement, Val(:parameters), workspace)

Refresh a single-owner integer trajectory from a privately prepared graph.
The caller guarantees identical domains, scopes, active objectives and variable
order, and keeps the replacement graph immutable until the next publication.
No incumbent or history is modified until all prospective scores are valid.
"""
function LS.retarget_unit!(u::PreparedUnit, replacement, ::Val{:parameters}, work)
    return _publish_parameters!(u, replacement, work, nothing)
end

"""
    retarget_unit!(unit, replacement, Val(:projected), workspace, projections)

Install new finite domains and preprojected assignments using an exclusively
owned pool. The caller supplies exactly the old variable and constraint layout,
with independent domains and parameter storage until the next publication.
"""
function LS.retarget_unit!(
        u::PreparedUnit, replacement, ::Val{:projected}, work, projections)
    return _publish_parameters!(u, replacement, work, projections)
end

function _publish_parameters!(u::PreparedUnit, replacement, work, projections)
    return idle_unit(u) do
        s = u.solver
        model, ctx = s.model, u.context
        typeof(model) === typeof(replacement) && model !== replacement &&
            s.exclusive_incumbent !== nothing && model.best_bound === nothing &&
            !LS._has_incremental(s.state) && model.lifecycle.revision == ctx.revision &&
            s.strategies.acceptance isa
            Union{LS.BestImprovingAcceptance, LS.GreedyPlateauAcceptance} ||
            throw(ArgumentError("incompatible parameter update"))
        current = projections === nothing ? LS.get_values(s.state) : projections.active
        assignment = work.assignment
        scratch = @static isdefined(LS, :_icn_workspace) ? LS._icn_workspace(s.state) :
                          s.state.icn_computations
        _score_parameter_candidate!(
            work.active, current, replacement, work.input, scratch, assignment)
        pool = LS._pool_snapshot(s)
        multi = s.exclusive_incumbent isa LS._ExclusiveFrontier
        retained = 0
        incumbent = !LS.is_empty(pool)
        seed = false
        if projections !== nothing
            multi && length(projections.starts) <= length(work.history) ||
                throw(ArgumentError("Incompatible projected pool capacity"))
            for prior in projections.starts
                retained += 1
                _score_parameter_candidate!(work.history[retained], prior, replacement,
                    work.input, scratch, assignment)
            end
        elseif multi
            length(work.history) == 2 * LS.get_option(s, Val(:solutions)) ||
                throw(ArgumentError("Incompatible solution history capacity"))
            if incumbent
                for config in pool.configurations
                    retained += 1
                    _score_parameter_candidate!(work.history[retained], config.values,
                        replacement, work.input, scratch, assignment)
                end
            end
            for prior in work.archive
                duplicate = false
                for j in 1:retained
                    if all(
                        i -> prior[i] == work.history[j].values[i], eachindex(assignment))
                        duplicate = true
                        break
                    end
                end
                duplicate && continue
                retained += 1
                _score_parameter_candidate!(work.history[retained], prior, replacement,
                    work.input, scratch, assignment)
            end
        else
            if incumbent
                _score_parameter_candidate!(work.best, LS.best_config(pool).values,
                    replacement, work.input, scratch, assignment)
            end
            seed = !isempty(work.archive) && !(incumbent &&
                     all(
                i -> work.archive[1][i] == work.best.values[i], eachindex(assignment)))
            if seed
                _score_parameter_candidate!(work.seed, first(work.archive), replacement,
                    work.input, scratch, assignment)
            end
        end
        try
            model.lifecycle.revision += 1
            if projections !== nothing
                for id in eachindex(assignment)
                    model.variables[id].domain = replacement.variables[id].domain
                    LS._set!(s.state, id, current[id])
                end
            end
            for id in keys(model.constraints)
                LS.set!(model.constraints, id, replacement.constraints[id])
            end
            for id in keys(model.objectives)
                LS.set!(model.objectives, id, replacement.objectives[id])
            end
            LS._replace_pool!(s, LS.pool())
            LS._compute!(s)
            if multi
                for i in 1:retained
                    LS._consider_configuration!(s, work.history[i])
                end
                work.count[] = retained
            else
                incumbent && LS._consider_configuration!(s, work.best)
                seed && LS._consider_configuration!(s, work.seed)
            end
            LS.copy_to!(s.state.fluct, LS._cons_costs(s.state), LS._vars_costs(s.state))
            s.strategies.acceptance isa LS.GreedyPlateauAcceptance &&
                LS._reset_proposal_acceptance!(s.strategies.acceptance, model, s.state)
            LS._selection_result!(s.strategies.variable_selection, :reset)
            u.context = typeof(ctx)(
                ctx.kernel, ctx.frame, ctx.progress, ctx.state, ctx.model,
                ctx.strategy, ctx.logger, model.lifecycle.revision,
                ctx.incremental, ctx.lock, ctx.sink, ctx.receipt)
            return nothing
        catch
            u.status = :failed
            rethrow()
        end
    end
end
