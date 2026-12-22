# Penalty libraries, sharing and migration

A penalty maps an assignment to a finite, nonnegative score. Zero denotes
satisfaction and positive values guide the search. This score is distinct from
the objective, which ranks feasible assignments. A surrogate score is not, by
itself, a proof of feasibility.

## Libraries and selection policy

`Constraints.PenaltyLibrary` is an independent, mutable catalogue. Populate it
before posting constraints and treat it as read-only while searches are running.
Registering an entry changes only the supplied library: it does not change the
standard penalty or another library.

```julia
using Constraints
import LocalSearchSolvers as LS

library = PenaltyLibrary()
repair = penalty_profile(:all_different, :repair)
register_penalty!(library, repair; arity=3, preferred=true)

policy = function (context, candidates)
    exact = filter(c -> c.exactness === :exact, candidates)
    pool = isempty(exact) ? candidates : exact
    chosen = argmin(c -> (c.evaluation_cost, c.preparation_cost, string(c.name)), pool)
    return chosen.name
end
```

Candidates are filtered by semantic identity and version, variant, parameter
signature, arity and domain. The optional policy receives a context containing
`semantic_id`, `version`, `capabilities`, `require_exact` and `evaluations`, plus
the sorted candidate metadata. It can return a candidate name or a complete decision from
`MetaStrategist.select_representation`. The
metadata includes `exactness`, `incremental`, `preparation_cost`,
`evaluation_cost` and `memory`.

Selection is resolved when a semantic constraint is posted, not for every
candidate assignment. A policy takes precedence over `preferred=true`; an
explicit `profile=:name` takes precedence over the policy. If no entry matches
and no explicit profile was requested, the standard native penalty remains in
use. An explicitly requested incompatible profile throws `ArgumentError`.
Passing a Julia function or a compiled composition directly to `constraint!`
bypasses catalogue lookup.

## Native model

Pass the library and, optionally, the policy to `LS.model`. The following model
uses the policy above for an `all_different` constraint on three variables:

```julia
m = LS.model(; penalties=library, penalty_policy=policy)
vars = [LS.variable!(m, LS.domain(1:4)) for _ in 1:3]
constraint_id = LS.constraint!(m, :all_different, vars)
```

To account for repeated evaluations, set `penalty_evaluations` to the expected
number of calls per constraint. Its default is one. CBLS accepts the same
option and keeps it when the optimizer is emptied.

```julia
import MetaStrategist
planned = LS.model(; penalties=library,
    penalty_policy=MetaStrategist.select_representation, penalty_evaluations=100)
indices = [LS.variable!(planned, LS.domain(1:4)) for _ in 1:3]
index = LS.constraint!(planned, :all_different, indices)
selection = LS.penalty_selection(planned, index)
@assert selection.decision.trace.context.evaluations == 100
@assert selection.candidate.name == :repair
```

The selection records the scope and the reason for the choice. A detailed
policy also supplies a strategy component and a replayable decision trace.
A native default or direct callback has no library selection. Include the
cost of the predicate check in the evaluation estimate for a surrogate.

Use `LS.constraint!(m, :all_different, vars; profile=:repair)` to force the
compatible named entry instead. Keyword parameters on the semantic constraint
form its selection signature; for example, a registration with
`signature=(:vals,)` matches a call supplying `vals`. The optional `variant` and
`domain_kind` keywords restrict the same compatibility check.

Direct functions and compiled compositions remain supported. In particular, a
function supplied explicitly by the caller is not replaced by a library entry.

### Native XCSP3 models

Load XCSP3 alongside LocalSearchSolvers. The same library and policy apply to
simple scalar `allDifferent` and `sum` constraints. Other integer relations use
the predicates prepared by XCSP3. This path requires no modeling interface.

```julia
import XCSP3
instance = XCSP3.parse_instance("""
    <instance format="XCSP3" type="CSP">
      <variables><array id="x" size="[3]">1..4</array></variables>
      <constraints><allDifferent>x[]</allDifferent></constraints>
    </instance>
    """)
native = LS.model(instance; penalties=library, penalty_policy=policy)
@assert LS.compute_costs(native, [1, 2, 3], nothing) == 0
@assert LS.compute_costs(native, [1, 1, 3], nothing) > 0
```

For bounded real variables, the native adapter accepts affine satisfaction
models with open or closed endpoints. It rejects nonlinear expressions,
unbounded domains and real objectives. Search is incomplete, so failure to find
a feasible assignment does not establish infeasibility.

### Exact penalties and surrogates

A function or compiled composition registered directly defaults to
`exactness=:surrogate`; a `PenaltyProfile` carries its own exactness metadata.
Use `exactness=:exact` only when the zero set is known to be exactly the set of
satisfying assignments for the declared signature and domain. `:lower_bound`
and `:surrogate` are guidance scores, not feasibility certificates.

For a non-exact selection, `LocalSearchSolvers` guards the evaluator with the
original Boolean concept. A satisfying assignment returns zero; an invalid one
returns a positive score even if the approximator returns zero. Evaluator scores
must otherwise be finite and nonnegative. Never use a surrogate alone to certify
satisfaction, trigger an unjustified SAT stop, or change the objective.

## Save and restore a library

`save_penalties` takes the path first and writes a versioned TOML description.
Registered references retain their declared guarantees. Portable compositions
are saved as surrogates only. An exactness or lower-bound claim requires
separate validation and in-memory registration. `load_penalties` creates an
independent library from the file.

```julia
mktempdir() do directory
    path = joinpath(directory, "penalties.toml")
    save_penalties(path, library)
    restored = load_penalties(path)
    entry = select_penalty(restored, :all_different; arity=3)
    @assert entry.evaluator === repair
end
```

Only registered `PenaltyProfile` references, `CompositionalNetworks.Composition`
and `CompositionalNetworks.DecodedPrimitiveICN{:wired_graph}` descriptions can be
saved. An opaque or anonymous Julia function is usable in memory, but saving it
throws `ArgumentError`; use a registered reference or a supported portable
composition instead. Loading resolves references against registered profiles
and restores supported compositions. Incompatible versions, duplicate keys and
malformed data are rejected.

The file contains data, not executable Julia code. It does not contain closures,
tasks, solver state, workspaces or compiled caches, and loading does not evaluate
arbitrary code.

The selection policy is model configuration, not part of the library file;
pass it again to each new model or optimizer.

## Share selection with CBLS

With the same `library` and `policy` as above, pass both to `CBLS.Optimizer`:

```julia
using CBLS
import MathOptInterface as MOI

optimizer = CBLS.Optimizer(; penalties=library, penalty_policy=policy)
variables = MOI.add_variables(optimizer, 3)
MOI.add_constraint(optimizer, MOI.VectorOfVariables(variables), MOI.AllDifferent(3))
```

CBLS forwards these options to its native `LocalSearchSolvers` model. For
supported vector-valued semantic MOI and CPE constraints, it uses the same
selector, preserving constraint identity and parameters; other constraints keep
their existing backend path. There is no second catalogue or learning pass.
`MOI.copy_to` uses this adapter path. `MOI.empty!` clears the model contents but
retains the library and policy.

Custom `CBLS.Penalty` and `CBLS.MOIPenalty` callbacks remain direct user
functions: they do not trigger a catalogue lookup. Qualify these names when
several modules are imported. Each search trajectory still owns its workspaces.

## Implicit workspaces

A penalty callback receives its scoped values in variable order and may accept
the keyword `X`:

```julia
function my_penalty(values; X=nothing)
    # Use values as read-only input. X is optional, trajectory-owned scratch.
    return 0.0
end
```

Accept `X` even when ignoring it, and retain neither `values` nor `X` after the
callback returns. A plain one-argument function is adapted automatically; new
code that needs scratch should declare `X` explicitly.

For compiled compositions, the required workspace is determined before search:

| Kind | Meaning |
| --- | --- |
| `:none` | The evaluator does not read `X`; no scratch buffer is needed. |
| `:matrix` | A reusable matrix is supplied, with rows for the constraint scope and the declared number of columns. |
| `:events` | Reusable event storage is supplied, with capacity based on twice the constraint arity. |

These buffers belong to one trajectory and are reused across its evaluations.
Event buffers can be shared by constraints of the same arity within that
trajectory, but not across trajectories. Do not pass `X` as a composition
parameter: it is reserved for the search trajectory and is rejected. Workspaces
are never part of a saved penalty library.

## Breaking `Penalty` migration

The breaking penalty rename has no compatibility aliases, deprecation shims,
virtual fields or redirection methods. Update constructors, fields, exports,
method specializations and tests together:

| Before | Use instead |
| --- | --- |
| `c.error` or `error=` | `c.penalty` or `penalty=` |
| `Constraints.error_f` | `Constraints.penalty_f` |
| `Constraints.ConceptError` | `Constraints.ConceptPenalty` |
| `Constraints.concept_error` | `Constraints.concept_penalty` |
| `Constraints.make_error` | `Constraints.make_penalty` |
| `Constraints.BoundError` | `Constraints.BoundPenalty` |
| `Constraints.bind_error` | `Constraints.bind_penalty` |
| `LocalSearchSolvers.CompiledCompositionError` | `LocalSearchSolvers.CompiledCompositionPenalty` |
| `LocalSearchSolvers.get_error` / `set_error!` | `LocalSearchSolvers.get_penalty` / `LocalSearchSolvers.set_penalty!` |
| `CBLS.Error` | `CBLS.Penalty` |
| `CBLS.MOIError` | `CBLS.MOIPenalty` |

`ConceptPenalty` now covers both unit and weighted concept penalties. Its weight
is one by default and must be finite and strictly positive. Direct Julia
functions and compiled compositions remain valid inputs; no old penalty name is
kept as an alias.

Do not mechanically rename Julia exceptions, `log_error`, or logging and
diagnostic fields that describe an error. The migration concerns penalty API
vocabulary, not every occurrence of the word `error`. Qualify names such as
`Constraints.penalty_f`, `LS.get_penalty` and `CBLS.Penalty` when imports would
otherwise collide.
