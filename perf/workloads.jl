module SearchWorkloads

import LocalSearchSolvers as LS
using Random

function prepare_search()
    Random.seed!(42)
    model = LS.model()
    foreach(_ -> LS.variable!(model, LS.domain(1:4)), 1:4)
    # A strictly positive cost rules out early satisfaction.
    LS.constraint!(model, (x; X) -> 1.0, collect(1:4))
    options = LS.Options(iteration = 64, time_limit = Inf, print_level = :silent,
        log_mode = :silent, log_to_file = false, progress_mode = :none,
        process_threads_map = Dict(1 => 1))
    solver = LS.solver(model; options)
    for _ in 1:2
        verify_search(solver, search!(solver)) || error("Incomplete warm-up search")
    end
    return solver
end

function search!(solver)
    LS.solve!(solver)
    return (LS.iterations(solver), LS.status(solver))
end

function verify_search(solver, result)
    values = LS.best_values(solver)
    return result == (64, :iteration_limit) && !LS.has_solution(solver) &&
           LS.best_value(solver) == 1 && length(values) == 4 && all(x -> x in 1:4, values)
end

function prepare_rejection()
    workspace = LS.NeighborhoodWorkspace(Int, LS.model())
    source = collect(1:128)
    accepted = copy(source)
    accepted[1] = -1
    control = LS.SequenceEditMoveIterator(1, source, [accepted], 2, workspace)
    move, _ = iterate(control)
    LS.edit_distance(move) == 1 || error("Expected a single replacement")
    scan = LS.SequenceEditMoveIterator(1, source, [collect(129:256)], 2, workspace)
    verify_rejection(scan, iterate(scan)) || error("Unexpected in-radius move")
    return scan
end

function verify_rejection(scan, result)
    return isnothing(result) && length(scan.values) == 1 &&
           scan.old_value == 1:128 && only(scan.values) == 129:256 && scan.radius == 2
end

function prepare_cut()
    graph = rand(MersenneTwister(42), 128, 128)
    ranks = [fill(-1, 64); fill(1, 64); 0]
    crossing = sort(vec(graph[1:64, 65:128]))
    return (; graph, ranks, expected = sum(@view crossing[1:(end - 3)]))
end

cut(ctx) = LS.o_mincut(ctx.graph, ctx.ranks; interdiction = 3)
verify_cut(ctx, result) = result == ctx.expected

function make_case(params)
    params["operation"] == "cut" &&
        return (; prepare = prepare_cut, operation = cut, verify = verify_cut)
    operation = params["operation"]
    operation == "solve" &&
        return (; prepare = prepare_search, operation = search!, verify = verify_search)
    operation == "reject" && return (;
        prepare = prepare_rejection, operation = iterate, verify = verify_rejection)
    throw(ArgumentError("Unknown workload $operation"))
end

end
