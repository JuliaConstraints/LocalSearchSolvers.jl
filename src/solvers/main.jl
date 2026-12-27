"""
    MainSolver <: AbstractSolver

Main solver. Handle the solving of a model, and optional multithreaded and/or distributed subsolvers.

# Arguments:

  - `model::Model`: A formal description of the targeted problem
  - `state::_State`: An internal state to store the info necessary to a solving run
  - `options::Options`: User options for this solver
  - `subs::Vector{_SubSolver}`: Optional subsolvers
"""
mutable struct MainSolver{R, S, T, M <: _Model, ST <: AbstractState,
    D <: MetaStrategy, P, L <: AbstractLogger, K <: Pool, H} <: MetaSolver
    meta_local_id::Tuple{Int, Int}
    model::M
    options::Options
    @atomic pool::K
    rc_report::R
    rc_sol::S
    rc_stop::T
    remotes::Dict{Int, H}
    state::Union{EmptyState, ST}
    status::Symbol
    strategies::D
    subs::Vector{_SubSolver}
    iterations::Int
    time_stamps::TimeStamps

    # Logger fields
    progress_tracker::P
    logger::L
    pool_lock::ReentrantLock
    remote_runs::Dict{Int, H}
    remote_results::Dict{Int, Any}
    exclusive_incumbent::Union{Nothing, _Pool{Int}, _ExclusiveFrontier}

    # EmptyState cannot determine ST. Both solver layouts supply it explicitly.
    function MainSolver{
            R, S, T, M, ST, D, P, L, K, H}(
            fields::Vararg{Any, 20}) where {R, S, T, M, ST, D, P, L, K, H}
        return new{R, S, T, M, ST, D, P, L, K, H}(fields...)
    end
end

"Closed field layouts captured from an initialized trajectory during preparation."
struct MainSolverLayout{M, ST, L, D, P, K} end

function _construct_main_solver(arguments::Tuple, ::Nothing)
    return MainSolver{typeof(arguments[5]), typeof(arguments[6]), typeof(arguments[7]),
        _Model, State, MetaStrategy, Union{AbstractProgressTracker, Nothing}, AbstractLogger, Pool,
        valtype(typeof(arguments[8]))}(arguments..., nothing)
end
function _construct_main_solver(
        arguments::Tuple, ::MainSolverLayout{M, ST, L, D, P, K}) where {M, ST, L, D, P, K}
    return MainSolver{
        typeof(arguments[5]), typeof(arguments[6]), typeof(arguments[7]), M, ST, D, P, L, K,
        valtype(typeof(arguments[8]))}(arguments..., nothing)
end

"""
Build a trajectory identity tuple: subsolvers retain their coordinator id, while distributed lead identities use the worker id and local index zero.
"""
make_id(::Int, id, ::Val{:lead}) = (id, 0)

function solver(model = model();
        options = Options(),
        pool = pool(),
        strategies = MetaStrategy(model),
        communication = Val(:distributed),
        layout = nothing,
        reporting = Val(:configured)
)
    return _communication_solver(_communication_mode(communication), model,
        options, pool, strategies, layout, reporting)
end
function _communication_solver(
        mode::Val{:local}, model, options, pool, strategies, layout, reporting)
    _main_solver(model, options, pool, strategies, mode, layout, reporting)
end
function _communication_solver(
        mode::Val{:distributed}, model, options, pool, strategies, layout, reporting)
    _load_distributed_backend!()
    return Base.invokelatest(
        _main_solver, model, options, pool, strategies, mode, layout, reporting)
end

_communication_mode(mode::Val{:local}) = mode
_communication_mode(mode::Val{:distributed}) = mode
function _communication_mode(mode::Symbol)
    mode === :local ? Val(:local) :
    mode === :distributed ? Val(:distributed) :
    throw(ArgumentError("communication must be :local or :distributed"))
end

const LocalMainSolver = MainSolver{Channel{Nothing}, Channel{Pool}, Channel{Nothing}}

function _reserve_exclusive_search!(s, indices)
    # Ranking starts with the current assignment and can retain every tied
    # value in the largest finite domain, regardless of the variable count.
    largest = maximum(length, get_variables(s.model); init = 0)
    sizehint!(_neighborhood_workspace(s.state).best_values,
        Base.checked_add(Int(largest), 1); shrink = false)
    # Removing individual entries retains the backing arrays. Never discard
    # existing tabu history when attaching to an already running trajectory.
    tabu = s.strategies.tabu
    if tabu isa Union{KeenTabu, WeakTabu, EventTabu} && isempty(tabu.tabu_list)
        for id in indices
            set!(tabu.tabu_list, id, 1)
        end
        empty_tabu!(tabu)
    end
    return nothing
end

"""
Bind a single-consumer integer trajectory to an owned incumbent buffer.
Only the session owner may access this solver, under its session lock.
Internal pool views expire on each write. Public results must be detached.
"""
function bind_exclusive_incumbent!(s::LocalMainSolver, buffer::Vector{Int})
    get_option(s, Val(:solutions)) == 1 && isempty(s.subs) ||
        throw(ArgumentError("Exclusive storage requires one trajectory and one solution"))
    active = s.state.configuration.values
    active isa Dictionary{Int, Int} && length(active) == length(buffer) ||
        throw(DimensionMismatch("Expected one integer per variable"))
    indices = copy(keys(active))
    _reserve_exclusive_search!(s, indices)
    values = Dictionary(indices, buffer)
    current = _pool_snapshot(s)
    config = Configuration(false, Inf, values)
    resident = _owned_configuration_pool(config)
    s.exclusive_incumbent = resident
    if !is_empty(current)
        source = best_config(current)
        copyto!(config.values, source.values)
        config.solution = source.solution
        config.value = resident.value = source.value
        _replace_pool!(s, resident)
    end
    return nothing
end
_exclusive_pool(s::LocalMainSolver, ::Configuration{Int}) = s.exclusive_incumbent

"""
    bind_exclusive_frontier!(solver)

Reserve every retained assignment for a serial, session-owned integer search.
The owner must detach public results under its lock. Internal pool references
expire on the next write, including a rejected model revision or reset.
"""
function bind_exclusive_frontier!(s::LocalMainSolver)
    capacity = get_option(s, Val(:solutions))
    active = s.state.configuration.values
    capacity > 1 && isempty(s.subs) && active isa Dictionary{Int, Int} ||
        throw(ArgumentError("Expected a single local multi-solution integer trajectory"))
    _reserve_exclusive_search!(s, keys(active))
    slots = [Configuration(false, Inf, copy(active)) for _ in 1:capacity]
    rows = sizehint!(Configuration{Int}[], capacity)
    bank = _ExclusiveFrontier(slots, _Pool{Int}(1, rows, full_pool, Inf))
    current = _pool_snapshot(s)
    if !is_empty(current)
        length(current.configurations) <= capacity || throw(ArgumentError("Oversized pool"))
        for i in eachindex(current.configurations)
            _store_assignment!(slots[i], current.configurations[i])
        end
        _replace_pool!(s, _publish_frontier!(bank, length(current.configurations)))
    end
    s.exclusive_incumbent = bank
    return nothing
end

"Return the constructor's communication mode without inspecting mutable scheduling options."
communication_mode(::MainSolver) = Val(:distributed)
communication_mode(::LocalMainSolver) = Val(:local)

function _check_local_communication(options)
    all(pair -> first(pair) == 1 || last(pair) <= 0, options.process_threads_map) ||
        throw(ArgumentError("local communication cannot schedule remote workers"))
    return nothing
end

function _main_channels(options, ::Val{:local})
    _check_local_communication(options)
    return (Channel{Nothing}(1), Channel{Pool}(1), Channel{Nothing}(1))
end
function _main_channels(options, ::Val{:distributed})
    return _distributed_channels(options)
end

function _solver_reporting(options, ::Val{:configured})
    (create_progress_tracker_from_options(options, "Main"),
        create_logger_from_options(options))
end
function _solver_reporting(options, ::Val{:silent})
    options.print_level === :silent && options.log_mode === :silent &&
        !options.log_to_file &&
        !options.use_progress_meter && options.diagnostics === nothing ||
        throw(ArgumentError("Silent reporting requires explicitly disabled console, file, progress and diagnostic sinks."))
    return nothing, SilentLogger()
end

function _main_solver(model, options, pool, strategies, communication,
        layout = nothing, reporting = Val(:configured))
    mlid = (1, 0)
    rc_report, rc_sol, rc_stop = _main_channels(options, communication)
    remotes, remote_runs = _remote_storage(communication)
    subs = Vector{_SubSolver}()
    ts = TimeStamps(model)

    # Create progress tracker based on solver options
    progress_tracker, logger = _solver_reporting(options, reporting)

    return _construct_main_solver(
        (
            mlid, model, options, pool, rc_report, rc_sol, rc_stop,
            remotes, state(), :not_called, strategies, subs, 0, ts,
            progress_tracker, logger, ReentrantLock(), remote_runs, Dict{Int, Any}()
        ),
        layout)
end

# Local trajectories have no distributed peers. Revalidate on every reset because
# callers retain ownership of the mutable Options object.
function _init!(s::LocalMainSolver, ::Val{:global})
    _check_local_communication(s.options)
    isempty(s.remotes) && isempty(s.remote_runs) ||
        throw(ArgumentError("local communication cannot own remote runs"))
    if !is_specialized(s) && get_option(s, Val(:specialize))
        specialize!(s)
        set_option!(s, Val(:specialize), true)
    end
    empty!(s.remote_results)
    s.rc_stop = Channel{Nothing}(1)
    s.status = :not_called
    return _replace_pool!(s, pool())
end
function _init!(s::LocalMainSolver, ::Val{:remote})
    _check_local_communication(s.options)
    return nothing
end

remote_dispatch!(::LocalMainSolver) = nothing
remote_stop!(::LocalMainSolver) = nothing

# Forwards from TimeStamps
@forward MainSolver.time_stamps add_time!, time_info, get_time

"""
    empty!(s::Solver)
"""
function Base.empty!(s::MainSolver)
    all(isready, values(s.remote_runs)) ||
        error("cannot empty a solver with unfinished remote runs")
    empty!(s.model)
    s.state = state()
    empty!(s.subs)
    empty!(s.remotes)
    empty!(s.remote_runs)
    empty!(s.remote_results)
    _replace_pool!(s, pool())
    s.iterations = 0
    s.status = :not_called
    return s
end

"""
    status(solver)

Return the status of a MainSolver.
"""
status(s::MainSolver) = s.status
iterations(s::MainSolver) = s.iterations
_iterations!(s::MainSolver, value::Int) = s.iterations = value

function _init!(s::MainSolver)
    _init!(s, Val(:global))
    _init!(s, Val(:remote))
    _init!(s, Val(:meta))
    return _init!(s, Val(:local))
end

function stop_while_loop(s::MainSolver, stop::Atomic{Bool}, iter, start_time)
    if stop[]
        s.status = :interrupted
        return false
    end
    if is_sat(s) && _solution_limit_reached(s)
        s.status = :solution_limit
        return false
    end
    # Get iteration and time limit settings
    iter_settings = get_option(s, Val(:iteration))
    time_settings = get_option(s, Val(:time_limit))

    # Extract variables matching logic table
    I = iter_settings[1]  # Stop on iteration only with solution
    L = iter >= iter_settings[2]  # Reached iteration limit
    S = has_solution(s)  # Has solution
    T = time_settings[1]  # Stop on time only with solution
    TL = time() - start_time > time_settings[2]  # Reached time limit

    # Special case: both limits require solution
    if I && T
        # Stop if solution found and either limit reached
        if S && (L || TL)
            s.status = L ? :iteration_limit : :time_limit
            @ls_debug s.logger "Stopping: solution found ($(S)) and $(s.status) reached (iter: $iter/$(iter_settings[2]), time: $(time()-start_time)/$(time_settings[2]))"

            return false
        end
    else
        # Handle iteration limit
        should_stop_iteration = if I
            L && S  # Stop only if limit reached AND has solution
        else
            L      # Stop if limit reached regardless of solution
        end

        # Handle time limit
        should_stop_time = if T
            TL && S  # Stop only if limit reached AND has solution
        else
            TL      # Stop if limit reached regardless of solution
        end

        if should_stop_iteration
            s.status = :iteration_limit
            @ls_debug s.logger "Stopping: iteration limit reached ($(iter)/$(iter_settings[2])) $(I ? "with solution ($(S))" : "(absolute)")"

            return false
        end

        if should_stop_time
            s.status = :time_limit
            @ls_debug s.logger "Stopping: time limit reached ($(time()-start_time)/$(time_settings[2])) $(T ? "with solution ($(S))" : "(absolute)")"
            return false
        end
    end

    return true
end

@testitem "Absolute iteration limits execute exactly the requested work" default_imports=false begin
    import LocalSearchSolvers as LS
    import Test: @test

    function options(limit)
        return LS.Options(
            iteration = limit,
            time_limit = Inf,
            print_level = :silent,
            log_mode = :silent,
            log_to_file = false,
            progress_mode = :none,
            process_threads_map = Dict(1 => 1)
        )
    end

    satisfaction = LS.model()
    foreach(_ -> LS.variable!(satisfaction, LS.domain(1:4)), 1:4)
    LS.constraint!(satisfaction, (x; X) -> 1.0, collect(1:4))
    satisfaction_solver = LS.solver(satisfaction; options = options(3))
    LS.solve!(satisfaction_solver)
    @test LS.status(satisfaction_solver) === :iteration_limit
    @test LS.iterations(satisfaction_solver) == 3
    @test !LS.has_solution(satisfaction_solver)

    optimization = LS.model()
    foreach(_ -> LS.variable!(optimization, LS.domain(1:4)), 1:4)
    LS.constraint!(optimization, (x; X) -> 0.0, collect(1:4))
    LS.objective!(optimization, sum)
    optimization_solver = LS.solver(optimization; options = options(3))
    LS.solve!(optimization_solver)
    @test LS.status(optimization_solver) === :iteration_limit
    @test LS.iterations(optimization_solver) == 3
    @test LS.has_solution(optimization_solver)
end

function remote_dispatch!(s::MainSolver)
    # Register main solver for distributed logging
    register_main_solver(s)

    # Start remote solvers
    for (w, ls) in s.remotes
        s.remote_runs[w] = _remote_call(_run_remote_solver, w, ls)
    end

    # Log start of remote solvers if in full mode
    if !isnothing(s.progress_tracker) && s.logger.config.log_mode == :full
        log_info(s.logger, "Started $(length(s.remotes)) remote solver(s)")
    end
end

function post_process(s::MainSolver)
    path = get_option(s, Val(:info_path))
    sat = is_sat(s)
    if s.status == :not_called
        s.status = :solution_limit
    end
    if !isempty(path)
        info = Dict(
            :solution => has_solution(s) ? collect(best_values(s)) : nothing,
            :time => time_info(s),
            :type => sat ? "Satisfaction" : "Optimization"
        )
        !sat && has_solution(s) && push!(info, :value => best_value(s))
        write(path, JSON.json(info))
    end
end

"""
Publish a one-slot cancellation signal under the coordinator's pool lock, avoiding a blocked second writer.
"""
function _signal_remote_stop!(s::MainSolver)
    # Several completion tasks can request cancellation at once. Publish the
    # one-slot signal under a lock so a second writer cannot block on put!.
    lock(s.pool_lock) do
        return isready(s.rc_stop) || put!(s.rc_stop, nothing)
    end
    return nothing
end

function remote_stop!(s::MainSolver)
    @ls_diagnostic s :summary :remote_collect_begin
    if isempty(s.remotes) && isempty(s.remote_runs)
        unregister_main_solver(s)
        @ls_diagnostic s :summary :remote_collect_end
        return nothing
    end
    if s.status in (:interrupted, :time_limit) || (is_sat(s) && _solution_limit_reached(s))
        _signal_remote_stop!(s)
    end
    failures = Any[]
    try
        @sync for (worker, completion) in s.remote_runs
            @async try
                result = fetch(completion)
                s.remote_results[worker] = result
                @ls_diagnostic s :summary :remote_pool_received worker=worker incoming=_diagnostic_pool(result.pool)
                update_pool!(s, result.pool)
                is_sat(s) && _solution_limit_reached(s) && _signal_remote_stop!(s)
            catch exception
                push!(failures, exception)
                _signal_remote_stop!(s)
            end
        end
    finally
        _signal_remote_stop!(s)
        unregister_main_solver(s)
    end
    @ls_diagnostic s :summary :remote_collect_end
    isempty(failures) || throw(CompositeException(failures))
    return nothing
end
