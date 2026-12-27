module ConcreteUnitTests
using Test, MetaStrategist
import Random
import LocalSearchSolvers as LS

function example(; domain = 0:4, target = 4, weights = (1.0, 2.0), difference = false)
    model = LS.model()
    foreach(_ -> LS.variable!(model, LS.domain(domain)), 1:2)
    penalty = difference ? ((x; X) -> abs(x[1] - x[2])) : ((x; X) -> abs(sum(x) - target))
    LS.constraint!(model, penalty, 1:2)
    LS.objective!(model, x -> weights[1] * x[1] + weights[2] * x[2])
    options = LS.Options(;
        process_threads_map = Dict(1 => 1), dynamic = false, print_level = :silent,
        log_mode = :silent, log_to_file = false, progress_mode = :none, time_limit = 60.0)
    return LS.solver(model; options, communication = Val(:local))
end
baseline(unit) = unit.baseline
context(unit) = unit.context
values(unit) = collect(LS.best_values(unit.solver))

const DELAY_NEXT_OBJECTIVE = Ref(false)
function deadline_objective(x)
    if DELAY_NEXT_OBJECTIVE[]
        DELAY_NEXT_OBJECTIVE[] = false
        sleep(0.75)
    end
    return abs(only(x) - 2)
end

@testset "Prepared episodes stop at an elapsed deadline without losing ownership" begin
    model = LS.model()
    LS.variable!(model, LS.domain(0:4))
    LS.objective!(model, deadline_objective)
    options = LS.Options(; process_threads_map = Dict(1 => 1), print_level = :silent,
        log_mode = :silent, log_to_file = false, progress_mode = :none)
    solver = LS.solver(model; options, communication = Val(:local))
    unit = LS.prepare_unit(solver; seed = 29, storage = :concrete,
        builder = LS.execution_builder(; mode = :typed))
    try
        @test_throws ArgumentError LS.EpisodeDeadline(time_ns(), -1.0)
        expired = LS.EpisodeDeadline(time_ns(), 0.0)
        @test LS.run_episode!(unit, nothing, expired; iterations = 10) ==
              (; iterations = 0, found = false, interrupted = true)
        @test LS.iterations(solver) == 0
        warm = LS.EpisodeDeadline(time_ns(), Inf)
        @test LS.run_episode!(unit, nothing, warm; iterations = 1).iterations == 1
        LS.reset_unit!(unit)
        DELAY_NEXT_OBJECTIVE[] = true
        deadline = LS.EpisodeDeadline(time_ns(), 0.5)
        result = LS.run_episode!(unit, nothing, deadline; iterations = 10)
        @test !DELAY_NEXT_OBJECTIVE[]
        @test result.iterations == 1 && result.interrupted
        @test LS.iterations(solver) == 1
        @test LS.run_episode!(unit; iterations = 2).iterations == 2
        @test LS.iterations(solver) == 3
    finally
        DELAY_NEXT_OBJECTIVE[] = false
        LS.release_unit!(unit)
    end
end

mutable struct EqualOwner
    id::Int
end
Base.:(==)(::EqualOwner, ::EqualOwner) = true
@noinline function expired_owner!(registry)
    owner = EqualOwner(9)
    registry[owner] = WeakRef(owner)
    return nothing
end

@testset "Ownership registries retain weak identity without finalizer callbacks" begin
    extension = Base.get_extension(LS, :LocalSearchSolversMetaStrategistExt)
    registry = extension.WeakIdentityRegistry{WeakRef}()
    first, second = EqualOwner(1), EqualOwner(1)
    registry[first] = WeakRef(first)
    registry[second] = WeakRef(second)
    @test first == second && first !== second
    @test get(registry, first, nothing).value === first
    @test get(registry, second, nothing).value === second
    @test length(registry.entries) == 2
    delete!(registry, first)
    @test !haskey(registry, first) && haskey(registry, second)
    expired_owner!(registry)
    GC.gc(true)
    @test haskey(registry, second) && length(registry.entries) == 1
end

@testset "Prepared graph copies retain aliases and shared array storage" begin
    extension = Base.get_extension(LS, :LocalSearchSolversMetaStrategistExt)
    builder = LS.execution_builder(; mode = :typed)
    policy = extension.PreparedGraphCopy(builder)
    values = collect(1:6)
    matrix = reshape(values, 2, 3)
    input = (values, values, matrix, (reference = Ref(17), empty = Int[]))
    owned = @inferred extension.copy_prepared_graph(input, IdDict{Any, Any}(), policy)
    @test owned[1:3] == input[1:3] && owned[1] !== values
    @test owned[1] === owned[2]
    owned[3][1, 1] = 91
    @test owned[1][1] == 91 && values[1] == 1
    @test owned[4].reference !== input[4].reference && owned[4].reference[] == 17
    @test isempty(owned[4].empty) && owned[4].empty !== input[4].empty
    costs = LS.Dictionary([1, 2], [2.0, 3.0])
    fluctuations = LS.Fluct(costs, costs)
    LS.set!(fluctuations.cons, 1, 17.0)
    copied = extension.copy_prepared_graph(fluctuations, IdDict{Any, Any}(), policy)
    @test copied.cons[1] == 17.0 && copied.vars[1] == 0.0
    @test copied.cons !== fluctuations.cons
    assignment = LS.Dictionary([1, 2], [3, 4])
    configuration = LS.Configuration(true, 7.0, assignment)
    peer = LS.Configuration(true, 8.0, assignment)
    memo = IdDict{Any, Any}()
    owned_configuration = @inferred LS._copy_pool_configuration(configuration, memo)
    owned_peer = LS._copy_pool_configuration(peer, memo)
    @test owned_configuration !== configuration && owned_configuration.values !== assignment
    @test owned_configuration.values === owned_peer.values
    @test owned_configuration.value == 7.0 && collect(owned_configuration.values) == [3, 4]
    @test LS._copy_pool_configuration(configuration, memo) === owned_configuration
    options = LS.Options(; execution_builder = builder, diagnostics = nothing,
        process_threads_map = Dict(1 => 2), progress_mode = :none)
    owned_options = @inferred extension.copy_prepared_graph(
        options, IdDict{Any, Any}(), policy)
    @test owned_options !== options && owned_options.execution_builder === builder
    @test owned_options.process_threads_map == options.process_threads_map
    @test owned_options.process_threads_map !== options.process_threads_map
    options.execution_builder = LS.execution_builder(; mode = :typed)
    @test_throws ArgumentError extension.copy_prepared_graph(
        options, IdDict{Any, Any}(), policy)
    @test isempty(Test.detect_ambiguities(extension; recursive = false))
end

@testset "Cold execution layout declares telemetry ownership" begin
    solver = example()
    LS._init!(solver)
    layout = LS.execution_layout(solver)
    builder = LS.execution_builder(; mode = :typed, layout)
    @test builder.telemetry == :none
    extension = Base.get_extension(LS, :LocalSearchSolversMetaStrategistExt)
    solver.options.execution_builder = builder
    policy = extension.PreparedGraphCopy(builder, solver.model)
    copied = @inferred extension.copy_prepared_graph(
        solver.options, IdDict{Any, Any}(), policy)
    @test copied.execution_builder === builder && copied !== solver.options
    @test copied.iteration === solver.options.iteration
    @test_throws ArgumentError LS.execution_builder(;
        mode = :typed, layout, telemetry = :improvements)
    observed = LS.execution_layout(solver; telemetry = :improvements)
    @test LS.execution_builder(;
        mode = :typed, layout = observed, telemetry = :improvements).telemetry ==
          :improvements
    @test_throws ArgumentError LS.execution_builder(;
        mode = :typed, layout = observed, telemetry = :none)
end

primitive type ReceiptInteger <: Signed 8 end
Base.show(io::IO, value::ReceiptInteger) = print(io, reinterpret(Int8, value))

@testset "Matrix scratch is reserved for evaluators that use X" begin
    model = LS.model()
    foreach(_ -> LS.variable!(model, LS.domain(0:4)), 1:3)
    LS.constraint!(model, values -> abs(sum(values) - 4), 1:2)
    @test size(LS.state(model).icn_computations) == (0, 0)

    observed_shape = Ref((0, 0))
    LS.constraint!(model, (values; X) -> begin
            observed_shape[] = size(X)
            X[1, 1] = abs(sum(values) - 3)
            return X[1, 1]
        end, 2:3)
    state = LS.state(model)
    @test observed_shape[] == size(state.icn_computations) ==
          (3, LS.CompositionalNetworks.max_icn_length())
end

@testset "Compiled ICNs reserve the declared scope and share one trajectory matrix" begin
    CN = LS.CompositionalNetworks
    function compiled(layers, operations; parameters, parameter_values = (;))
        network = CN.ICN(; layers, parameters, parameter_values,
            connection = UInt32.(eachindex(layers)))
        fill!(network.weights.parent, false)
        offset = 0
        for (layer, selected) in zip(network.layers, operations)
            for operation in selected
                position = findfirst(==(operation), collect(keys(layer.fn)))
                network.weights.parent[offset + position] = true
            end
            offset += length(layer.fn)
        end
        return CN.composition(network)
    end
    scalar_layers = [CN.Transformation, CN.Arithmetic, CN.Aggregation, CN.Comparison]
    parameters = [:dom_size, :numvars, :val, :vals]
    fused = compiled(scalar_layers, ((:id,), (:sum,), (:sum,), (:id,)); parameters)
    matrix = compiled(
        scalar_layers, ((:id, :count_equal), (:product,), (:sum,), (:id,)); parameters)
    arguments = (; dom_size = 3, numvars = 3, val = 2, vals = (1, 3))
    function model(evaluator; opaque = nothing, fixed = (1, 2))
        problem = LS.model()
        for value in fixed
            LS.variable!(problem, LS.domain([value]))
        end
        LS.constraint!(problem, evaluator, [1, 1, 2]; arguments...)
        isnothing(opaque) || LS.constraint!(problem, opaque, [1, 2])
        return problem
    end
    fused_model = model(fused)
    @test size(LS.state(fused_model).icn_computations) == (0, 0)
    matrix_model = model(matrix)
    first_state = LS.state(matrix_model)
    other_state = LS.state(matrix_model)
    @test size(first_state.icn_computations) == (3, 2)
    @test size(other_state.icn_computations) == (3, 2)
    @test other_state.icn_computations !== first_state.icn_computations
    expected = Base.invokelatest(matrix, [1, 1, 2]; arguments...)
    @test LS.get_penalty(first_state) == expected

    observed_shape = Ref((0, 0))
    opaque = (values; X) -> (observed_shape[] = size(X); 0.0)
    mixed = LS.state(model(matrix; opaque))
    @test observed_shape[] == size(mixed.icn_computations) == (2, CN.max_icn_length())
    @test LS.get_penalty(mixed) == expected
    @test_throws ArgumentError LS.constraint!(matrix_model, matrix, [1, 1, 2]; X = nothing)

    event_parameters = (; pair_vars = [2 3; 1 1], op = (<=), val = 1)
    event = compiled(
        [CN.EventMap, CN.SegmentMap, CN.Arithmetic, CN.Aggregation, CN.Comparison],
        ((:weighted_interval_segments,), (:loads,),
            (:sum,), (:maximum,), (:condition_residual,));
        parameters = collect(keys(event_parameters)), parameter_values = event_parameters)
    @test CN.composition_workspace_requirements(event, 2).kind === :events
    long_events = merge(event_parameters, (; pair_vars = [2 3 1; 1 1 1]))
    function event_fixture(; incremental = false)
        problem = LS.model()
        for value in (0, 2, 5)
            LS.variable!(problem, LS.domain([value]))
        end
        LS.constraint!(problem, event, [1, 2]; event_parameters...)
        LS.constraint!(problem, event, [2, 3]; event_parameters...)
        LS.constraint!(problem, event, [1, 2, 3]; long_events...)
        if incremental
            LS.constraint!(
                problem, LS.Constraints.penalty_f(:all_different, :repair), [1, 2, 3])
        end
        return LS.specialize(problem)
    end
    event_model = event_fixture()
    event_state = LS.state(event_model)
    event_layout = @inferred LS._search_workspace_layout(event_model, event_state)
    matrix_layout = @inferred LS._search_workspace_layout(matrix_model, first_state)
    @test typeof(event_layout) === typeof(matrix_layout)
    @test isempty(matrix_layout.icn_events)
    @test size(event_state.icn_computations) == (0, 0)
    @test Dict(arity => length(buffer.events)
    for (arity, buffer) in event_state.icn_events) ==
          Dict(2 => 4, 3 => 6)
    @test LS.state(event_model).icn_events[2].events !== event_state.icn_events[2].events
    events = LS.get_constraints(event_model)
    scratch = LS._icn_workspace(event_state)
    @test LS._constraint_workspace(events[1], scratch) ===
          LS._constraint_workspace(events[2], scratch)
    @test LS._constraint_workspace(events[1], scratch) !==
          LS._constraint_workspace(events[3], scratch)
    @test LS.get_penalty(event_state) == 0.0
    context = LS.SearchContext(event_model, event_state, nothing)
    candidate = Base.invokelatest(event, [0, 0]; event_parameters...) +
                Base.invokelatest(event, [0, 5]; event_parameters...) +
                Base.invokelatest(event, [0, 0, 5]; long_events...)
    @test LS._candidate_cost(context, LS.AssignMove(2, 0)) == candidate == 2.0
    function event_score_allocations(constraint, values, scratch)
        LS.apply(constraint, values, scratch)
        return @allocated LS.apply(constraint, values, scratch)
    end
    @test event_score_allocations(events[1], [0, 0], scratch) == 0

    options = LS.Options(; dynamic = false, process_threads_map = Dict(1 => 1),
        print_level = :silent, log_mode = :silent, log_to_file = false)
    feasible = (0, 0)
    unit = LS.prepare_unit(
        LS.solver(model(matrix; fixed = feasible); options, communication = Val(:local));
        seed = 29, storage = :concrete)
    try
        retained = unit.solver.state.icn_computations
        revision = LS.model_revision(unit.solver.model)
        oversized = CN.Composition(matrix.f, matrix.ir, matrix.network, matrix.cache,
            (; kind = :matrix, columns = 3))
        @test_throws "retarget ICN scratch exceeds the prepared capacity" LS.retarget_unit!(
            unit, LS.specialize(model(oversized; fixed = feasible)); values = collect(feasible))
        @test LS.model_revision(unit.solver.model) == revision
        @test unit.solver.state.icn_computations === retained
        @test LS.retarget_unit!(
            unit, LS.specialize(model(matrix; fixed = feasible)); values = collect(feasible)) ===
              unit
        @test unit.solver.state.icn_computations === retained
        receipt_layout = LS.unit_receipt(unit).resources.prepared_workspaces
        @test (receipt_layout.icn_rows, receipt_layout.icn_columns) == (3, 2)
    finally
        LS.release_unit!(unit)
    end

    event_unit = LS.prepare_unit(
        LS.solver(event_model; options, communication = Val(:local));
        seed = 29, storage = :concrete)
    try
        state = event_unit.solver.state
        retained = state.icn_events[2].events
        @test LS.unit_receipt(event_unit).resources.prepared_workspaces.icn_events ==
              ((; arity = 2, events = 4), (; arity = 3, events = 6))
        resize!(retained, 3)
        revision = LS.model_revision(event_model)
        @test_throws "retarget ICN event scratch differs from the prepared capacity" LS.retarget_unit!(
            event_unit, event_fixture(); values = [0, 2, 5])
        @test LS.model_revision(event_model) == revision
        resize!(retained, 4)
        @test LS.retarget_unit!(event_unit, event_fixture(); values = [0, 2, 5]) ===
              event_unit
        @test event_unit.solver.state.icn_events[2].events === retained
    finally
        LS.release_unit!(event_unit)
    end
    mixed_unit = LS.prepare_unit(
        LS.solver(
            event_fixture(; incremental = true); options, communication = Val(:local));
        seed = 29, storage = :concrete)
    try
        state = mixed_unit.solver.state
        @test LS._has_incremental(state)
        @test LS._invariant(state, 1).external === state.icn_events[2]
        @test LS._invariant(state, 2).external === state.icn_events[2]
        @test LS._invariant(state, 3).external === state.icn_events[3]
        snapshot = LS.snapshot_unit(mixed_unit)
        @test snapshot.graph.state.icn_events[2].events !== state.icn_events[2].events
        @test LS._invariant(snapshot.graph.state, 1).external ===
              snapshot.graph.state.icn_events[2]
        LS.reset_unit!(mixed_unit)
        restored = mixed_unit.solver.state
        @test restored.icn_events[2].events !== state.icn_events[2].events
        @test LS._invariant(restored, 1).external === restored.icn_events[2]
        @test LS._invariant(restored, 2).external === restored.icn_events[2]
        context = LS.SearchContext(mixed_unit.solver.model, restored, nothing)
        @test LS._candidate_cost(context, LS.AssignMove(2, 0)) == candidate + 1.0
    finally
        LS.release_unit!(mixed_unit)
    end
end

@testset "Receipt evaluator names preserve multiplicity and order" begin
    extension = Base.get_extension(LS, :LocalSearchSolversMetaStrategistExt)
    solver = example()
    LS.specialize!(solver)
    LS._init!(solver)
    layout = LS.execution_layout(solver)
    @test layout.evaluator_name isa String
    @test extension._receipt_evaluators(solver.model, layout) ==
          extension._receipt_evaluators(solver.model, nothing)
    other = LS.specialize(example(; difference = true).model)
    @test !applicable(extension._receipt_evaluators, other, layout)
    for (F, evaluators) in ((typeof(sum), (sum, sum)),
        (Union{typeof(sum), typeof(maximum)}, (sum, maximum, sum)))
        constraints = LS.Dictionary{Int, LS.Constraint{F}}()
        @test extension._evaluator_types(
            constraints, extension._evaluator_name(constraints)) == ()
        for (index, f) in enumerate(evaluators)
            insert!(constraints, index, LS.Constraint(F, LS.Constraint(f, [1])))
        end
        @test extension._evaluator_types(
            constraints, extension._evaluator_name(constraints)) ==
              map(f -> string(typeof(f)), evaluators)
    end
end

@testset "Execution receipts keep the canonical identity" begin
    extension = Base.get_extension(LS, :LocalSearchSolversMetaStrategistExt)
    unit = LS.prepare_unit(
        example(); seed = 42, builder = LS.execution_builder(; mode = :typed))
    try
        receipt = LS.unit_receipt(unit)
        layout = receipt.resources.prepared_workspaces
        @test layout.icn_rows == size(unit.solver.state.icn_computations, 1)
        @test layout.icn_columns == size(unit.solver.state.icn_computations, 2)
        @test layout.constraint_scope == maximum(c -> length(c.vars),
            LS.get_constraints(unit.solver.model); init = 0)
        description = Base.structdiff(receipt, (; schema = nothing, identity = nothing))
        @test receipt ==
              MetaStrategist.receipt_snapshot(MetaStrategist.preparation_receipt(;
            description...))

        custom = merge(description,
            (; provenance = ((; revision = reinterpret(ReceiptInteger, Int8(3))),)))
        reference = MetaStrategist.preparation_receipt(; custom...)
        @test extension._validate_execution_metadata(custom.provenance) === nothing
        @test extension._execution_receipt(custom, nothing).identity == reference.identity
    finally
        LS.release_unit!(unit)
    end
end

@testset "Concrete prepared carriers retain actual episodes and snapshot replay" begin
    units = Any[]
    try
        concrete = LS.prepare_unit(example(); seed = 42, storage = :concrete,
            builder = LS.execution_builder(; mode = :typed))
        push!(units, concrete)
        dynamic = LS.prepare_unit(
            example(); seed = 42, builder = LS.execution_builder(; mode = :typed))
        push!(units, dynamic)
        @test LS.unit_storage(concrete) == :concrete && LS.unit_storage(dynamic) == :dynamic
        @test all(name -> isconcretetype(fieldtype(typeof(concrete), name)),
            (:context, :baseline, :builder, :borrowed))
        @test fieldtype(typeof(dynamic), :context) === Any &&
              fieldtype(typeof(dynamic), :baseline) === Any
        @test @inferred(baseline(concrete)) === concrete.baseline
        @test @inferred(context(concrete)) === concrete.context
        outer_rng = copy(Random.default_rng())
        first = @inferred LS.run_episode!(concrete; iterations = 64)
        reference = LS.run_episode!(dynamic; iterations = 64)
        @test rand(copy(Random.default_rng()), UInt128) == rand(outer_rng, UInt128)
        @test first == reference && first.iterations == 64
        @test values(concrete) == values(dynamic)
        @test LS.best_value(concrete.solver) == LS.best_value(dynamic.solver)
        fixed = LS.prepare_unit(example(); seed = 42, storage = Val(:concrete),
            builder = LS.execution_builder(; mode = :typed))
        push!(units, fixed)
        @test typeof(fixed) === typeof(concrete)
        @test (@inferred LS.run_episode!(fixed; iterations = 64)) == first
        @test values(fixed) == values(concrete)
        @test LS.best_value(fixed.solver) == LS.best_value(concrete.solver)
        @test LS.unit_storage(fixed) == :concrete
        @test_throws ArgumentError LS.prepare_unit(example(); storage = Val(:unknown))
        snapshot = LS.snapshot_unit(concrete)
        LS.run_episode!(concrete; iterations = 32)
        expected = values(concrete)
        @test LS.restore_unit!(concrete, snapshot) === concrete
        LS.run_episode!(concrete; iterations = 32)
        @test values(concrete) == expected
        @test LS.reset_unit!(concrete) === concrete
        @test LS.run_episode!(concrete; iterations = 64) == first
        @test values(concrete) == values(dynamic)
        @test concrete.context.frame.solver === concrete.solver
        before = (concrete.context, concrete.baseline,
            values(concrete), LS.iterations(concrete.solver))
        @test_throws ArgumentError LS.restore_unit!(
            concrete, merge(snapshot, (schema = 1,)))
        @test_throws ArgumentError LS.reconfigure_unit!(
            concrete; model = example(; target = 2).model)
        @test (concrete.context, concrete.baseline,
            values(concrete), LS.iterations(concrete.solver)) == before

        changed = example(; domain = 1:3, target = 3, weights = (3.0, -1.0))
        replacement = LS.reprepare_unit(concrete; model = changed.model,
            strategy = concrete.solver.strategies, seed = 42)
        push!(units, replacement)
        @test replacement !== concrete && replacement.solver.model !== changed.model
        @test replacement.solver.strategies !== concrete.solver.strategies
        @test LS.unit_storage(replacement) == :concrete
        @test isconcretetype(fieldtype(typeof(replacement), :context))
        @test isconcretetype(fieldtype(typeof(replacement), :baseline))
        @test (concrete.context, concrete.baseline,
            values(concrete), LS.iterations(concrete.solver)) == before
        LS.run_episode!(replacement; iterations = 256)
        result = values(replacement)
        @test LS.has_solution(replacement.solver) && sum(result) == 3 &&
              all(in(1:3), result)
        @test LS.best_value(replacement.solver) == 3result[1] - result[2]
        other = LS.reprepare_unit(replacement;
            model = example(; domain = 2:3, difference = true, weights = (-1.0, 1.0)).model)
        push!(units, other)
        LS.run_episode!(other; iterations = 256)
        result = values(other)
        @test LS.has_solution(other.solver) && result[1] == result[2] &&
              all(in(2:3), result)
        @test LS.best_value(other.solver) == -result[1] + result[2]

        limited = LS.prepare_unit(example(); storage = :concrete,
            builder = LS.execution_builder(; mode = :typed, max_buffers = 1))
        push!(units, limited)
        original = context(limited)
        @test_throws ArgumentError LS.reprepare_unit(limited)
        @test context(limited) === original && limited.status == :prepared
        @test LS.run_episode!(limited; iterations = 16).iterations == 16
        @test_throws ArgumentError LS.prepare_unit(example(); storage = :unknown)
    finally
        foreach(LS.release_unit!, reverse(units))
    end
end

@testset "Explicit silent reporting preserves the real numerical trajectory" begin
    reference = example()
    options = LS.Options(;
        process_threads_map = Dict(1 => 1), print_level = :silent, log_mode = :silent,
        log_to_file = false, use_progress_meter = false, time_limit = 60.0)
    quiet = LS.solver(
        reference.model; options, communication = Val(:local), reporting = Val(:silent))
    @test quiet.logger isa LS.SilentLogger && quiet.progress_tracker === nothing
    @test reference.logger isa LS.Logger # The ordinary reporting API is unchanged.
    @test LS._logger_diagnostics(quiet.logger) === nothing
    first = second = nothing
    try
        first = LS.prepare_unit(reference; seed = 42, storage = Val(:concrete),
            builder = LS.execution_builder(; mode = :typed))
        second = LS.prepare_unit(quiet; seed = 42, storage = Val(:concrete),
            builder = LS.execution_builder(; mode = :typed))
        @test LS.run_episode!(first; iterations = 64) ==
              LS.run_episode!(second; iterations = 64)
        @test values(first) == values(second)
        @test LS.best_value(reference) == LS.best_value(quiet)
    finally
        first === nothing || LS.release_unit!(first)
        second === nothing || LS.release_unit!(second)
    end
    invalid = LS.Options(; print_level = :minimal, log_mode = :silent,
        log_to_file = false, use_progress_meter = false)
    @test_throws ArgumentError LS.solver(
        reference.model; options = invalid, reporting = Val(:silent))
    @test_throws ArgumentError setproperty!(quiet.logger, :diagnostics, LS.DiagnosticLog())
end
end
