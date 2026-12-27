@testset "Explicit local communication retains real solver execution" begin
    function local_options(threads = 1)
        LS.Options(; process_threads_map = Dict(1 => threads),
            iteration = (false, 32), time_limit = 60.0,
            print_level = :silent, log_mode = :silent, log_to_file = false, progress_mode = :none)
    end
    function local_model()
        m = LS.model()
        foreach(_ -> LS.variable!(m, LS.domain(1:4)), 1:4)
        LS.constraint!(m, (x; X) -> 0.0, collect(1:4))
        LS.objective!(m, sum)
        return m
    end
    owned = @inferred LS.solver(
        local_model(); options = local_options(), communication = Val(:local))
    @test LS.communication_mode(owned) === Val(:local)
    @test owned.rc_report isa Base.Channel{Nothing}
    @test owned.rc_sol isa Base.Channel{LS.Pool}
    @test owned.rc_stop isa Base.Channel{Nothing}
    @test isconcretetype(typeof(owned))
    for _ in 1:2
        LS.solve!(owned)
        @test LS.iterations(owned) == 32 && LS.has_solution(owned)
        @test all(value -> value in 1:4, LS.best_values(owned))
        @test LS.best_value(owned) == sum(LS.best_values(owned))
        @test isempty(owned.remotes) && isempty(owned.remote_runs) &&
              isempty(owned.remote_results)
    end
    owned.options.process_threads_map[2] = 1
    previous = collect(LS.best_values(owned))
    @test_throws ArgumentError LS.solve!(owned)
    @test collect(LS.best_values(owned)) == previous
    @test_throws ArgumentError LS.solver(
        local_model(); options = local_options(), communication = :unknown)
    @test_throws ArgumentError LS.solver(local_model();
        options = LS.Options(; process_threads_map = Dict(1 => 1, 2 => 1)), communication = :local)
    local_threads = min(Threads.nthreads(), 2)
    threaded = LS.solver(
        local_model(); options = local_options(local_threads), communication = :local)
    LS.solve!(threaded)
    @test length(threaded.subs) == local_threads - 1
    @test all(sub -> LS.iterations(sub) > 0, threaded.subs)
    @test LS.has_solution(threaded)
    distributed = LS.solver(local_model(); options = local_options())
    @test LS.communication_mode(distributed) === Val(:distributed)
    @test all(channel -> channel isa RemoteChannel,
        (distributed.rc_report, distributed.rc_sol, distributed.rc_stop))
    LS.solve!(distributed)
    @test LS.iterations(distributed) == 32 && LS.has_solution(distributed)
end

@testset "Repeated solves reuse private scratch and retain independent snapshots" begin
    model = LS.model()
    foreach(_ -> LS.variable!(model, LS.domain(1:4)), 1:4)
    LS.constraint!(model, (x; X) -> 1.0, collect(1:4))
    options = LS.Options(iteration = 64, time_limit = Inf, print_level = :silent,
        log_mode = :silent, log_to_file = false, progress_mode = :none,
        process_threads_map = Dict(1 => 1))
    s = LS.solver(model; options)
    LS.solve!(s)
    scratch = s.state.neighborhood
    matrix = s.state.icn_computations
    events = s.state.icn_events
    input = s.state.constraint_input
    old = s.state.configuration.values
    snapshot = collect(old)
    published = LS.best_values(s)
    saved_values = collect(published)
    saved_costs = copy(s.state.cons_costs)
    old_costs = s.state.cons_costs
    for _ in 1:3
        # A stale scratch entry must not leak into a later trajectory.
        push!(scratch.edit_previous, -1)
        push!(scratch.edit_current, -1)
        LS.solve!(s)
        @test LS.iterations(s) == 64
        @test LS.status(s) === :iteration_limit
        @test s.state.neighborhood === scratch
        @test s.state.icn_computations === matrix
        @test s.state.icn_events === events
        @test s.state.constraint_input === input
        @test s.state.configuration.values !== old
        @test collect(old) == snapshot
        @test isempty(scratch.edit_previous) && isempty(scratch.edit_current)
        @test LS.best_values(s) !== published
        @test keys(LS.best_values(s)) !== keys(published)
        @test keys(LS.best_values(s)) !== keys(s.state.configuration.values)
        @test collect(published) == saved_values
        @test s.state.cons_costs !== old_costs
        @test collect(old_costs) == collect(saved_costs)
    end
    other = LS.solver(model; options = deepcopy(options))
    LS.solve!(other)
    @test other.state.neighborhood !== scratch
    @test other.state.icn_computations !== matrix
    @test other.state.icn_events !== events
    @test other.state.constraint_input !== input
end

@testset "Single trajectory isolates callbacks and propagates worker errors" begin
    model = LS.model()
    LS.variable!(model, LS.domain(1:2))
    LS.constraint!(model, (x; X) -> 1.0, 1:1)
    caller = current_task()
    seen = Ref{Task}()
    function fail_on_worker(_)
        seen[] = current_task()
        error("trajectory failure")
    end
    options = LS.Options(iteration = 4, time_limit = Inf, print_level = :silent,
        log_mode = :silent, log_to_file = false, progress_mode = :none,
        process_threads_map = Dict(1 => 1), execution_builder = fail_on_worker)
    solver = LS.solver(model; options)
    stop = Threads.Atomic{Bool}(false)
    failure = try
        LS.solve!(solver, stop)
        nothing
    catch err
        err
    end
    @test failure isa CompositeException
    @test only(failure.exceptions) isa TaskFailedException
    @test only(failure.exceptions).task === seen[] !== caller
    @test istaskfailed(seen[]) && stop[]

    options.execution_builder = nothing
    LS.solve!(solver)
    old = LS.best_values(solver)
    LS.solve!(solver)
    @test LS.iterations(solver) == 4 && LS.status(solver) === :iteration_limit
    current = LS.best_values(solver)
    saved = collect(current)
    # Even structural edits to a superseded result cannot affect a later run.
    old[1] = 9
    LS.insert!(old, 2, 10)
    @test collect(keys(current)) == [1]
    @test collect(current) == saved
end
