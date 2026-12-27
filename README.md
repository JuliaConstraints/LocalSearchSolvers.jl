# LocalSearchSolvers

[![Docs](https://img.shields.io/badge/docs-dev-blue.svg)](https://JuliaConstraints.github.io/LocalSearchSolvers.jl/dev)
[![Docs](https://img.shields.io/badge/docs-stable-blue.svg)](https://JuliaConstraints.github.io/LocalSearchSolvers.jl/stable)
[![Build Status](https://github.com/JuliaConstraints/LocalSearchSolvers.jl/workflows/CI/badge.svg)](https://github.com/JuliaConstraints/LocalSearchSolvers.jl/actions)
[![codecov](https://codecov.io/gh/JuliaConstraints/LocalSearchSolvers.jl/branch/main/graph/badge.svg?token=4T0VEWISUA)](https://codecov.io/gh/JuliaConstraints/LocalSearchSolvers.jl)
[![Code Style: Blue](https://img.shields.io/badge/code%20style-blue-4495d1.svg)](https://github.com/invenia/BlueStyle)

# Constraint-Based Local Search Framework

The **LocalSearchSolvers.jl** framework proposes sets of technical components of Constraint-Based Local Search (CBLS) solvers and combine them in various ways. Make your own CBLS solver!

A higher-level *JuMP* interface is available as [CBLS.jl](https://github.com/JuliaConstraints/CBLS.jl) and is the recommended way to use this package. A set of examples is available within [ConstraintModels.jl](https://github.com/JuliaConstraints/ConstraintModels.jl).

For bounded event traces, verbosity levels and optional diagnostic timestamps, see
[search diagnostics](DIAGNOSTICS.md).
Pool ordering, repeated solves and parallel budgets are described in the
[solution and execution contracts](SOLUTIONS.md).

![](img/sudoku3x3.png)

### Dependencies

This package makes use of several dependencies from the JuliaConstraints GitHub org:
- [ConstraintDomains.jl](https://github.com/JuliaConstraints/ConstraintDomains.jl): a domains back-end package for all JuliaConstraints front packages
- [Constraints.jl](https://github.com/JuliaConstraints/Constraints.jl): a constraints back-end package for all JuliaConstraints front packages
- [CompositionalNetworks.jl](https://github.com/JuliaConstraints/CompositionalNetworks.jl): a module to learn penalty functions automatically given a *concept*
- [Garamon.jl](https://github.com/JuliaConstraints/Garamon.jl) (incoming): geometrical constraints

It also relies on great packages from the julialang ecosystem, among others,
- [ModernGraphs.jl](https://github.com/Humans-of-Julia/ModernGraphs.jl) (incoming): a dynamic multilayer framework for complex graphs which allows a fine exploration of entangled neighborhoods

### Related packages
- [JuMP.jl](https://github.com/jump-dev/JuMP.jl): a rich interface for optimization solvers
- [CBLS.jl](https://github.com/JuliaConstraints/CBLS.jl): the actual interface with JuMP for `LocalSearchSolvers.jl`
- [ConstraintModels.jl](https://github.com/JuliaConstraints/ConstraintModels.jl): a dataset of models for Constraint Programming
- [COPInstances.jl](https://github.com/JuliaConstraints/COPInstances.jl) (incoming): a package to store, download, and generate combinatorial optimization instances

### Features

Wanted features list:
- **Strategies**
  - [ ] *Move*: atomic change sets from one variable to `n`, including assignments,
    permutations, continuous displacements and subproblem repairs
  - [ ] *Neighbor*: simple or multiplexed neighborhoods with a fixed or adaptive depth from
    `0` to `n`
  - [ ] *Objective(s)*: single/multiple objectives, Pareto, etc.
  - [ ] *Parallel*: distributed and multi-threaded, HPC clusters
  - [ ] *Perturbation*: dynamic, restart, pool of solutions
  - [ ] *Portfolio*: portfolio of solvers, partition in sub-problems
  - [ ] *Restart*
    - [x] restart sequence
    - [ ] partial/probabilistic restart (in coordination with perturbation strategies)
  - [ ] *Selection* of variables: roulette selection, multiple variables and meta-variables
    defined explicitly, structurally, by decomposition or by learning; a meta-variable may be
    solved as a budgeted subproblem and reinjected as one atomic parent move
  - [ ] *Solution(s)*: management of pool, best versus diverse
  - [x] *Tabu*
    - [x] No Tabu
    - [x] Weak-tabu
    - [x] Keen-tabu
  - [ ] *Termination*: when, why, how, interactive, results storage (remote)
- **Featured strategies**
  - [ ] Adaptive search
  - [ ] Extremal optimization
- **Others**
  - [ ] Resolution of problems
    - [x] SATisfaction
    - [x] OPTimisation (single-objective)
    - [ ] OPTimisation (multiple-objective)
    - [ ] Dynamic problems
  - [ ] Domains
    - [x] Discrete domains (any type of numbers)
    - [x] Continuous domains
    - [ ] Arbitrary Objects such as physical ones
  - [ ] Domain Specific Languages (DSL)
    - [x] Straight Julia `:raw`
    - [x] JuMP*ish* | MathOptInterface.jl
  - [ ] Learning settings (To be incorporated in [MetaStrategist.jl](https://github.com/JuliaConstraints/MetaStrategist.jl))
    - [x] Compositional Networks (penalty functions, cost functions)
    - [ ] Reinforcement learning for above mentioned learning features
    - [ ] Automatic benchmarking and learning from all the possible parameter combination (instance, model, solver, size, restart, hardware, etc.)

### Continuous search

A variable can use a bounded floating-point interval or a union of intervals
from ConstraintDomains. The assignment neighborhood polls each coordinate
at several scales. It also explores endpoints and interior points of each
component. Open endpoints are moved inward to representable values, and
every candidate belongs to the source interval. The historical and explicit
proposal loops use the same neighborhood and score candidates through the
usual constraint and objective callbacks.
Initial assignments and restarts sample each representable component with
equal probability, including isolated points.

Prepared units can retarget interval bounds of the same type between episodes.
Supply an active point and any retained candidates that belong to the new domains
and are exactly representable in the retained state. Retargeting recomputes the
retained scores and sets a new reset baseline while preserving the RNG stream
and trajectory workspace.

For numerical equalities, express the acceptable residual in the constraint
penalty. Local search reports the best feasible point it finds within the
search budget. The multiscale coordinate polling belongs to the family of
derivative-free direct search methods described by
[Audet and Dennis](https://doi.org/10.1137/040603371). A global interval solver
can use sound contractors and exhaustive subdivision of boxes to establish
bounds or proofs. [Ibex contractors](https://ibex-team.github.io/ibex-lib/contractor.html)

### Contributing

Contributions to this package are more than welcome and can be arbitrarily, and not exhaustively, split as follows:
- All features mentioned above
- Adding new constraints and symmetries
- Adding new problems and instances
- Adding new ICNs to learn penalties of existing constraints
- Creating other compositional networks which target other kind of constraints
- Just making stuff better, faster, user-friendlier, etc.

#### Contact
Do not hesitate to contact me (@azzaare) or other members of JuliaConstraints on GitHub (file an issue), the julialang [Discourse](https://discourse.julialang.org) forum, the julialang [Slack](https://julialang.org/slack/) workspace, the julialang [Zulip](https://julialang.zulipchat.com/) server (*Constraint Programming* stream), or the Humans of Julia [Humans-of-Julia](https://humansofjulia.org/) discord server(*julia-constraint* channel).

## Repeated sequence search

With `NativeDecisionNeighborhood()`, the solver automatically reuses two
distance rows when filtering sequence candidates. At depth `d`, composite
edits only need distances up to `d + 1`. The scan skips candidates whose
length difference exceeds that radius and stops when the entire active
band exceeds it. Atomic swaps and reversals still count as one edit.

Use a separate solver state for each concurrent scan. Iterators over the
same state borrow its scratch rows and must not run concurrently.

Repeated `solve!` calls reuse private neighborhood storage when the variable
value type and variable and constraint ID bounds remain compatible. Each
call still builds a fresh assignment and cost caches. Solver-owned scratch
is borrowed only for the current search. Do not retain internal iterators
across calls or execute two solves concurrently on the same solver.

The solver also borrows its constraint input vector and ICN storage across
compatible solves. Evaluators must treat input values as read-only, write
scratch cells before reading them, and never retain either buffer. Changed
matrix dimensions or event arities trigger replacement of the affected
storage. The first repeated solve may compile a separate specialization.
Warm up both initial and repeated solves when measuring allocations.

A full call still allocates independent state and publishes owned incumbent
snapshots. Threaded scheduling also has a per-call cost, even for one search
trajectory. These costs are separate from steady-state candidate filtering.

## Local documentation

Start with the [getting started guide](docs/src/index.md) and the
[performance workloads](docs/src/performance.md). Build the complete
reference from the repository root with the following commands.

```sh
julia --project=docs -e 'using Pkg; Pkg.instantiate()'
julia --project=docs docs/make.jl
```

Open `docs/build/index.html` to browse the generated documentation.
