module LocalSearchSolvers

# Implemented by the optional MetaStrategist extension.
"""
Return the CBLS component catalog and default compatibility profile supplied by the optional MetaStrategist extension. Load MetaStrategist to obtain an implementation.
"""
function strategy_catalog end
"""
Materialize a MetaStrategist component IR into a six-component MetaStrategy. Implemented only when the optional MetaStrategist extension is loaded.
"""
function materialize_strategy end
"""
Create a MetaStrategist preparation builder for static CBLS iteration, optionally with telemetry/cost policy or a separately resolved IR. Requires the optional extension; validates modes, positive buffer capacity and declared iteration inputs/outputs.
"""
function execution_builder end
"""
Drain preparation decisions and telemetry from stopped builder/solver trajectories. Requires the optional MetaStrategist extension; do not drain while a trajectory owns its event buffer.
"""
function take_strategy_events! end
"""
Claim an idle single-process, single-thread static solver as an owned prepared unit with a private RNG and baseline snapshot. Implemented by the MetaStrategist extension; release the unit before ordinary solver ownership.

`storage=:dynamic` retains replaceable context/snapshot storage. `storage=:concrete`
binds their actual types, plus the builder and borrowed-object tuple, for a fixed
prepared execution layout. Use `reprepare_unit` to construct a replacement when
changing a concrete unit's model, strategy, domains, constraints or objectives;
admit it explicitly and release the previous unit after successful preparation.
Fixed-layout data-only changes can instead use `retarget_unit!` to preserve the
same trajectory, strategy, kernel and RNG.
"""
function prepare_unit end
"Return :dynamic or :concrete for the owned unit's context and snapshot storage contract."
function unit_storage end
"Prepare a new independent owned unit from an idle unit's configuration, leaving the old unit intact."
function reprepare_unit end
"Retarget an idle fixed-layout, nonincremental unit's data without replacing its solver, strategy, kernel, state or RNG."
function retarget_unit! end
"Capture the actual initialized execution types for an explicit strictly typed builder; call during cold preparation."
function execution_layout end
"Return the prepared owner field layout, or nothing for a historical dynamic builder."
function solver_layout end
"""
Run an owned prepared unit for a nonnegative iteration budget, stopping at
cancellation, an optional episode deadline or a satisfaction solution.
Return completed iterations, found and interrupted. Reject concurrent or
released units.
"""
function run_episode! end

"""
    EpisodeDeadline(started::UInt64, seconds::Float64)

Cooperative time budget relative to a `time_ns()` reading. A prepared episode
checks it between iterations. An iteration already under way runs to completion.
"""
struct EpisodeDeadline
    started::UInt64
    seconds::Float64

    function EpisodeDeadline(started::UInt64, seconds::Float64)
        seconds >= 0 || throw(ArgumentError("episode deadline must be nonnegative"))
        return new(started, seconds)
    end
end
"""
Restore an idle prepared unit to its baseline assignment, caches, strategy graph and RNG state. Model revision and execution identity must still match.
"""
function reset_unit! end
"""
Reinitialize an idle prepared unit with a supplied model, strategy, builder and RNG seed, then replace its baseline snapshot. Active model leases or released units are rejected.
Concrete storage requires explicit replacement through `reprepare_unit` instead;
it is rejected before modifying the existing unit.
"""
function reconfigure_unit! end
"""
Return a local owned prepared-unit snapshot preserving graph aliases and RNG state. The model remains an identity reference; snapshots are not portable serialization artifacts.
"""
function snapshot_unit end
"""
Restore an idle unit from a compatible local snapshot, validating schema, identical model/revision, semantic execution key, mode and template identity. Relink the restored phase graph to the current solver.
"""
function restore_unit! end
"""
Return the unit's latest preparation receipt, which describes its component/execution plan, source provenance and local resources.
"""
function unit_receipt end
"""
Request cancellation at the next prepared iteration boundary. This does not join the running task; wait for that task before editing/restoring/releasing the unit.
"""
function suspend! end
"""
Clear an idle unit's cancellation flag after checking bindings and model revision. Returns the unit without starting an episode.
"""
function resume_unit! end
"""
Release idle prepared ownership and mark the unit unusable. Return the underlying solver for ordinary solving or future preparation.
"""
function release_unit! end
export resume_unit!, release_unit!
"""
Describe stable strategy configuration for provenance, excluding mutable runtime counters and tables. The optional MetaStrategist extension supports custom overloads for otherwise opaque configuration.
"""
function strategy_descriptor end
export strategy_descriptor
export prepare_unit,
       run_episode!, reset_unit!, reconfigure_unit!, snapshot_unit, restore_unit!,
       unit_receipt, suspend!, model_revision
export unit_storage, reprepare_unit, retarget_unit!
export execution_layout
export strategy_catalog, materialize_strategy, execution_builder, take_strategy_events!

using Base.Threads
using CompositionalNetworks
using ConstraintDomains
using Constraints
using Dates
using Dictionaries
using JSON
using Lazy
using Logging
using Printf
using Random
using TestItems

# Exports internal
export constraint!, variable!, objective!, add!, add_var_to_cons!, add_value!
export delete_value!, delete_var_from_cons!, domain, variable, constraint, objective
export length_var, length_cons, constriction, draw, describe, get_variable
export get_variables, get_constraint, get_constraints, get_objective, get_objectives
export get_cons_from_var, get_vars_from_cons, get_domain, get_name, solution

# export for CBLS.jl
export _set_domain!, is_sat, max_domains_size, get_value, update_domain!, has_solution
export set_option!, get_option, sense, sense!

# Exports Model
export model

# Exports typed move and neighborhood protocols
export AbstractMove, AssignMove, SequenceEditMove, SetEditMove, SwapMove
export AbstractAcceptanceStrategy, AbstractVariableSelector
export AbstractMetaVariable, AbstractMetaVariableResolver, AbstractNeighborhoodGenerator
export AssignSwapNeighborhood, BestImprovingAcceptance, DepthSchedule, MetaMove,
       MetaStrategy
export RestartPolicy, restart_policy
export NativeDecisionNeighborhood
export MetaVariable, MetaVariableRequest, NeighborhoodRequest, WorstVariableSelector
export affected_variables, generate_moves, generate_moves!, meta_variable, meta_variable_id,
       move_depth
export candidate_relation,
       compatibility_depths, resolve_meta_variable, scope,
       select_target,
       value_after, edit_distance, edit_kind

# Exports penalty/predicate/objective functions
export o_dist_extrema, o_mincut

# Exports Solver
export solver, solve!, specialize, specialize!, Options, get_values, best_values
export best_value, iterations, time_info, status

# Exports Logger
export LogLevel, ProgressMode, ProgressTracker, ProgressMeterTracker, LoggerConfig
export configure_logger, log_error, log_warn, log_info, log_debug
export update_progress!, reset_progress!, enable_progress!, set_progress_mode!
export display_progress!, finalize_progress!, format_progress_bar
export default_log_file_path
export @ls_debug, @ls_info, @ls_warn, @ls_error
export LSLoggerAdapter, convert_log_level, convert_to_logging_level

# Include utils and interfaces
include("utils.jl")
include("logger_interface.jl")
include("diagnostics.jl")

# Include options first since it's used by logger
include("options.jl")

# Include logger files to make macros available
include("logger/types.jl")
include("logger/config.jl")
include("logger/progress.jl")
include("logger/display.jl")
include("logger/distributed.jl")
include("logger/progress_meter.jl")
include("logger/logging_adapter.jl")
include("logger/macros.jl")
include("logger/logger.jl")

# Include model related files
include("variable.jl")
include("constraint.jl")
include("objective.jl")
include("strategies/move.jl") # move types are used by compiled model evaluation
include("strategies/meta_variable.jl")
include("model.jl")
include("penalty_selection.jl")

# Include solver state and pool of configurations related files
include("configuration.jl")
include("pool.jl")
include("fluct.jl")
include("state.jl")

# Include strategies
include("strategies/neighbor.jl")
include("strategies/compound.jl")
include("strategies/acceptance.jl")
include("strategies/objective.jl")
include("strategies/parallel.jl")
include("strategies/perturbation.jl")
include("strategies/portfolio.jl")
include("strategies/tabu.jl") # precede restart.jl
include("strategies/restart.jl")
include("strategies/selection.jl")
include("strategies/solution.jl")
include("strategies/termination.jl")
include("strategy.jl") # meta strategy methods and structures

# Include solvers
include("time_stamps.jl")
include("solver.jl")
include("strategies/proposals.jl")
include("solvers/sub.jl")
include("solvers/meta.jl")
include("distributed_support.jl")
include("solvers/main.jl")

# Include usual objectives
include("objectives/extrema.jl")
include("objectives/cut.jl")

end
