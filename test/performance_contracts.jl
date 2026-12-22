module PerformanceContractTests
using Test
using Dictionaries
using Random
import LocalSearchSolvers as LS

function objective_allocations(context, move)
    LS._candidate_objective(context, move, 1)
    @allocated LS._candidate_objective(context, move, 1)
end

function proposal_allocations(context, strategy)
    LS._best_proposal!(context, 1, strategy)
    @allocated LS._best_proposal!(context, 1, strategy)
end

@testset "Mixed assignment/swap scans allocate per neighborhood, not per candidate" begin
    allocation_counts = Int[]
    for n in (4, 32, 106)
        model = LS.model()
        foreach(_ -> LS.variable!(model, LS.domain(0:n)), 1:n)
        LS.constraint!(model, (x; X) -> 1.0, 1:n)
        LS.objective!(model, sum)
        strategy = LS.MetaStrategy(
            model; acceptance = LS.GreedyPlateauAcceptance(guide_infeasible = false),
            tabu = LS.tabu(), restart = LS.restart(nothing, Val(:random); rp = 0.0))
        solver = LS.solver(model;
            strategies = strategy,
            options = LS.Options(
                dynamic = false, iteration = 1, print_level = :silent, log_mode = :silent,
                log_to_file = false, progress_mode = :none, process_threads_map = Dict(1 => 1)))
        LS._init!(solver)
        context = LS._search_context(solver)
        expected_values = Int[]
        expected_swaps = Int[]
        for depth in strategy.depths
            request = LS.NeighborhoodRequest(context, 1, depth, nothing)
            for move in LS.generate_moves(strategy.neighborhood, request)
                if move isa LS.AssignMove
                    push!(expected_values, move.value)
                else
                    push!(expected_swaps, move.second)
                end
            end
        end
        move, rank = LS._best_proposal!(context, 1, strategy)
        @test rank == (1.0, Inf)
        workspace = LS._neighborhood_workspace(context.state)
        @test workspace.best_values == expected_values
        @test workspace.best_swaps == expected_swaps
        @test move isa LS.AssignMove || move isa LS.SwapMove
        proposal_allocations(context, strategy)
        push!(allocation_counts, proposal_allocations(context, strategy))
        @test last(allocation_counts) <= 1024
    end
    @test maximum(allocation_counts) - minimum(allocation_counts) <= 128
end

@testset "Concrete model metadata and objective kernel" begin
    model = LS.model()
    @test @inferred(LS.sense(model)) == 1
    @test @inferred(LS._max_vars(model)) == 0
    foreach(_ -> LS.variable!(model, LS.domain(1:4)), 1:2)
    LS.objective!(model, sum)
    solver = LS.solver(model;
        options = LS.Options(iteration = 1, print_level = :silent,
            log_mode = :silent, progress_mode = :none, log_to_file = false,
            process_threads_map = Dict(1 => 1)))
    LS._init!(solver)
    context = LS._search_context(solver)
    for move in (LS.AssignMove(1, 4), LS.SwapMove(1, 2))
        expected = sum(LS.value_after(move, LS.get_values(solver), i) for i in 1:2)
        @test @inferred(LS._candidate_objective(context, move, 1)) == expected
        @test objective_allocations(context, move) == 0
        LS.sense!(context.model, Val(:max))
        @test @inferred(LS._candidate_objective(context, move, 1)) == -expected
        LS.sense!(context.model, Val(:min))
    end
    @test @inferred(LS.sense(context.model)) == 1
end

@testset "Integer universal restart preserves its sequence" begin
    @test [LS._universal_restart_length(n) for n in 1:15] ==
          [1, 1, 2, 1, 1, 2, 4, 1, 1, 2, 1, 1, 2, 4, 8]
    @test all(LS._universal_restart_length(n) == LS.oeis(n, :A182105)
    for n in 1:100_000)
    @test LS._universal_restart_length(typemax(Int)) == one(Int) << (8sizeof(Int) - 2)
    @test LS._universal_restart_length(typemax(Int) - 1) == one(Int) << (8sizeof(Int) - 3)
    @test_throws ArgumentError LS._universal_restart_length(0)
    @test_throws ArgumentError LS._universal_restart_length(-1)
    old = LS.RestartSequence(n -> LS.oeis(n, :A182105))
    new = LS.restart(nothing, Val(:universal))
    @test all(LS.check_restart!(old) == LS.check_restart!(new) for _ in 1:100_000)
    @test (old.index, old.current, old.last_restart) ==
          (new.index, new.current, new.last_restart)
    @test @inferred(LS._universal_restart_length(127)) == 64
end

@testset "Tabu decay visits every entry exactly once" begin
    for count in 1:20, expired in 1:count, compacted in (false, true)
        strategy = LS.tabu(4, 2)
        table = LS.tabu_list(strategy)
        compacted && filter!(_ -> false, table)
        for i in 1:count
            set!(table, i, i <= expired ? 1 : 3)
        end
        expected = Dict(k => v - 1 for (k, v) in pairs(table) if v != 1)
        LS.decay_tabu!(strategy)
        @test Dict(pairs(table)) == expected
    end
    generic = Dict(1 => 1, 2 => 3, 3 => 0)
    @test LS._decay_tabu_entries!(generic) === nothing
    @test generic == Dict(2 => 2, 3 => -1)
end

function retained_tabu_cycle!(strategy)
    LS.insert_tabu!(strategy, 1, :tabu)
    LS.insert_tabu!(strategy, 2, :pick)
    LS.decay_tabu!(strategy)
    LS.empty_tabu!(strategy)
    return nothing
end

@testset "Prepared tabu workspaces retain capacity and belong to each trajectory" begin
    for strategy in (LS.tabu(4), LS.tabu(4, 2), LS.EventTabu(4; selected_tenure = 2))
        LS._prepare_tabu_workspace!(strategy, 16)
        workspace = strategy.workspace
        entries = workspace.entries
        retained_tabu_cycle!(strategy)
        retained_tabu_cycle!(strategy)
        @test (@allocated retained_tabu_cycle!(strategy)) == 0
        @test workspace.used == 0 && isempty(LS.tabu_list(strategy))
        @test workspace.entries === entries && length(entries) == 16
        copied = deepcopy(strategy)
        @test copied.workspace !== workspace
        @test copied.workspace.entries !== entries
        @test length(copied.workspace.entries) == 16
        LS.insert_tabu!(copied, 3, :tabu)
        @test !(3 in keys(LS.tabu_list(strategy)))
        @test 3 in keys(LS.tabu_list(copied))
    end
end

@testset "Budget storage preserves integer and real limits" begin
    for limit in ((false, 12), (true, 12), (false, 12.5), (true, Inf))
        options = LS.Options(iteration = limit, print_level = :silent)
        @test LS.get_option(options, Val(:iteration)) === limit
        LS.set_option!(options, Val(:iteration), limit)
        @test LS.get_option(options, Val(:iteration)) === limit
    end
end

function matrix_distance(a, b)
    matrix = zeros(Int, length(a) + 1, length(b) + 1)
    matrix[:, 1] = 0:length(a)
    matrix[1, :] = 0:length(b)
    for i in 1:length(a), j in 1:length(b)
        matrix[i + 1, j + 1] = min(
            matrix[i, j + 1] + 1, matrix[i + 1, j] + 1, matrix[i, j] + (a[i] != b[j]))
    end
    matrix[end, end]
end

@testset "Owned edit-distance buffers and cut reduction" begin
    rng = MersenneTwister(93)
    workspace = LS.NeighborhoodWorkspace(Int, LS.model())
    model = LS.model()
    left = fill(1, 128)
    right = fill(2, 128)
    LS.variable!(model, LS.ConstraintDomains.sequence_domain([left, right]))
    reserved = LS.NeighborhoodWorkspace(Vector{Int}, model)
    LS._sequence_edit_distance!(reserved, [1], [2])
    @test (@allocated LS._sequence_edit_distance!(reserved, left, right)) == 0
    @test LS._sequence_edit_distance!(reserved, left, right) == 128
    for n in (0, 1, 2, 7, 16, 32), m in (0, 1, 2, 7, 16, 32)
        a = rand(rng, 1:4, n)
        b = rand(rng, 1:4, m)
        @test LS._sequence_edit_distance!(workspace, a, b) == matrix_distance(a, b)
    end
    for n in (2, 4, 8), seed in 1:4
        graph = randn(rng, n, n)
        values = [fill(-1, n ÷ 2); fill(1, n ÷ 2); 0]
        capacities = sort!([graph[i, j] for i in 1:n
                            for j in 1:n if values[i] < 0 < values[j]])
        for k in (0, 1, length(capacities))
            # Vector and view reductions may group finite Float64 additions
            # differently. Preserve exact tests for NaN/Inf/signed zero below.
            @test isapprox(
                LS.o_mincut(graph, values; interdiction = k), sum(capacities[1:(end - k)]);
                rtol = 8eps(Float64), atol = 8eps(Float64) * sum(abs, capacities))
        end
    end
    for value in (NaN, Inf, -Inf, -0.0)
        @test isequal(LS.o_mincut(fill(value, 2, 2), [-1, 1, 0]), sum([value]))
    end
end

@testset "Repeated cut evaluations" begin
    function exercise(n)
        rng = MersenneTwister(n)
        graph = randn(rng, n, n)
        ranks = [fill(-1, n ÷ 2); fill(1, n ÷ 2); 0]
        for _ in 1:4
            shuffle!(rng, view(ranks, 1:n))
            capacities = sort!([graph[i, j] for i in 1:n
                                for j in 1:n if ranks[i] < 0 < ranks[j]])
            for k in (0, 1, 5, length(capacities))
                expected = sum(@view capacities[1:(end - k)])
                @test isequal(LS.o_mincut(graph, ranks; interdiction = k), expected)
                @test (@allocated LS.o_mincut(graph, ranks; interdiction = k)) == 0
            end
        end
    end
    for n in (16, 62, 64, 128)
        exercise(n)
    end
    buffers = LS._CutBuffers(Float64[], Float64[], Int[])
    for specials in ((-Inf, -0.0, 0.0, Inf), (NaN, -Inf, Inf, 0.0))
        append!(empty!(buffers.capacity), repeat(collect(specials), 512))
        expected = sort(buffers.capacity)
        @test isequal(LS._sort_cut!(buffers), expected)
    end
end

struct OwnerSelector <: LS.AbstractVariableSelector
    owner::Base.RefValue{Any}
end
LS.select_target(selector::OwnerSelector, solver) = (selector.owner[] = solver; 1)
@testset "Custom selectors retain the solver owner" begin
    owner = Ref{Any}(nothing)
    selector = OwnerSelector(owner)
    model = LS.model()
    LS.variable!(model, LS.domain(1:2))
    s = LS.solver(model;
        options = LS.Options(
            print_level = :silent, log_mode = :silent, progress_mode = :none))
    @test LS._select_target(selector, s, nothing, nothing) == 1
    @test owner[] === s
end
@testset "Dense selector preserves exclusions, ties and RNG" begin
    for n in (1, 2, 16, 48), seed in 1:20
        model = LS.model()
        foreach(_ -> LS.variable!(model, LS.domain(0:1)), 1:n)
        LS.constraint!(model, (x; X) -> max(0, n ÷ 2 - sum(x)), 1:n)
        solver = LS.solver(model;
            options = LS.Options(
                iteration = 1, print_level = :silent, log_mode = :silent,
                log_to_file = false, progress_mode = :none, process_threads_map = Dict(1 => 1)))
        LS._init!(solver)
        costs = LS._vars_costs(solver.state)
        excluded = LS.tabu_list(solver.strategies)
        rng = Random.MersenneTwister(seed)
        for i in 1:n
            costs[i] = rand(rng, [-Inf, 0.0, 1.0, 2.0, NaN])
        end
        costs[n] = 2.0
        for i in 1:n
            (seed % 3 == 0 || rand(rng, Bool)) && Dictionaries.set!(excluded, i, 2)
        end
        Dictionaries.set!(excluded, n + 7, 2)
        Dictionaries.set!(excluded, -1, 2)
        solver.state.neighborhood.variable_generation = seed % 2 == 0 ? typemax(UInt32) :
                                                        UInt32(17)
        Random.seed!(seed)
        expected = LS._find_rand_argmax!(Int[], costs, excluded;
            fallback_on_all_excluded = true)
        expected_rng = rand(UInt64)
        Random.seed!(seed)
        @test LS._worst_target(solver.state, solver.strategies) == expected
        @test rand(UInt64) == expected_rng
        @test Set(LS._neighbours(LS._search_context(solver), 1, 1)) == Set(2:n)
    end
end

include(joinpath(@__DIR__, "..", "perf", "workloads.jl"))

function search_bytes(solver, limit)
    LS.set_option!(solver.options, Val(:iteration), (false, limit))
    LS.solve!(solver)
    bytes = typemax(Int)
    for _ in 1:3
        bytes = min(bytes, @allocated LS.solve!(solver))
        @test LS.iterations(solver) == limit
        @test LS.status(solver) == :iteration_limit
        @test solver.progress_tracker.current_iteration == limit
    end
    return bytes
end

@testset "Tracking long searches has bounded allocation cost" begin
    solver = SearchWorkloads.prepare_search()
    # Crossing 512 exposes boxed Int counters hidden by the small integer cache.
    short = search_bytes(solver, 64)
    long = search_bytes(solver, 4096)
    @test long <= short + 256
end

include(joinpath(@__DIR__, "..", "perf", "penalty_workloads.jl"))

function penalty_operation_bytes(case, state)
    for _ in 1:3
        case.verify(state, case.operation(state)) ||
            error("Invalid penalty workload result")
    end
    GC.gc()
    return minimum(@allocated case.operation(state) for _ in 1:5)
end

@testset "Penalty evaluation budgets hold after warm-up" begin
    full = PenaltyWorkloads.make_case(Dict("operation" => "evaluate-full"))
    full_state = full.prepare()
    @test full.verify(full_state, full.operation(full_state))
    @test penalty_operation_bytes(full, full_state) <= 128
    incremental = PenaltyWorkloads.make_case(Dict("operation" => "evaluate-incremental"))
    incremental_state = incremental.prepare()
    @test incremental.verify(incremental_state, incremental.operation(incremental_state))
    @test penalty_operation_bytes(incremental, incremental_state) == 0
end

end
