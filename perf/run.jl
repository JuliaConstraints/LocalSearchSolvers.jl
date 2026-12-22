using PerfChecker

const SEARCH_OPERATIONS = ("solve", "reject", "cut")
const PENALTY_OPERATIONS = ("select", "save", "load", "prepare-native",
    "evaluate-full", "evaluate-incremental", "solve-default", "solve-library")

function catalog(operations)
    specs = PerfChecker.ScenarioSpec[]
    for name in operations
        if name in SEARCH_OPERATIONS
            push!(specs,
                PerfChecker.ScenarioSpec("search-$name";
                    source = joinpath(@__DIR__, "workloads.jl"), factory = "SearchWorkloads.make_case",
                    requirements = ["LocalSearchSolvers"], repeatable = true,
                    parameters = Dict("operation" => name),
                    collectors = [:benchmark, :chairmark, :profile_alloc]))
        elseif name in PENALTY_OPERATIONS
            push!(specs,
                PerfChecker.ScenarioSpec("penalty-$name";
                    source = joinpath(@__DIR__, "penalty_workloads.jl"),
                    factory = "PenaltyWorkloads.make_case",
                    requirements = ["LocalSearchSolvers", "Constraints"], repeatable = true,
                    parameters = Dict("operation" => name),
                    collectors = [:benchmark, :chairmark, :profile_alloc]))
        else
            error("Unknown operation $name")
        end
    end
    return PerfChecker.ScenarioCatalog(@__DIR__, specs)
end

if abspath(PROGRAM_FILE) == @__FILE__
    operations = isempty(ARGS) ? [SEARCH_OPERATIONS..., PENALTY_OPERATIONS...] : ARGS
    PerfChecker.foreach_scenario_run(catalog(operations);
        project = @__DIR__, reports = joinpath(@__DIR__, "reports")) do bundle
        println(bundle.manifest["qualification"])
        PerfChecker.bundle_passed(bundle) || error("Search scenario did not qualify")
    end
end
