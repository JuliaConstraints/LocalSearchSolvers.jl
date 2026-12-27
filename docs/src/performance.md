# Performance

## What the solver owns

A solver stores its own neighborhood candidates, temporary edits and
constraint input. Compatible solves reuse the previous storage. ICN
evaluation reuses matrix storage of the same dimensions and event storage
with matching arities. Changes to the variable value type or ID bounds can
require new neighborhood buffers. An independent solver has independent
scratch storage.

A search still constructs a fresh assignment and cost caches and publishes
owned incumbent snapshots. Keep scratch references inside the callback
that receives them. A custom evaluator must write temporary cells before
reading them. Avoid retaining iterators across solves.

## Threads and processes

Give concurrent searches separate solvers. Configure the process and thread
counts through `Options`. With fixed-budget optimization, each trajectory
consumes the requested number of iterations. A satisfaction search can stop
as soon as the requested solutions are found. Scheduling and snapshot
publication contribute to per-call allocations.

## Sequence neighborhoods

At depth `d`, `NativeDecisionNeighborhood` checks composite edits up to
distance `d + 1`. Two scratch rows hold the active band of the edit-distance
calculation. A candidate is rejected once no path inside the radius remains.
Atomic swaps and reversals still count as single edits.

## Reproduce the workloads

From the repository root, instantiate the isolated performance project.

```sh
julia --project=perf -e 'using Pkg; Pkg.instantiate()'
julia --project=perf --threads=1 perf/run.jl solve reject cut
```

The first workload runs the ordinary solver on a deliberately unsatisfiable
four-variable model. The verifier checks 64 iterations, the termination
status, the violation score and the domain values. Two warm-up calls exercise
both construction and reuse. The second workload isolates rejection of a
single disjoint length-128 sequence at radius two. Its positive control
checks that the same iterator accepts a one-element replacement.
The third evaluates a directed cut on 128 vertices, excluding the three
largest capacities. A sorted copy of the crossing arcs supplies the expected
answer. The first call reserves task-local storage. Later calls reuse it
unless a larger cut needs more space.

Compare results for the same Julia version, dependency resolution, machine
and thread count. A zero-allocation scan does not imply a zero-allocation
solve.

## Continue a prepared search

Ordinary `solve!` calls manage their own buffers and start a fresh search.
To continue one trajectory across several budgets, load MetaStrategist
alongside LocalSearchSolvers. A prepared unit holds exclusive access to an
idle, static solver running on one process and one thread.

Run this example in a project containing both packages.

```julia
import LocalSearchSolvers as LS
import MetaStrategist

m = LS.model()
for _ in 1:2
    LS.variable!(m, LS.domain(1:4))
end
LS.constraint!(m, (x; X) -> abs(sum(x) - 5), 1:2)
LS.objective!(m, sum)
options = LS.Options(dynamic=false, process_threads_map=Dict(1 => 1),
    print_level=:silent, log_mode=:silent, log_to_file=false, progress_mode=:none)
solver = LS.solver(LS.specialize(m); options, communication=Val(:local))
unit = LS.prepare_unit(solver; seed=42, storage=:concrete)
try
    @assert LS.unit_storage(unit) == :concrete
    for _ in 1:2
        episode = LS.run_episode!(unit; iterations=32)
        @assert episode.iterations == 32
    end
    @assert LS.iterations(solver) == 64
finally
    LS.release_unit!(unit)
end
```

The default `storage=:dynamic` allows context and snapshot storage to change
type. Choose `:concrete` for a fixed layout. While the unit is idle,
`retarget_unit!` can update compatible data on a nonincremental trajectory
while preserving its kernel and random stream. For structural changes,
`reprepare_unit` creates an independent replacement. Release the old unit
after the new one is ready. Only use the solver directly after release.
