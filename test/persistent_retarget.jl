module PersistentRetargetTests
using Test, Random, MetaStrategist
import LocalSearchSolvers as LS

struct SumTarget <: Function
    target::Int
    invalid::Bool
end
(cost::SumTarget)(x; X) = cost.invalid ? NaN : Float64(abs(sum(x) - cost.target))
struct Weights <: Function
    values::Vector{Float64}
end
(cost::Weights)(x) = sum(w * v for (w, v) in zip(cost.values, x))
function example(; target = 2, weights = [1.0, 2.0], invalid = false)
    model = LS.model()
    foreach(_ -> LS.variable!(model, LS.domain([0, 1, 2])), 1:2)
    LS.constraint!(model, SumTarget(target, invalid), 1:2)
    LS.objective!(model, Weights(weights))
    return LS.specialize(model)
end

@testset "Fixed-layout retarget preserves the actual search owner and rejects unsafe edits" begin
    options = LS.Options(;
        process_threads_map = Dict(1 => 1), dynamic = false, print_level = :silent,
        log_mode = :silent, log_to_file = false, progress_mode = :none, solutions = 4)
    solver = LS.solver(example(); options, communication = Val(:local))
    unit = LS.prepare_unit(solver; seed = 42, storage = Val(:concrete))
    try
        LS.run_episode!(unit; iterations = 64)
        model = solver.model
        state = solver.state
        kernel = unit.context.kernel
        strategy = solver.strategies
        rng = unit.rng
        iterations = solver.iterations
        next_random = rand(copy(rng), UInt64, 8)
        revision = LS.model_revision(model)
        replacement = example(; target = 3, weights = [3.0, 1.0])
        prior_pool = LS._pool_snapshot(solver)
        prior_values = copy(LS.best_values(prior_pool))
        candidates = [[2, 1], [1, 2]]
        @test LS.retarget_unit!(unit, replacement; values = [1, 2], candidates) === unit
        @test unit.solver === solver && solver.model === model && solver.state === state
        @test unit.context.kernel === kernel && solver.strategies === strategy &&
              unit.rng === rng
        @test rand(copy(rng), UInt64, 8) == next_random && solver.iterations == iterations
        @test LS.get_penalty(state) == 0 && LS.get_value(state) == 5
        @test LS.model_revision(model) == revision + 1
        @test LS.has_solution(solver) && LS.best_value(solver) == 5
        @test LS._solution_count(LS._pool_snapshot(solver)) == 2
        fill!(last(candidates), 9)
        @test collect(LS.best_values(LS._pool_snapshot(solver))) == [1, 2]
        @test LS.best_values(prior_pool) == prior_values
        revision = LS.model_revision(model)
        @test_throws ArgumentError LS.retarget_unit!(unit, example(); values = [9, 0])
        @test_throws ArgumentError LS.retarget_unit!(
            unit, example(; invalid = true); values = [1, 1])
        @test LS.model_revision(model) == revision && unit.context.kernel === kernel
        lease = LS._lease_model!(model, revision)
        try
            @test_throws ArgumentError LS.retarget_unit!(unit, example(); values = [1, 1])
        finally
            LS._release_model!(lease)
        end
        @test LS.model_revision(model) == revision
        @test LS.run_episode!(unit; iterations = 8).iterations == 8
        LS.reset_unit!(unit)
        @test solver.iterations == iterations && LS.best_value(solver) == 5
    finally
        LS.release_unit!(unit)
    end
    @test_throws ArgumentError LS.retarget_unit!(unit, example(); values = [1, 1])
end

@testset "Retarget layout comparisons retain ordered identity without materializing keys" begin
    extension = Base.get_extension(LS, :LocalSearchSolversMetaStrategistExt)
    left = LS.Dictionary([1, 2, 3], [4, 5, 6])
    same = LS.Dictionary([1, 2, 3], [8, 9, 10])
    reordered = LS.Dictionary([3, 2, 1], [6, 5, 4])
    @test extension.same_retarget_ids(keys(left), keys(same))
    @test !extension.same_retarget_ids(keys(left), keys(reordered))
    @test !extension.same_retarget_ids(keys(left), (1, 2))
    @test extension.same_retarget_ids((), ())
    @test extension.same_retarget_ids([1, 2, 3], keys(left))
end

@testset "Concrete retarget checkpoints an empty CSP pool and rolls back a failed checkpoint" begin
    function satisfaction(target)
        model = LS.model()
        foreach(_ -> LS.variable!(model, LS.domain(0:2)), 1:2)
        LS.constraint!(model, SumTarget(target, false), 1:2)
        return LS.specialize(model)
    end
    options = LS.Options(; dynamic = false, process_threads_map = Dict(1 => 1),
        print_level = :silent, log_mode = :silent, log_to_file = false)
    solver = LS.solver(satisfaction(2); options, communication = Val(:local))
    unit = LS.prepare_unit(solver; seed = 29, storage = :concrete)
    try
        initial = typeof(unit.baseline)
        @test LS.retarget_unit!(unit, satisfaction(9); values = [1, 1]) === unit
        @test typeof(unit.baseline) === initial
        @test LS.is_empty(LS._pool_snapshot(solver)) && !LS.has_solution(solver)
        LS.reset_unit!(unit)
        @test LS.is_empty(LS._pool_snapshot(solver)) && !LS.has_solution(solver)
        @test LS.run_episode!(unit; iterations = 1).iterations == 1
        @test !LS.has_solution(solver)

        model = solver.model
        revision = LS.model_revision(model)
        assignment = collect(LS.get_values(solver.state))
        pool = LS._pool_snapshot(solver)
        score = LS.get_penalty(solver.state)
        iterations = LS.iterations(solver)
        random_draw = rand(copy(unit.rng), UInt)
        baseline = unit.baseline
        status = unit.status
        extension = Base.get_extension(LS, :LocalSearchSolversMetaStrategistExt)
        function fail_checkpoint(args...)
            @test LS.model_revision(model) == revision + 1
            @test LS.has_solution(solver)
            error("injected checkpoint failure")
        end
        @test_throws "injected checkpoint failure" extension.retarget_prepared_unit!(
            unit, satisfaction(2), true; values = [1, 1], candidates = (),
            checkpoint_snapshot = fail_checkpoint)
        @test LS.model_revision(model) == unit.context.revision == revision
        @test first(LS.get_constraints(model)).f.target == 9
        @test collect(LS.get_values(solver.state)) == assignment
        @test LS.get_penalty(solver.state) == score
        restored_pool = LS._pool_snapshot(solver)
        @test LS.is_empty(restored_pool) == LS.is_empty(pool)
        if !LS.is_empty(pool)
            @test LS.best_value(restored_pool) == LS.best_value(pool)
        end
        @test LS.iterations(solver) == iterations
        @test rand(copy(unit.rng), UInt) == random_draw
        @test unit.baseline === baseline && unit.status === status
        @test LS.run_episode!(unit; iterations = 1).iterations == 1
    finally
        LS.release_unit!(unit)
    end
end
end
