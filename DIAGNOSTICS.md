# Opt-in search diagnostics

Configure diagnostics before constructing the solver. They are independent of console
verbosity and the existing text logger.

For live output through standard Julia Logging, use `DiagnosticLog(level=:debug,
emit=true)` and run `solve!` under `with_logger(ConsoleLogger(stderr, Logging.Debug))`.
Summary events use `@info`, steps use `@debug`, detected audit inconsistencies use
`@error`, and failed diagnostic callbacks use `@warn`. Per-candidate output uses
`@debug` with group `:cbls_trace`; select `level=:trace` or `:audit` on `DiagnosticLog`
to enable it. This avoids changing Julia's global logging threshold. With `emit=false` (default), only
the structured buffer is populated. Julia's normal logger filters still apply.

```julia
using LocalSearchSolvers, Logging

events = DiagnosticLog(level=:debug, max_events=5000, emit=true)
options = Options(
    iteration=(false,16), time_limit=(false,5.0),
    process_threads_map=Dict(1=>1),
    print_level=:silent, log_mode=:silent, log_to_file=false,
    progress_mode=:none, use_progress_meter=false,
    diagnostics=events,
)
m = model()
variable!(m, domain(0:1))
constraint!(m, (x; X) -> 1.0 - x[1], [1])
s = solver(m; options)
with_logger(ConsoleLogger(stderr, Logging.Debug)) do
    solve!(s)
end
write_diagnostics(events, "results/cbls.json")
```

| Setting | Recorded information |
|---|---|
| `diagnostics=nothing` (default) | No event payload evaluation, event allocation or diagnostic clock reads. |
| `:summary` | Initialization, pool replacements/merges, restarts, satisfaction, termination and remote transfer phases. |
| `:debug` | Summary plus iterations, steps and evaluated objectives. |
| `:trace` | Debug plus candidate moves, violations and objectives. |
| `:audit` | Trace plus independent recomputation of the stored result. |

Use the existing `log_level=:debug`, `log_mode=:full` to see textual debug messages
in the console. Structured events remain buffered until `write_diagnostics` is called,
in addition to live output requested with `emit=true`. Scalar scores are explicit
in the message; the JSON retains full assignments and metadata.

Events include a process-local monotonic elapsed time, UTC origin, process/worker/thread
identifiers, local trajectory identifier, iteration and cached scores. Pool replacement
events contain the proposed assignment and reason, and describe the state **before**
replacement. They record what the implementation does; they do not certify that the
new pool is correct or better. `consistency` events expose disagreement with an
independent recomputation. A candidate-evaluation event is not a discovered solution.

Timestamps belong to the diagnostic buffer, not to `Configuration` or `Pool`. The
origin is log creation, not necessarily the start of `solve!`. Use `solve_start` for
run-relative elapsed times. Event times include diagnostic overhead; they are not
performance-qualified anytime measurements.

Local threaded trajectories share a synchronized buffer. The buffer is bounded by
event count; assignments and event payload sizes depend on the model. When the limit
is reached, later records are dropped and counted. `complete_trace=false` in the JSON
signals truncation; `true` only means no records were dropped, not that the run ended
successfully. An exception can leave a trace without `solve_end`.

`:audit` calls user constraints/objectives again on copied assignments/workspace. It
does not write solver caches, but stateful callbacks can have side effects or consume
random numbers. Use pure callbacks for reproducible diagnosis. Never mix audit-level
runs with performance measurements.

Serialization to another process creates a separate buffer and clock origin. Remote
buffers are **not automatically gathered** into the coordinator's buffer. Export each
buffer on its owning process, then retain the worker identity; do not order different
processes by their elapsed times. `s.remotes[worker]` now refers to the actual remote
solver. Fetch that handle **on its owning worker**, then inspect or export its buffer:

```julia
events = remotecall_fetch(worker, s.remotes[worker]) do handle
    remote_solver = fetch(handle)
    diagnostic_events(remote_solver.options.diagnostics)
end
```

Fetching the handle on the coordinator instead returns a serialized copy. After
`solve!` returns, all entries in `s.remote_runs` are complete and `s.remote_results`
contains the successfully returned pools and per-trajectory iteration counts.

`diagnostic_events(events)` returns a locked copy. `write_diagnostics` rejects existing
output unless `overwrite=true`, writes through a temporary file, and rejects paths
whose conservative absolute-path allowance would exceed 240 UTF-16 code units.
Floating non-finite values are represented as `"Inf"`, `"-Inf"`, or `"NaN"` in JSON.

Between runs, `set_option!(s, :diagnostics, another_log_or_nothing)` updates the solver
and its existing local subsolvers. Do not reconfigure while solving. Remote solvers
must be configured before dispatch. Custom logger implementations may implement
`_logger_diagnostics`; the default custom-logger fallback records nothing.
