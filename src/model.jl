"Cold model lease; never inspected by candidate evaluation."
mutable struct ModelLifecycle
    lock::ReentrantLock
    revision::UInt64
    readers::Int
end
ModelLifecycle() = ModelLifecycle(ReentrantLock(), 0, 0)
function Base.deepcopy_internal(l::ModelLifecycle, dict::IdDict)
    get!(dict, l) do
        lock(l.lock) do
            return ModelLifecycle(ReentrantLock(), l.revision, 0)
        end
    end
end
"""
Execute a model mutation under its lifecycle lock, rejecting active read leases. Increment the revision before the callback; callback failure still consumes that revision and is not rolled back.
"""
function _edit_model!(f, m)
    lock(m.lifecycle.lock) do
        m.lifecycle.readers == 0 ||
            throw(ArgumentError("model is in a prepared episode; suspend before editing"))
        m.lifecycle.revision += 1
        return f()
    end
end
"""
Wrap a long-form function body in `_edit_model!` using its `m` argument. The macro mutates its definition AST and rejects non-`:function` expressions.
"""
macro model_edit(def)
    def.head == :function || error("model_edit expects a function")
    body = def.args[2]
    def.args[2] = :(_edit_model!(() -> $body, m))
    return esc(def)
end
"""
Read the model's UInt64 mutation revision under its lifecycle lock.
"""
model_revision(m) =
    lock(m.lifecycle.lock) do
        return m.lifecycle.revision
    end
"""
Acquire a read lease only when the expected revision matches; optional exclusivity rejects existing readers. Return the lifecycle object whose reader count must later be released.
"""
function _lease_model!(m, revision = model_revision(m); exclusive = false)
    lock(m.lifecycle.lock) do
        exclusive && m.lifecycle.readers != 0 &&
            throw(ArgumentError("model already executing"))
        m.lifecycle.revision == revision ||
            throw(ArgumentError("prepared model revision is stale; prepare again"))
        return m.lifecycle.readers += 1
    end
    return m.lifecycle
end
"""
Decrement a model lifecycle's reader count under lock. An unbalanced release raises an error.
"""
function _release_model!(l::ModelLifecycle)
    lock(l.lock) do
        l.readers > 0 || error("unbalanced model lease")
        return l.readers -= 1
    end
end

"""
    _Model{V <: Variable{<:AbstractDomain},C <: Constraint{<:Function},O <: Objective{<:Function}}

A struct to model a problem as a set of variables, domains, constraints, and objectives.

```
struct _Model{V <: Variable{<:AbstractDomain},C <: Constraint{<:Function},O <: Objective{<:Function}}
    variables::Dictionary{Int,V}
    constraints::Dictionary{Int,C}
    objectives::Dictionary{Int,O}

    # counter to add new variables: vars, cons, objs
    max_vars::Base.RefValue{Int}
    max_cons::Base.RefValue{Int}
    max_objs::Base.RefValue{Int}

    # Bool to indicate if the _Model instance has been specialized (relatively to types)
    specialized::Base.RefValue{Bool}

    # Symbol to indicate the kind of model for specialized methods such as pretty printing
    kind::Symbol
end
```
"""
struct _Model{V <: Variable{<:AbstractDomain},
    C <: Constraint{<:Function}, O <: Objective{<:Function}}# <: MOI.ModelLike
    variables::Dictionary{Int, V}
    constraints::Dictionary{Int, C}
    objectives::Dictionary{Int, O}

    # counter to add new variables: vars, cons, objs
    max_vars::Base.RefValue{Int} # Concrete storage keeps hot counter reads inferred.
    max_cons::Base.RefValue{Int}
    max_objs::Base.RefValue{Int}

    # Sense (min = 1, max = -1)
    sense::Base.RefValue{Int}

    # Bool to indicate if the _Model instance has been specialized (relatively to types)
    specialized::Base.RefValue{Bool}

    # Symbol to indicate the kind of model for specialized methods such as pretty printing
    kind::Symbol

    # Best known bound
    best_bound::Union{Nothing, Float64}

    # Time of construction (seconds) since epoch
    time_stamp::Float64
    lifecycle::ModelLifecycle
    penalties::Union{Nothing, Constraints.PenaltyLibrary}
    penalty_policy::Any
    penalty_evaluations::Int
    penalty_trace::Union{Nothing, Dict{Int, NamedTuple}}
end

"""
    model()

Construct a _Model, empty by default. It is recommended to add the constraints, variables, and objectives from an empty _Model. The following keyword arguments are available,

  - `vars=Dictionary{Int,Variable}()`: collection of variables
  - `cons=Dictionary{Int,Constraint}()`: collection of constraints
  - `objs=Dictionary{Int,Objective}()`: collection of objectives
  - `kind=:generic`: the kind of problem modeled (useful for specialized methods such as pretty printing)
"""
function model(;
        vars = Dictionary{Int, Variable}(),
        cons = Dictionary{Int, Constraint}(),
        objs = Dictionary{Int, Objective}(),
        kind = :generic,
        best_bound = nothing,
        penalties = nothing,
        penalty_policy = nothing,
        penalty_evaluations::Int = 1
)
    penalty_evaluations >= 0 || throw(ArgumentError("negative expected evaluation count"))
    max_vars = Ref(zero(Int))
    max_cons = Ref(zero(Int))
    max_objs = Ref(zero(Int))
    sense = Ref(one(Int)) # minimization

    specialized = Ref(false)

    return _Model(vars, cons, objs, max_vars, max_cons, max_objs,
        sense, specialized, kind, best_bound, time(), ModelLifecycle(), penalties, penalty_policy,
        penalty_evaluations, isnothing(penalties) ? nothing : Dict{Int, NamedTuple}())
end

function Base.deepcopy_internal(m::_Model, dict::IdDict)
    haskey(dict, m) && return dict[m]
    copy = _Model(
        Base.deepcopy_internal(m.variables, dict),
        Base.deepcopy_internal(m.constraints, dict),
        Base.deepcopy_internal(m.objectives, dict),
        Base.deepcopy_internal(m.max_vars, dict),
        Base.deepcopy_internal(m.max_cons, dict),
        Base.deepcopy_internal(m.max_objs, dict),
        Base.deepcopy_internal(m.sense, dict),
        Base.deepcopy_internal(m.specialized, dict),
        m.kind, m.best_bound, m.time_stamp,
        Base.deepcopy_internal(m.lifecycle, dict),
        Base.deepcopy_internal(m.penalties, dict), m.penalty_policy,
        m.penalty_evaluations, Base.deepcopy_internal(m.penalty_trace, dict)
    )
    dict[m] = copy
    return copy
end

"""
    _max_vars(m::M) where M <: Union{Model, AbstractSolver}

Access the maximum variable id that has been attributed to `m`.
"""
_max_vars(m::_Model) = m.max_vars.x

"""
    _max_cons(m::M) where M <: Union{Model, AbstractSolver}

Access the maximum constraint id that has been attributed to `m`.
"""
_max_cons(m::_Model) = m.max_cons.x

"""
    _max_objs(m::M) where M <: Union{Model, AbstractSolver}

Access the maximum objective id that has been attributed to `m`.
"""
_max_objs(m::_Model) = m.max_objs.x

"""
Return the model's optional stored best-known bound. This metadata is not independently certified by the local search.
"""
_best_bound(m::_Model) = m.best_bound

"""
    _inc_vars!(m::M) where M <: Union{Model, AbstractSolver}

Increment the maximum variable id that has been attributed to `m`.
"""
_inc_vars!(m::_Model) = m.max_vars.x += 1

"""
    _inc_vars!(m::M) where M <: Union{Model, AbstractSolver}

Increment the maximum constraint id that has been attributed to `m`.
"""
_inc_cons!(m::_Model) = m.max_cons.x += 1

"""
    _inc_vars!(m::M) where M <: Union{Model, AbstractSolver}

Increment the maximum objective id that has been attributed to `m`.
"""
_inc_objs!(m::_Model) = m.max_objs.x += 1

"""
    get_variables(m::M) where M <: Union{Model, AbstractSolver}

Access the variables of `m`.
"""
get_variables(m::_Model) = m.variables

"""
    get_constraints(m::M) where M <: Union{Model, AbstractSolver}

Access the constraints of `m`.
"""
get_constraints(m::_Model) = m.constraints

"""
    get_objectives(m::M) where M <: Union{Model, AbstractSolver}

Access the objectives of `m`.
"""
get_objectives(m::_Model) = m.objectives

"""
    get_kind(m::M) where M <: Union{Model, AbstractSolver}

Access the kind of `m`, such as `:sudoku` or `:generic` (default).
"""
get_kind(m::_Model) = m.kind

"""
    get_variable(m::M, x) where M <: Union{Model, AbstractSolver}

Access the variable `x`.
"""
get_variable(m::_Model, x) = get_variables(m)[x]

"""
    get_constraint(m::M, c) where M <: Union{Model, AbstractSolver}

Access the constraint `c`.
"""
get_constraint(m::_Model, c) = get_constraints(m)[c]

"""
    get_objective(m::M, o) where M <: Union{Model, AbstractSolver}

Access the objective `o`.
"""
get_objective(m::_Model, o) = get_objectives(m)[o]

"""
    get_domain(m::M, x) where M <: Union{Model, AbstractSolver}

Access the domain of variable `x`.
"""
get_domain(m::_Model, x) = get_domain(get_variable(m, x))

"""
    get_name(m::M, x) where M <: Union{Model, AbstractSolver}

Access the name of variable `x`.
"""
get_name(::_Model, x) = "x$x"

"""
    get_cons_from_var(m::M, x) where M <: Union{Model, AbstractSolver}

Access the constraints restricting variable `x`.
"""
get_cons_from_var(m::_Model, x) = _get_constraints(get_variable(m, x))

"""
    get_vars_from_cons(m::M, c) where M <: Union{Model, AbstractSolver}

Access the variables restricted by constraint `c`.
"""
get_vars_from_cons(m::_Model, c) = _get_vars(get_constraint(m, c))

"""
    get_time_stamp(m::M) where M <: Union{Model, AbstractSolver}

Access the time (since epoch) when the model was created. This time stamp is for internal performance measurement.
"""
get_time_stamp(m::_Model) = m.time_stamp

"""
    length_var(m::M, x) where M <: Union{Model, AbstractSolver}

Return the domain length of variable `x`.
"""
length_var(m::_Model, x) = length(get_variable(m, x))

"""
    length_cons(m::M, c) where M <: Union{Model, AbstractSolver}

Return the length of constraint `c`.
"""
length_cons(m::_Model, c) = _length(get_constraint(m, c))

"""
    length_objs(m::M) where M <: Union{Model, AbstractSolver}

Return the number of objectives in `m`.
"""
length_objs(m::_Model) = length(get_objectives(m))

"""
    length_vars(m::M) where M <: Union{Model, AbstractSolver}

Return the number of variables in `m`.
"""
length_vars(m::_Model) = length(get_variables(m))

"""
    length_cons(m::M) where M <: Union{Model, AbstractSolver}

Return the number of constraints in `m`.
"""
length_cons(m::_Model) = length(get_constraints(m))

"""
    draw(m::M, x) where M <: Union{Model, AbstractSolver}

Draw a random value of `x` domain.
"""
draw(m::_Model, x) = rand(get_variable(m, x))
draw(m::_Model, x, n) = rand(get_variable(m, x), n)

"""
    constriction(m::M, x) where M <: Union{Model, AbstractSolver}

Return the constriction of variable `x`.
"""
constriction(m::_Model, x) = _constriction(get_variable(m, x))

"""
    delete_value(m::M, x, val) where M <: Union{Model, AbstractSolver}

Delete `val` from `x` domain.
"""
delete_value!(m::_Model, x, val) = _edit_model!(() -> delete!(get_variable(m, x), val), m)

"""
    delete_var_from_cons(m::M, c, x) where M <: Union{Model, AbstractSolver}

Delete `x` from the constraint `c` list of restricted variables.
"""
delete_var_from_cons!(m::_Model, c, x) = _edit_model!(
    () -> _delete!(get_constraint(m, c), x), m)

"""
    add_value!(m::M, x, val) where M <: Union{Model, AbstractSolver}

Add `val` to `x` domain.
"""
add_value!(m::_Model, x, val) = _edit_model!(() -> add!(get_variable(m, x), val), m)

"""
    add_var_to_cons!(m::M, c, x) where M <: Union{Model, AbstractSolver}

Add `x` to the constraint `c` list of restricted variables.
"""
add_var_to_cons!(m::_Model, c, x) = _edit_model!(() -> _add!(get_constraint(m, c), x), m)

"""
    add!(m::M, x) where M <: Union{Model, AbstractSolver}
    add!(m::M, c) where M <: Union{Model, AbstractSolver}
    add!(m::M, o) where M <: Union{Model, AbstractSolver}

Add a variable `x`, a constraint `c`, or an objective `o` to `m`.
"""
@model_edit function add!(m::_Model, x::Variable)
    _inc_vars!(m)
    insert!(get_variables(m), _max_vars(m), x)
end

@model_edit function add!(m::_Model, c::Constraint)
    _inc_cons!(m)
    insert!(get_constraints(m), _max_cons(m), c)
    foreach(x -> _add_to_constraint!(m.variables[x], _max_cons(m)), c.vars)
end

@model_edit function add!(m::_Model, o::Objective)
    _inc_objs!(m)
    insert!(get_objectives(m), _max_objs(m), o)
end

"""
    variable!(m::M, d) where M <: Union{Model, AbstractSolver}

Add a variable with domain `d` to `m`.
"""
function variable!(m::_Model, d = domain())
    add!(m, variable(d))
    return _max_vars(m)
end

"""
    constraint!(m::M, func, vars) where M <: Union{Model, AbstractSolver}

Add a constraint with a penalty function `func` defined over variables `vars`.
"""
function constraint!(m::_Model, func, vars::V) where {V <: AbstractVector{<:Number}}
    add!(m, constraint(func, vars))
    return _max_cons(m)
end

"""Add a compiled ICN and bind its keywords while retaining its scratch requirement."""
function constraint!(m::_Model, compiled::CompositionalNetworks.Composition,
        vars::AbstractVector{<:Number}; parameters...)
    add!(m, constraint(compiled, vars; parameters...))
    return _max_cons(m)
end

"""
    objective!(m::M, func) where M <: Union{Model, AbstractSolver}

Add an objective evaluated by `func`.
"""
function objective!(m::_Model, func)
    return add!(m, objective(func, "o" * string(_max_objs(m) + 1)))
end

"""
    describe(m::M) where M <: Union{Model, AbstractSolver}

Describe the model.
"""
function describe(m::_Model) # TODO: rewrite _describe
    objectives = ""
    if Dictionaries.length(m.objectives) == 0
        objectives = "Constraint Satisfaction Program (CSP)"
    else
        objectives = "Constraint Optimization Program (COP) with Objective(s)\n"
        objectives *= mapreduce(
            o -> "\t\t" * o.name * "\n", *, get_objectives(m); init = "")[1:(end - 1)]
    end
    variables = mapreduce(
        x -> "\t\tx$(x[1]): " * string(get_domain(x[2])) * "\n",
        *, pairs(m.variables); init = ""
    )[1:(end - 1)]
    constraints = mapreduce(c -> "\t\tc$(c[1]): " * string(c[2].vars) * "\n",
        *, pairs(m.constraints); init = "")[1:(end - 1)]

    str = """
          _Model description
              $objectives
              Variables: $(length(m.variables))
          $variables
              Constraints: $(length(m.constraints))
          $constraints
          """

    return str
end

"""
    is_sat(m::M) where M <: Union{Model, AbstractSolver}

Return `true` if `m` is a satisfaction model.
"""
is_sat(m::_Model) = length_objs(m) == 0

"""
    is_specialized(m::M) where M <: Union{Model, AbstractSolver}

Return `true` if the model is already specialized.
"""
function is_specialized(m::_Model)
    return m.specialized.x
end

"""
    specialize(m::M) where M <: Union{Model, AbstractSolver}

Specialize the structure of a model to avoid dynamic type attribution at runtime.
"""
function specialize(m::_Model)
    vars_types = Set{Type}()
    cons_types = Set{Type}()
    objs_types = Set{Type}()

    foreach(x -> push!(vars_types, typeof(x.domain)), get_variables(m))
    foreach(c -> push!(cons_types, typeof(c.f)), get_constraints(m))
    foreach(o -> push!(objs_types, typeof(o.f)), get_objectives(m))

    vars_union = _to_union(vars_types)
    cons_union = _to_union(cons_types)
    objs_union = _to_union(objs_types)

    vars = similar(get_variables(m), Variable{vars_union})
    cons = similar(get_constraints(m), Constraint{cons_union})
    objs = similar(get_objectives(m), Objective{objs_union})

    foreach(x -> vars[x] = Variable(vars_union, get_variable(m, x)), keys(vars))
    foreach(c -> cons[c] = Constraint(cons_union, get_constraint(m, c)), keys(cons))
    foreach(o -> objs[o] = Objective(objs_union, get_objective(m, o)), keys(objs))

    max_vars = Ref(_max_vars(m))
    max_cons = Ref(_max_cons(m))
    max_objs = Ref(_max_objs(m))

    specialized = Ref(true)

    return _Model(vars, cons, objs, max_vars, max_cons, max_objs, m.sense, specialized,
        get_kind(m), _best_bound(m), get_time_stamp(m), m.lifecycle, m.penalties, m.penalty_policy,
        m.penalty_evaluations, m.penalty_trace)
end

"""
Return whether the model has neither variables nor objectives. This legacy predicate does not count constraints.
"""
function _is_empty(m::_Model)
    return length_objs(m) + length_vars(m) == 0
end

"""
Replace a variable's domain from values, bounds or an existing AbstractDomain while retaining its constraint ids. The model-edit guard rejects active leases and increments revision; current solver state must be reinitialized.
"""
@model_edit function _set_domain!(m::_Model, x, values)
    d = domain(values)
    m.variables[x] = Variable(d, get_cons_from_var(m, x))
end

@model_edit function _set_domain!(m::_Model, x, a::Tuple, b::Tuple)
    d = domain(a, b)
    m.variables[x] = Variable(d, get_cons_from_var(m, x))
end

# function _set_domain!(m::_Model, x,r::R) where {R <: AbstractRange}
#     d = domain(r)
#     m.variables[x] = Variable(d, get_cons_from_var(m, x))
# end

@model_edit function _set_domain!(m::_Model, x, d::D) where {D <: AbstractDomain}
    m.variables[x] = Variable(d, get_cons_from_var(m, x))
end

"""
Return a model variable's domain cardinality via ConstraintDomains.
"""
domain_size(m::_Model, x) = domain_size(get_variable(m, x))

"""
Return the largest domain cardinality among the supplied variable ids. An empty id collection raises the underlying `maximum` error.
"""
max_domains_size(m::_Model, vars) = maximum(map(x -> domain_size(m, x), vars))

"""
Clear a model's variable/constraint/objective dictionaries and id counters through its edit guard. MainSolver clearing additionally discards state, pools and remote bookkeeping and rejects unfinished remote runs.
"""
@model_edit function Base.empty!(m::_Model)
    empty!(m.variables)
    empty!(m.constraints)
    isnothing(m.penalty_trace) || empty!(m.penalty_trace)
    empty!(m.objectives)
    m.max_vars[] = 0
    m.max_cons[] = 0
    m.max_objs[] = 0
    m.specialized[] = false
end

# Non modificating cost and objective computations

draw(m::_Model) = map(rand, get_variables(m))

compute_cost(c::Constraint, values, X) = apply(c, map(x -> values[x], c.vars), X)
function compute_cost(c::Constraint, values, X, move::AbstractMove)
    return apply(c, map(x -> value_after(move, values, x), c.vars), X)
end

# `input` is ephemeral solver-owned storage. Constraint evaluators receive the same concrete
# Vector API as before, but must treat it as read-only and must not retain it after returning.
"""
Fill a reused vector with constraint-local assignment values, optionally applying a candidate move lazily. Return borrowed scratch; evaluators must not modify or retain it.
"""
function constraint_input!(input::Vector, c::Constraint, values)
    resize!(input, length(c.vars))
    @inbounds for index in eachindex(c.vars)
        input[index] = values[c.vars[index]]
    end
    return input
end

function constraint_input!(input::Vector, c::Constraint, values, move::AbstractMove)
    resize!(input, length(c.vars))
    @inbounds for index in eachindex(c.vars)
        variable = c.vars[index]
        input[index] = value_after(move, values, variable)
    end
    return input
end

function compute_cost(c::Constraint, values, X, input::Vector)
    return apply(c, constraint_input!(input, c, values), X)
end

function compute_cost(c::Constraint, values, X, input::Vector, move::AbstractMove)
    return apply(c, constraint_input!(input, c, values, move), X)
end

"""
Sum evaluator costs over all model constraints, or an explicitly selected constraint view. Empty sums are zero and evaluator failures propagate.
"""
function compute_costs(m, values, X)
    total = 0.0
    for c in get_constraints(m)
        total += compute_cost(c, values, X)
    end
    return total
end
function compute_costs(m, values, cons, X)
    total = 0.0
    for c in view(get_constraints(m), cons)
        total += compute_cost(c, values, X)
    end
    return total
end

"""
Evaluate the selected objective on the supplied assignment without applying minimization/maximization sign normalization.
"""
compute_objective(m, values; objective = 1) = apply(get_objective(m, objective), values)

"""
Replace an empty variable domain or intersect an existing domain with the supplied domain, then publish through the model-edit lease check. Noncontinuous intersections convert to RangeDomain and may reject unsupported domains.
"""
function update_domain!(m, x, d)
    if isempty(get_variable(m, x))
        old_d = get_variable(m, x).domain
        _set_domain!(m, x, d.domain)
    else
        old_d = get_variable(m, x).domain
        are_continuous = typeof(d) <: ContinuousDomain && typeof(old_d) <: ContinuousDomain
        new_d = if are_continuous
            intersect_domains(old_d, d)
        else
            intersect_domains(convert(RangeDomain, old_d), convert(RangeDomain, d))
        end
        _set_domain!(m, x, new_d)
    end
end

"""
Return the model's objective normalization sign: one for minimization or minus one for maximization.
"""
sense(m::_Model) = m.sense[]
"""
Change objective normalization to `Val(:min)` or `Val(:max)` through the model-edit guard, incrementing its revision. Other senses have no matching method.
"""
sense!(m::_Model, ::Val{:min}) = _edit_model!(() -> (m.sense[] = 1), m)
sense!(m::_Model, ::Val{:max}) = _edit_model!(() -> (m.sense[] = -1), m)
