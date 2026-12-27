using Test
@testset "Fresh local/distributed backend integration" begin
    source = joinpath(@__DIR__, "distributed_loading.jl")
    project = dirname(Base.active_project())
    @test success(`$(Base.julia_cmd()) --startup-file=no --threads=auto --project=$project $source`)
end
using Distributed

import ConstraintDomains
import CompositionalNetworks
@everywhere using Constraints
using Dictionaries
@everywhere using LocalSearchSolvers
using Test
using TestItemRunner
using TestItems

const LS = LocalSearchSolvers

@testset "LocalSearchSolvers.jl" begin
    include("local_communication.jl")
    include("xcsp3_native.jl")
    include("xcsp3_real.jl")
    include("concrete_units.jl")
    include("persistent_retarget.jl")
    include("typed_options.jl")
    include("diagnostics.jl")
    include("solution_regressions.jl")
    include("pool_concurrency.jl")
    include("performance_contracts.jl")
    include("proposal_strategies.jl")
    include("continuous_domains.jl")
    include("Aqua.jl")
    include("TestItemRunner.jl")
    include("internal.jl")
    include("raw_solver.jl")
end
