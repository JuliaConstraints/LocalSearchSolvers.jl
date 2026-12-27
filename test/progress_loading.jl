# Aqua imports only the package in its stale-dependency subprocess. Exercise
# the intentionally lazy terminal API separately, without preloading its backend.
using Test
import LocalSearchSolvers as LS

const PROGRESS_METER_ID = Base.PkgId(
    Base.UUID("92933f4c-e287-5a05-a399-4b506db050ca"), "ProgressMeter")

@testset "ProgressMeter loads only for the real terminal tracker" begin
    @test !haskey(Base.loaded_modules, PROGRESS_METER_ID)
    dormant = LS.ProgressMeterTracker(; mode = LS.NONE)
    @test dormant.progress === nothing
    @test !haskey(Base.loaded_modules, PROGRESS_METER_ID)

    tracker = LS.ProgressMeterTracker(;
        mode = LS.ITERATION, total_iterations = 2, update_interval = Inf)
    @test haskey(Base.loaded_modules, PROGRESS_METER_ID)
    progress = tracker.progress
    @test parentmodule(typeof(progress)) === Base.loaded_modules[PROGRESS_METER_ID]

    LS.update_progress!(tracker; iteration = 1)
    @test tracker.current_iteration == 1
    @test LS.calculate_progress(tracker) == 0.5
    @test Base.invokelatest(getproperty, progress, :counter) == 1
    LS.finalize_progress!(tracker, LS.Logger())
    @test tracker.progress === progress
    @test Base.invokelatest(getproperty, progress, :counter) == 2
end
