module PenaltyWorkloads

import LocalSearchSolvers as LS
using Random

import Constraints as C
const ARITY = 4

choose_boolean(context, candidates) = :boolean

function penalty_library()
    library = C.PenaltyLibrary()
    C.register_penalty!(library,
        C.penalty_profile(:all_different, :boolean); arity = ARITY)
    C.register_penalty!(library,
        C.penalty_profile(:all_different, :repair); arity = ARITY, preferred = true)
    return library
end

function library_ok(library)
    preferred = C.select_penalty(library, :all_different; arity = ARITY)
    boolean = C.select_penalty(library, :all_different; arity = ARITY, name = :boolean)
    return !isnothing(preferred) && !isnothing(boolean) &&
           preferred.candidate.name === :repair && boolean.candidate.name === :boolean &&
           C.penalty_f(preferred.evaluator)([1, 1, 2, 3]) == 1.0 &&
           C.penalty_f(preferred.evaluator)([1, 1, 1, 1]) == 3.0 &&
           C.penalty_f(preferred.evaluator)([1, 2, 3, 4]) == 0.0
end

function select_operation(state)
    preferred = C.select_penalty(state.library, :all_different; arity = ARITY)
    policy = C.select_penalty(state.library, :all_different;
        arity = ARITY, policy = choose_boolean)
    return (; preferred, policy)
end

function verify_select(state, result)
    return !isnothing(result.preferred) && !isnothing(result.policy) &&
           result.preferred.candidate.name === :repair &&
           result.policy.candidate.name === :boolean && library_ok(state.library)
end

function prepare_select()
    state = (; library = penalty_library())
    verify_select(state, select_operation(state)) || error("Invalid selection warm-up")
    return state
end

function penalty_file_state()
    library = penalty_library()
    directory = mktempdir()
    return (; directory, path = joinpath(directory, "penalties.toml"), library)
end

function cleanup_penalty_file(state)
    rm(state.directory; recursive = true, force = true)
    return nothing
end

function prepare_save()
    state = penalty_file_state()
    try
        library_ok(state.library) || error("Invalid library before save")
        return state
    catch
        cleanup_penalty_file(state)
        rethrow()
    end
end

save_operation(state) = C.save_penalties(state.path, state.library)

function verify_save(state, result)
    return result == state.path && isfile(state.path) &&
           library_ok(C.load_penalties(state.path))
end

function prepare_load()
    state = penalty_file_state()
    try
        C.save_penalties(state.path, state.library)
        library_ok(C.load_penalties(state.path)) || error("Invalid library before load")
        return state
    catch
        cleanup_penalty_file(state)
        rethrow()
    end
end

load_operation(state) = C.load_penalties(state.path)

verify_load(state, loaded) = library_ok(state.library) && library_ok(loaded)

function native_model(library)
    model = LS.model(penalties = library)
    foreach(_ -> LS.variable!(model, LS.domain(1:ARITY)), 1:ARITY)
    LS.constraint!(model, :all_different, collect(1:ARITY))
    return model
end

function verify_native(state, model)
    return length(LS.get_variables(model)) == ARITY &&
           length(LS.get_constraints(model)) == 1 &&
           LS.compute_costs(model, [1, 2, 3, 4], nothing) == 0.0 &&
           LS.compute_costs(model, [1, 1, 2, 3], nothing) == 1.0 &&
           LS.compute_costs(model, [1, 1, 1, 1], nothing) == 3.0
end

native_operation(state) = native_model(state.library)

function prepare_native()
    state = (; library = penalty_library())
    verify_native(state, native_operation(state)) || error("Invalid native warm-up")
    return state
end

full_operation(state) = LS.compute_costs(state.model, state.values, nothing)

function verify_full(state, result)
    return result == state.expected &&
           LS.compute_costs(state.model, state.values, nothing) == state.expected &&
           LS.compute_costs(state.model, [1, 2, 3, 4], nothing) == 0.0
end

function prepare_full()
    state = (; model = native_model(penalty_library()),
        values = [1, 1, 2, 3], expected = 1.0)
    verify_full(state, full_operation(state)) || error("Invalid full evaluation warm-up")
    return state
end

function incremental_operation(state)
    candidate = C.candidate_value(state.invariant, state.change)
    committed = C.commit_changes!(state.invariant, state.change)
    restored = C.rollback_changes!(state.invariant, state.change)
    return (; candidate, committed, restored)
end

function verify_incremental(state, result)
    return result == (candidate = 2.0, committed = 2.0, restored = 1.0) &&
           C.invariant_value(state.invariant) == 1.0 &&
           LS.compute_costs(state.model, state.values, nothing) == 1.0
end

function prepare_incremental()
    model = native_model(penalty_library())
    values = [1, 1, 2, 3]
    invariant = C.initialize_invariant(LS.get_constraint(model, 1).f, values)
    state = (; model, values, invariant, change = C.InvariantChange(3, 2, 1))
    verify_incremental(state, incremental_operation(state)) ||
        error("Invalid incremental warm-up")
    return state
end

function penalty_solver(library)
    model = native_model(library)
    options = LS.Options(iteration = 32, time_limit = Inf, print_level = :silent,
        log_mode = :silent, log_to_file = false, progress_mode = :none,
        process_threads_map = Dict(1 => 1))
    solver = LS.solver(model; options, communication = Val(:local))
    return (; model, solver)
end

function solve_operation(state)
    LS.solve!(state.solver)
    return (LS.iterations(state.solver), LS.status(state.solver))
end

function verify_solve(state, result)
    values = collect(LS.best_values(state.solver))
    return result == (LS.iterations(state.solver), :solution_limit) &&
           LS.has_solution(state.solver) && length(values) == ARITY &&
           allunique(values) && all(x -> x in 1:ARITY, values) &&
           LS.compute_costs(state.model, values, nothing) == 0.0
end

function prepare_solve(library)
    Random.seed!(42)
    state = penalty_solver(library)
    for _ in 1:2
        verify_solve(state, solve_operation(state)) || error("Invalid solve warm-up")
    end
    return state
end

prepare_solve_default() = prepare_solve(nothing)
prepare_solve_library() = prepare_solve(penalty_library())

function make_case(params)
    operation = params["operation"]
    operation == "select" && return (; prepare = prepare_select,
        operation = select_operation, verify = verify_select)
    operation == "save" && return (; prepare = prepare_save,
        operation = save_operation, verify = verify_save, cleanup = cleanup_penalty_file)
    operation == "load" && return (; prepare = prepare_load,
        operation = load_operation, verify = verify_load, cleanup = cleanup_penalty_file)
    operation == "prepare-native" && return (; prepare = prepare_native,
        operation = native_operation, verify = verify_native)
    operation == "evaluate-full" && return (; prepare = prepare_full,
        operation = full_operation, verify = verify_full)
    operation == "evaluate-incremental" && return (; prepare = prepare_incremental,
        operation = incremental_operation, verify = verify_incremental)
    operation == "solve-default" && return (; prepare = prepare_solve_default,
        operation = solve_operation, verify = verify_solve)
    operation == "solve-library" && return (; prepare = prepare_solve_library,
        operation = solve_operation, verify = verify_solve)
    throw(ArgumentError("Unknown penalty workload $operation"))
end

end
