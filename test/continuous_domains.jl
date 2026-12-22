module ContinuousDomainSearchTests
using Test, Random
import ConstraintDomains as CD
import Intervals as IntervalSyntax
import LocalSearchSolvers as LS
import MetaStrategist

const TARGET = 0.371239871

struct SampledTestDomain <: CD.ContinuousDomain{Float64}
    values::Vector{Float64}
end

CD.get_domain(domain::SampledTestDomain) = domain.values
Base.in(value, domain::SampledTestDomain) = value in domain.values

@testset "Generic continuous proposals use the supplied random stream" begin
    domain = SampledTestDomain([0.0, 0.25, 0.5, 1.0])
    values = [99.0]
    rng = Xoshiro(42)
    reference = Xoshiro(42)
    draws = [rand(reference, domain.values) for _ in 1:32]
    expected = unique(filter(!=(0.25), draws))
    global_rng = copy(Random.default_rng())
    @test LS._continuous_neighbors!(values, domain, 0.25, rng) === values
    @test values == expected
    @test rand(rng, UInt64) == rand(reference, UInt64)
    @test rand(copy(Random.default_rng()), UInt64) == rand(global_rng, UInt64)
    @test isempty(LS._continuous_neighbors!(
        values, SampledTestDomain([0.25]), 0.25, Xoshiro(42)))
end

function options(; iteration = 80)
    return LS.Options(; process_threads_map = Dict(1 => 1), iteration, time_limit = 60.0,
        print_level = :silent, log_mode = :silent, log_to_file = false, progress_mode = :none,
        use_progress_meter = false)
end

@testset "Rational neighborhoods preserve bounds and exact assignment types" begin
    for T in (Int, BigInt)
        lo, hi = T(1) // T(3), T(2) // T(3)
        domain = LS.domain(IntervalSyntax.Interval{
            IntervalSyntax.Open, IntervalSyntax.Closed}(lo, hi))
        values = Rational{T}[]
        LS._check_proposal_domain(domain)
        @test LS._continuous_neighbors!(values, domain, hi, Xoshiro(29)) === values
        @test T(1) // T(2) in values
        @test all(x -> x isa Rational{T} && lo < x < hi, values)

        model = LS.model()
        LS.variable!(model, domain)
        LS.objective!(model, x -> -only(x))
        strategy = LS.MetaStrategy(model; neighborhood = LS.AssignmentNeighborhood(),
            depths = LS.DepthSchedule(0), variable_selection = LS.RemainingWorstSelector(),
            acceptance = LS.GreedyPlateauAcceptance(), tabu = LS.NoTabu())
        solver = LS.solver(
            model; options = options(), strategies = strategy, communication = Val(:local))
        LS.solve!(solver)
        @test LS.has_solution(solver)
        answer = only(LS.best_values(solver))
        @test answer isa Rational{T} && answer == hi
    end
    empty = LS.domain(IntervalSyntax.Interval{IntervalSyntax.Open, IntervalSyntax.Open}(
        Int8(1) // Int8(127), Int8(1) // Int8(126)))
    @test_throws ArgumentError LS._check_proposal_domain(empty)
end

function example(domain; explicit = false, satisfy = false)
    model = LS.model()
    LS.variable!(model, domain)
    if satisfy
        LS.constraint!(model, (x; X) -> max(0, abs(only(x) - TARGET) - 1e-9), [1])
    else
        LS.objective!(model, x -> abs(only(x) - TARGET))
    end
    if explicit
        strategy = LS.MetaStrategy(model; neighborhood = LS.AssignmentNeighborhood(),
            depths = LS.DepthSchedule(0), variable_selection = LS.RemainingWorstSelector(),
            acceptance = LS.GreedyPlateauAcceptance(), tabu = LS.NoTabu())
        return LS.solver(
            model; options = options(), strategies = strategy, communication = Val(:local))
    end
    return LS.solver(model; options = options(), communication = Val(:local))
end

@testset "Continuous neighborhoods and end-to-end solver" begin
    open_interval = IntervalSyntax.Interval{IntervalSyntax.Open, IntervalSyntax.Open}(
        0.0f0, 1.0f0)
    singleton = IntervalSyntax.Interval(3.0f0, 3.0f0)
    domain = LS.domain([open_interval, singleton])
    values = Float32[]
    LS._check_proposal_domain(domain)
    @test LS._continuous_neighbors!(values, domain, 0.25f0, Xoshiro(29)) === values
    @test nextfloat(0.0f0) in values && prevfloat(1.0f0) in values && 3.0f0 in values
    @test all(x -> x in domain && x != 0.25f0, values)
    @test length(values) == length(unique(values))
    reference = copy(values)
    @test LS._continuous_neighbors!(values, domain, 0.25f0, Xoshiro(29)) == reference
    empty_interval = IntervalSyntax.Interval{IntervalSyntax.Open, IntervalSyntax.Open}(
        1.0f0, nextfloat(1.0f0))
    @test_throws ArgumentError LS._check_proposal_domain(LS.domain(empty_interval))
    @test isempty(LS._continuous_neighbors!(
        values, LS.domain(singleton), 3.0f0, Xoshiro(29)))
    @test LS._draw_continuous_domain(Xoshiro(29), LS.domain(singleton)) === 3.0f0
    @test all(seed -> LS._draw_continuous_domain(Xoshiro(seed), domain) in domain, 1:32)

    real_domain = LS.domain(IntervalSyntax.Interval(0.0, 1.0))
    for explicit in (false, true), satisfy in (false, true)
        Random.seed!(29)
        solver = example(real_domain; explicit, satisfy)
        LS.solve!(solver)
        @test LS.has_solution(solver)
        @test abs(only(LS.best_values(solver)) - TARGET) <= 1e-9
    end

    quadratic = LS.model()
    foreach(
        _ -> LS.variable!(quadratic, LS.domain(IntervalSyntax.Interval(-2.0, 2.0))), 1:3)
    LS.objective!(quadratic, values -> sum(i * abs2(values[i]) for i in eachindex(values)))
    Random.seed!(31)
    solver = LS.solver(quadratic; options = options(), communication = Val(:local))
    LS.solve!(solver)
    @test LS.has_solution(solver) && LS.best_value(solver) <= 1e-14

    unit = LS.prepare_unit(example(real_domain); seed = 29, storage = :concrete,
        builder = LS.execution_builder(; mode = :typed))
    try
        first_run = LS.run_episode!(unit; iterations = 80)
        first_values = collect(LS.best_values(unit.solver))
        @test abs(only(first_values) - TARGET) <= 1e-9
        LS.reset_unit!(unit)
        second_run = LS.run_episode!(unit; iterations = 80)
        @test first_run == second_run
        @test first_values == collect(LS.best_values(unit.solver))
    finally
        LS.release_unit!(unit)
    end
end

@testset "Mixed integer and continuous variables" begin
    for explicit in (false, true), discrete_first in (false, true)
        model = LS.model()
        real = LS.domain(IntervalSyntax.Interval(0.0, 1.0))
        discrete = LS.domain(1:3)
        domains = discrete_first ? (discrete, real) : (real, discrete)
        foreach(domain -> LS.variable!(model, domain), domains)
        real_index, discrete_index = discrete_first ? (2, 1) : (1, 2)
        LS.objective!(model, x -> abs(x[real_index] - TARGET) + abs(x[discrete_index] - 2))
        search_options = options(; iteration = 200)
        Random.seed!(29)
        solver = if explicit
            strategy = LS.MetaStrategy(model; neighborhood = LS.AssignmentNeighborhood(),
                depths = LS.DepthSchedule(0), variable_selection = LS.RemainingWorstSelector(),
                acceptance = LS.GreedyPlateauAcceptance(), tabu = LS.NoTabu())
            LS.solver(model; options = search_options,
                strategies = strategy, communication = Val(:local))
        else
            LS.solver(model; options = search_options, communication = Val(:local))
        end
        LS.solve!(solver)
        @test LS.has_solution(solver)
        values = LS.best_values(solver)
        @test abs(values[real_index] - TARGET) <= 1e-9
        @test values[discrete_index] === 2
    end
end

@testset "BigFloat intervals retain precision during continuous search" begin
    lower, target, upper = setprecision(BigFloat, 512) do
        step = BigFloat(2)^(-400)
        return (1 + step, 1 + 3step / 2, 1 + 2step)
    end
    domain = LS.domain(IntervalSyntax.Interval(lower, upper))
    setprecision(BigFloat, 128) do
        rng = Xoshiro(29)
        initial = LS._draw_continuous_domain(rng, domain)
        @test lower < initial < upper
        @test precision(initial) == 512
        values = BigFloat[]
        @test LS._continuous_neighbors!(values, domain, lower, rng) === values
        @test target in values
        @test all(x -> x in domain && precision(x) == 512, values)
        @test length(values) <= LS._continuous_neighbor_capacity(domain)
        @test precision(BigFloat) == 128

        mixed_precision_lower = BigFloat(1; precision = 256)
        open_interval = IntervalSyntax.Interval{IntervalSyntax.Open, IntervalSyntax.Open}(
            mixed_precision_lower, upper)
        open_domain = LS.domain(open_interval)
        @test isnothing(LS._check_proposal_domain(open_domain))
        @test LS._draw_continuous_domain(Xoshiro(29), open_domain) in open_domain
        LS._continuous_neighbors!(values, open_domain, target, rng)
        @test !isempty(values) && all(x -> x in open_domain && precision(x) == 512, values)

        model = LS.model()
        LS.variable!(model, domain)
        LS.objective!(model, x -> abs(only(x) - target) / (upper - lower))
        strategy = LS.MetaStrategy(model; neighborhood = LS.AssignmentNeighborhood(),
            depths = LS.DepthSchedule(0), variable_selection = LS.RemainingWorstSelector(),
            acceptance = LS.GreedyPlateauAcceptance(), tabu = LS.NoTabu())
        solver = LS.solver(
            model; options = options(), strategies = strategy, communication = Val(:local))
        unit = LS.prepare_unit(solver; seed = 29, storage = :concrete,
            builder = LS.execution_builder(; mode = :typed))
        try
            LS.run_episode!(unit; iterations = 8)
            @test LS.has_solution(unit.solver)
            @test LS.best_value(unit.solver) == 0
            @test only(LS.best_values(unit.solver)) == target
            @test precision(only(LS.best_values(unit.solver))) == 512
            @test precision(BigFloat) == 128
        finally
            LS.release_unit!(unit)
        end
    end
end

function assignment_scan_allocations(context, variable)
    neighborhood = LS.AssignSwapNeighborhood()
    acceptance = LS.BestImprovingAcceptance()
    LS._assignment_move!(context, variable, neighborhood, acceptance)
    return @allocated LS._assignment_move!(context, variable, neighborhood, acceptance)
end

@testset "Mixed swaps preserve each domain's value type" begin
    model = LS.model()
    LS.variable!(model, LS.domain(IntervalSyntax.Interval(0.0, 3.0)))
    LS.variable!(model, LS.domain(1:3))
    LS.variable!(model, LS.domain(IntervalSyntax.Interval(0.0, 3.0)))
    LS.constraint!(model, (x; X) -> 0.0, [1, 2, 3])
    solver = LS.solver(model; options = options(), communication = Val(:local))
    unit = LS.prepare_unit(solver; seed = 29, storage = :concrete)
    try
        context = LS._search_context(solver)
        LS._value!(context.state, 1, 1.0)
        LS._value!(context.state, 2, 2)
        LS._value!(context.state, 3, 2.5)
        moves = LS.generate_moves(
            LS.AssignSwapNeighborhood(), LS.NeighborhoodRequest(context, 1, 1, Xoshiro(29)))
        @test only(moves) == LS.SwapMove(1, 3)
        @test isempty(LS._swap_neighbours(context, 2))
    finally
        LS.release_unit!(unit)
    end
end

@testset "Mixed assignment scans reuse their workspace" begin
    model = LS.model()
    LS.variable!(model, LS.domain(IntervalSyntax.Interval(0.0, 1.0)))
    LS.variable!(model, LS.domain(1:3))
    LS.objective!(model, x -> abs(x[1] - TARGET) + abs(x[2] - 2))
    solver = LS.solver(model; options = options(), communication = Val(:local))
    unit = LS.prepare_unit(solver; seed = 29, storage = :concrete)
    try
        context = LS._search_context(solver)
        for (variable, value_type) in ((1, Float64), (2, Int))
            request = LS.NeighborhoodRequest(context, variable, 0, Xoshiro(29))
            moves = LS.generate_moves(LS.AssignmentNeighborhood(), request)
            @test all(move -> move isa LS.AssignMove{value_type}, moves)
            @test assignment_scan_allocations(context, variable) == 0
        end
    finally
        LS.release_unit!(unit)
    end
end

struct DistanceTarget <: Function
    target::Float32
end

function (objective::DistanceTarget)(x)
    eltype(x) === Float32 || throw(ArgumentError("expected Float32 assignment storage"))
    return abs(only(x) - objective.target)
end

function retarget_model(lower, upper, target)
    model = LS.model()
    LS.variable!(model, LS.domain(IntervalSyntax.Interval(lower, upper)))
    LS.objective!(model, DistanceTarget(target))
    return LS.specialize(model)
end

@testset "Continuous retargeting preserves the prepared representation" begin
    model = retarget_model(0.0f0, 1.0f0, 0.25f0)
    solver = LS.solver(model; options = options(), communication = Val(:local))
    unit = LS.prepare_unit(solver; seed = 29, storage = :concrete)
    try
        LS.run_episode!(unit; iterations = 30)
        initial = only(LS.best_values(solver))
        @test initial isa Float32 && abs(initial - 0.25f0) <= 1e-5
        replacement = retarget_model(0.5f0, 2.0f0, 1.25f0)
        revision = LS.model_revision(solver.model)
        kernel, rng, state = unit.context.kernel, unit.rng, solver.state
        next_random = rand(copy(rng), UInt64)
        @test_throws ArgumentError LS.retarget_unit!(unit, replacement; values = [0.7])
        @test_throws ArgumentError LS.retarget_unit!(unit, replacement;
            values = [0.75], candidates = ([0.7],))
        @test LS.model_revision(solver.model) == revision
        @test only(LS.best_values(solver)) === initial
        @test LS.retarget_unit!(
            unit, replacement; values = [0.75], candidates = ([1.0],)) === unit
        @test LS.model_revision(solver.model) == revision + 1
        @test unit.context.kernel === kernel && unit.rng === rng && solver.state === state
        @test rand(copy(rng), UInt64) == next_random
        @test only(LS.best_values(solver)) === 1.0f0
        episode = LS.run_episode!(unit; iterations = 30)
        @test abs(only(LS.best_values(solver)) - 1.25f0) <= eps(Float32)
        LS.reset_unit!(unit)
        @test only(LS.best_values(solver)) === 1.0f0
        @test LS.run_episode!(unit; iterations = 30) == episode
    finally
        LS.release_unit!(unit)
    end
end

@testset "A mixed retarget normalizes values for their respective domains" begin
    function mixed_model(lower, upper)
        model = LS.model()
        LS.variable!(model, LS.domain(IntervalSyntax.Interval(lower, upper)))
        LS.variable!(model, LS.domain(1:3))
        LS.objective!(model, x -> abs(x[1] - 0.625) + abs(x[2] - 2))
        return LS.specialize(model)
    end
    solver = LS.solver(
        mixed_model(0.0, 1.0); options = options(), communication = Val(:local))
    unit = LS.prepare_unit(solver; seed = 29, storage = :concrete)
    try
        LS.retarget_unit!(unit, mixed_model(0.25, 1.0); values = [1, 2.0])
        @test LS.best_values(solver)[1] === 1.0
        @test LS.best_values(solver)[2] === 2
        @test LS.run_episode!(unit; iterations = 80).iterations == 80
        @test LS.best_values(solver)[1] === 0.625
        @test LS.best_values(solver)[2] === 2
    finally
        LS.release_unit!(unit)
    end
end

end
