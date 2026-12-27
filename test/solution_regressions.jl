module SolutionRegressionTests
using Test, Random
include("fix_fixture.jl")
const F = CBLSFixFixture
const LS = F.LS
@testset "Solution scores and immutable pool publication" begin
    @test_throws ArgumentError LS.Options(solutions = 0)
    @test_throws ArgumentError LS.set_option!(LS.Options(), :solutions, 0)
    for threads in unique([1, min(2, Threads.nthreads())]),
        kind in (:optimization, :max, :satisfaction), seed in 1:3

        Random.seed!(seed)
        s = F.build(Dict(1 => threads); kind)
        LS.solve!(s)
        actual = F.truth(s)
        @test actual.feasible == iszero(actual.penalty)
        @test actual.score == (actual.feasible ? actual.objective : actual.penalty)
        @test all(LS.iterations(unit) <= 16 for unit in Any[s; s.subs])
    end
    # Objective magnitude may exceed infeasibility by any amount.
    m = LS.model()
    LS.variable!(m, LS.domain(0:1))
    LS.constraint!(m, (x; X) -> 1.0 - x[1], [1])
    LS.objective!(m, x -> 10.0)
    s = LS.solver(m; options = F.build(Dict(1 => 1)).options)
    LS._init!(s)
    LS._value!(s, 1, 0)
    LS._compute!(s)
    LS._replace_pool!(s, LS.pool(s.state.configuration))
    LS._step!(s)
    @test LS.has_solution(s) && LS.best_value(s) == 10
    @test collect(LS.best_values(s)) == [1]
    # Pool admission must not depend on caller ordering, and must own its values.
    s = F.build(Dict(1 => 1); solutions = 3)
    LS._init!(s)
    LS._replace_pool!(s, LS.pool())
    for (value, assignment) in [
        (3.0, [0, 0]), (2.0, [0, 1]), (1.0, [0, 2]), (4.0, [1, 0]), (1.0, [0, 2])]
        config = LS.Configuration(true, value, LS.Dictionary(1:2, assignment))
        LS._consider_configuration!(s, config)
        config.values[1] = 99
    end
    @test LS.get_value.(s.pool.configurations) == [1, 2, 3]
    @test all(99 ∉ collect(c.values) for c in s.pool.configurations)
    for values in (Float32[0.125, 0.25], Union{Int, Float64}[1, 0.25])
        expected = copy(values)
        assignment = LS.Dictionary(1:2, values)
        config = LS.Configuration(true, 0.0, assignment)
        archived = LS.pool(config)
        assignment[2] = 4
        LS.insert!(assignment, 3, 5)
        @test collect(LS.best_values(archived)) == expected
        @test !haskey(LS.best_values(archived), 3)
        @test typeof(LS.best_values(archived)[1]) === typeof(values[1])
    end
    shared = [1, 2]
    assignment = LS.Dictionary(1:2, [shared, shared])
    archived = LS.best_values(LS.pool(LS.Configuration(true, 0.0, assignment)))
    @test archived[1] === archived[2] && archived[1] !== shared
    shared[1] = 99
    @test archived[1] == [1, 2]
    @testset "Pool snapshots reuse detached indices and keep independent values" begin
        owner = F.build(Dict(1 => 1))
        first_candidate = LS.Configuration(true, 3.0, LS.Dictionary([2, 1], [1, 2]))
        @test LS._consider_configuration!(owner, first_candidate)
        first_snapshot = LS._pool_snapshot(owner)
        input = LS.Dictionary([2, 1], [4, 5])
        @test LS._consider_configuration!(owner, LS.Configuration(true, 2.0, input))
        second_snapshot = LS._pool_snapshot(owner)
        @test keys(LS.best_values(first_snapshot)) === keys(LS.best_values(second_snapshot))
        @test keys(input) !== keys(LS.best_values(second_snapshot))
        input[1] = 99
        LS.insert!(input, 3, 10)
        @test collect(LS.best_values(first_snapshot)) == [1, 2]
        @test collect(LS.best_values(second_snapshot)) == [4, 5]
        @test collect(keys(LS.best_values(second_snapshot))) == [2, 1]

        reordered = LS.Configuration(true, 1.0, LS.Dictionary([1, 2], [6, 7]))
        @test LS._consider_configuration!(owner, reordered)
        @test collect(keys(LS.best_values(owner))) == [1, 2]
        @test LS.best_values(owner)[1] == 6 && LS.best_values(owner)[2] == 7
        @test collect(keys(LS.best_values(second_snapshot))) == [2, 1]
    end
    @testset "Capacity truncation preserves ordering and retained copies" begin
        owner = F.build(Dict(1 => 1); solutions = 3)
        candidate(score, values) = LS.Configuration(true, score, LS.Dictionary(1:2, values))
        for (score, values) in ((1.0, [0, 0]), (2.0, [0, 1]), (3.0, [0, 2]))
            @test LS._consider_configuration!(owner, candidate(score, values))
        end
        previous = LS._pool_snapshot(owner)
        input = candidate(2.0, [1, 0])
        @test LS._consider_configuration!(owner, input)
        current = LS._pool_snapshot(owner)
        @test LS.get_value.(current.configurations) == [1, 2, 2]
        @test [collect(c.values) for c in current.configurations] ==
              [[0, 0], [1, 0], [0, 1]]
        @test previous.configurations[1] !== current.configurations[1]
        @test previous.configurations[2] !== current.configurations[3]
        input.values[2] = 9
        @test collect(current.configurations[2].values) == [1, 0]
        @test [collect(c.values) for c in previous.configurations] ==
              [[0, 0], [0, 1], [0, 2]]
    end
    old = LS._pool_snapshot(s)
    LS._consider_configuration!(s, LS.Configuration(false, 0.0, LS.Dictionary(1:2, [1, 1])))
    @test LS._pool_snapshot(s) === old
    LS._consider_configuration!(s, LS.Configuration(true, 10.0, LS.Dictionary(1:2, [1, 2])))
    @test LS._pool_snapshot(s) === old
    Random.seed!(12)
    s = F.build(Dict(1 => 1); kind = :many, solutions = 3, budget = 64)
    LS.solve!(s)
    @test length(s.pool.configurations) == 3
    @test length(unique(collect(c.values) for c in s.pool.configurations)) == 3
    s = F.build(Dict(1 => min(2, Threads.nthreads())))
    LS.solve!(s)
    count = length(s.subs)
    LS.solve!(s)
    @test length(s.subs) == count
    @test F.truth(s).score == F.truth(s).objective
    s = F.build(Dict(1 => 1); kind = :many)
    LS.solve!(s)
    @test LS.iterations(s) == 0 && LS.status(s) == :solution_limit
    @test empty!(s) === s && !LS.has_solution(s) && LS.iterations(s) == 0
end
end
