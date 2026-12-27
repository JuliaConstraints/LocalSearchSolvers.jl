@testset "Aqua.jl" begin
    import Aqua
    import LocalSearchSolvers

    @testset "Fresh opt-in terminal dependency" begin
        source = joinpath(@__DIR__, "progress_loading.jl")
        project = dirname(Base.active_project())
        @test success(`$(Base.julia_cmd()) --startup-file=no --project=$project $source`)
    end

    Aqua.test_all(
        LocalSearchSolvers;
        # The fresh-process test above exercises this real dependency. Eager
        # loading would initialize Distributed for numerical-only applications.
        stale_deps = (ignore = [:ProgressMeter],)
    )
end
