# Run in a fresh Julia process: importing Distributed first would hide the
# regression where merely constructing a local solver starts its background task.
using Test, LocalSearchSolvers, Random
const LS = LocalSearchSolvers
const DISTRIBUTED_ID = Base.PkgId(
    Base.UUID("8ba89e20-285c-5b6f-9357-94700520ee1b"), "Distributed")

function loading_fixture()
    model = LS.model()
    foreach(_ -> LS.variable!(model, LS.domain(1:4)), 1:2)
    penalty = LS.Constraints.bind_penalty(
        LS.Constraints.fastest_icn_penalty_f(:sum); op = (<=), val = 8)
    LS.constraint!(model, penalty, 1:2)
    LS.objective!(model, sum)
    return model
end
function loading_options(processes)
    return LS.Options(;
        dynamic = false, process_threads_map = processes, print_level = :silent,
        log_mode = :silent, log_to_file = false, use_progress_meter = false,
        iteration = (true, 64), time_limit = (true, 60.0), solutions = 16)
end

@testset "Local construction and real threaded solve never load Distributed" begin
    @test !haskey(Base.loaded_modules, DISTRIBUTED_ID)
    Random.seed!(42)
    solver = LS.solver(loading_fixture(); options = loading_options(Dict(1 => 2)),
        communication = Val(:local))
    LS.solve!(solver)
    @test LS.has_solution(solver) && LS.iterations(solver) == 64
    @test only(solver.subs).iterations == 64
    @test solver.remotes isa Dict{Int, Nothing}
    @test !haskey(Base.loaded_modules, DISTRIBUTED_ID)
end

@testset "Historical default activates the real Distributed extension" begin
    function construct_and_solve()
        solver = LS.solver(loading_fixture(); options = loading_options(Dict(1 => 1)))
        LS.solve!(solver)
        return solver
    end
    @test !haskey(Base.loaded_modules, DISTRIBUTED_ID)
    solver = construct_and_solve()
    @test haskey(Base.loaded_modules, DISTRIBUTED_ID)
    @test Base.get_extension(LS, :LocalSearchSolversDistributedExt) !== nothing
    @test LS.communication_mode(solver) == Val(:distributed)
    @test LS.has_solution(solver) && LS.iterations(solver) == 64
end

using Distributed
@testset "Real remote ownership and result transport remain available" begin
    project = dirname(Base.active_project())
    workers = addprocs(1;
        exeflags = `--startup-file=no --threads=auto --compiled-modules=no --project=$project`)
    try
        worker = only(workers)
        Distributed.remotecall_eval(Main, workers, :(using LocalSearchSolvers))
        solver = LS.solver(
            loading_fixture(); options = loading_options(Dict(1 => 1, worker => 1)))
        LS.solve!(solver)
        @test LS.has_solution(solver) && LS.iterations(solver) == 64
        @test haskey(solver.remote_results, worker)
        @test solver.remote_results[worker].iterations == 64
        @test all(isready, values(solver.remote_runs))
    finally
        rmprocs(workers)
    end
end
