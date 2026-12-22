# LocalSearchSolvers.jl

LocalSearchSolvers explores candidate assignments by making local changes.
A constraint reports a nonnegative violation. Zero means the assignment
satisfies that constraint. An objective ranks feasible assignments.

## Run a search

Install the package in your application environment.

```julia
using Pkg
Pkg.add("LocalSearchSolvers")
```

This example assigns four integer values between one and four. Their sum
must be at least four, and we want the smallest feasible sum. Every initial
assignment is feasible, so the example can check the reported objective
without relying on a particular random trajectory.

```@example search
import LocalSearchSolvers as LS
using Random
Random.seed!(42)
m = LS.model()
for _ in 1:4
    LS.variable!(m, LS.domain(1:4))
end
LS.constraint!(m, (x; X) -> max(0.0, 4.0 - sum(x)), 1:4)
LS.objective!(m, sum)
options = LS.Options(iteration=64, time_limit=Inf, print_level=:silent,
    log_mode=:silent, log_to_file=false, progress_mode=:none,
    process_threads_map=Dict(1 => 1))
s = LS.solver(m; options)
LS.solve!(s)
@assert LS.has_solution(s)
assignment = collect(LS.best_values(s))
@assert all(x -> x in 1:4, assignment)
@assert sum(assignment) == LS.best_value(s)
(; assignment, score=LS.best_value(s), steps=LS.iterations(s))
```

The constraint callback receives its scoped values in variable order.
Accept the keyword `X` even if you ignore it. Treat the values as read-only
and keep neither argument after the callback returns.

## Repeat a search

Call `solve!` again on the same solver. The solver automatically reuses its
private buffers where the layout allows. Each call starts a new search.

```@example search
LS.solve!(s)
@assert LS.has_solution(s)
@assert LS.iterations(s) == 64
(; first=assignment, second=collect(LS.best_values(s)))
```

Check `has_solution` before using a candidate as feasible. A finite search
budget gives no guarantee of optimality. For long-lived results, copy the
values you need. Use a deep copy if values themselves contain mutable data.

See [Penalty libraries and migration](penalties.md) for library and policy
selection, native models, persistence, CBLS sharing, implicit workspaces and
the breaking `Penalty` migration.

See [Performance](performance.md) for storage, concurrency and measurement
details and the [API reference](api.md) for the available strategies.
