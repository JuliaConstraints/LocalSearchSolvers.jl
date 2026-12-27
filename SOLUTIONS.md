# Solution and parallel execution contracts

The pool owns snapshots of admitted assignments. Feasibility takes precedence over
score: an infeasible assignment cannot displace a feasible one. Among feasible
assignments, scores are normalized for minimization (`sense * objective`). Among
infeasible assignments, the score is the constraint violation. These quantities are
never ranked against each other numerically.

`solutions=k` retains up to `k` distinct feasible assignments, sorted by normalized
objective (equal scores have no additional quality ranking). Until the first feasible assignment, it
retains the best approximation. `solution(s)` and `best_values(s)` return the retained
assignment, which can differ from the final search state. Treat returned dictionaries
as read-only; use `deepcopy` before modifying them. `has_solution` certifies the model's
constraint penalties, not an external semantic oracle or global optimality. An infinite
objective can remain if no finite feasible candidate has been found.

Calling `solve!` again starts a fresh pool and recreates subsolvers. It does not resume
a paused run or archive the previous pool. Copy results before starting another solve.
Changing options or mutating the model during a solve is unsupported.

`process_threads_map=Dict(1=>2, worker=>1)` runs two local trajectories and one on that
worker. Only explicitly configured remote workers are used; requested threads are
capped by the worker's available Julia threads. The main process always owns a local
trajectory. Existing iteration/time options retain their absolute or solution-
conditional meanings. In fixed-iteration optimization, **each trajectory** consumes
its own budget, so total work increases with the number of trajectories.

Local writers use a lock and newly owned pools. Publication uses an atomic release
store, and readers acquire one snapshot without locking. Final local pools are merged
after the thread barrier. Remote execution uses completion futures, and `solve!`
waits for every dispatched computation before returning, merging all successful
results. A worker exception is propagated after cancellation and cleanup. External
cancellation is cooperative, observed between solver steps; it cannot interrupt a
blocking user callback. Stopping satisfaction after collecting `k` solutions can
also stop other trajectories early. Threaded/distributed arrival order does not
guarantee the same search trajectory or tie winner across repeated runs.

CPU allocation belongs to the launcher: count all processes, solver threads, GC
threads and numerical library threads. See `DIAGNOSTICS.md` for opt-in event timing
and score auditing, which are disabled for performance measurements.
