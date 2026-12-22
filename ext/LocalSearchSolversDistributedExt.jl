module LocalSearchSolversDistributedExt
using Distributed
using Base.Threads: Atomic, atomic_or!, @atomic
import LocalSearchSolvers as LS
using LocalSearchSolvers: MetaSolver, _Model, Options, Pool, State, MetaStrategy,
                          _SubSolver,
                          AbstractProgressTracker, AbstractLogger, state, set_option!, pool,
                          solve!, get_option, log_info, has_solution,
                          create_progress_tracker_from_options, create_logger_from_options,
                          send_progress_update, @ls_diagnostic,
                          _within_budget, _pool_snapshot, _strategy_run_records
import LocalSearchSolvers: solver, _init!, iterations, _iterations!, stop_while_loop,
                           _make_remote_solver, _run_remote_solver, remote_stop!

function LS._distributed_channels(options)
    (
        RemoteChannel(() -> Channel{Nothing}(length(workers()))),
        RemoteChannel(() -> Channel{Pool}(length(workers()))), RemoteChannel(() -> Channel{Nothing}(1)))
end
LS._remote_storage(::Val{:distributed}) = (Dict{Int, Future}(), Dict{Int, Future}())
LS._remote_stop_channel() = RemoteChannel(() -> Channel{Nothing}(1))
LS._remote_worker_ids() = workers()
function LS._remote_call(function_, worker, arguments...)
    remotecall(function_, worker, arguments...)
end
function LS._remote_call_fetch(function_, worker, arguments...)
    remotecall_fetch(function_, worker, arguments...)
end
LS._remote_do(function_, worker, arguments...) = remote_do(function_, worker, arguments...)
current_worker_id() = myid()

include("distributed_solver.jl")
end
