"""
Marker for an initialized mutable search state or the `EmptyState` sentinel.
"""
abstract type AbstractState end

"""
Sentinel representing a solver that has not initialized an assignment and its cost caches.
"""
struct EmptyState <: AbstractState end

"""
Policy interface for accessing state dictionaries by model ids.
"""
abstract type AbstractStateIndexing end
"""
Policy using contiguous dictionary storage directly when model ids are exactly `1:n` in storage order. Accessors assume this invariant and may bypass bounds checks.
"""
struct DenseStateIndexing <: AbstractStateIndexing end
"""
Policy preserving dictionary lookup semantics for holes or reordered model ids.
"""
struct SparseStateIndexing <: AbstractStateIndexing end

"""
Initialized trajectory owning its assignment, per-constraint/variable costs, invariant collection and reusable evaluation/neighborhood buffers. Dense or sparse indexing follows model id layout; the phase flag distinguishes constraint satisfaction from signed-objective optimization.
"""
mutable struct _State{T, I, D <: AbstractStateIndexing} <: AbstractState
    configuration::Configuration{T}
    cons_costs::Dictionary{Int, Float64}
    fluct::Fluct
    constraint_input::Vector{T}
    icn_computations::Matrix{Float64}
    icn_events::Dict{Int, ICNEventWorkspace}
    neighborhood::NeighborhoodWorkspace{T}
    invariants::I
    indexing::D
    has_incremental::Bool
    optimizing::Bool
    last_improvement::Int
    vars_costs::Dictionary{Int, Float64}
end

@forward _State.configuration get_values, get_penalty, get_value, compute_cost!, set_values!
@forward _State.configuration set_value!, set_sat!

const State = Union{EmptyState, _State}

"""
    state([model, pool]; opt=false)

Return an empty sentinel without a model, or draw and evaluate an assignment and allocate its owned cost, neighborhood and invariant buffers. `opt` initializes the optimization-phase flag; the pool argument is retained for API compatibility.
"""
state() = EmptyState()
"""
Return a state's reusable constraint input vector, or allocate one sized to the model's maximum constraint arity. The new vector is uninitialized scratch storage.
"""
function _constraint_input(config::Configuration{T}, m::_Model) where {T}
    max_arity = maximum(c -> length(c.vars), get_constraints(m); init = 0)
    return Vector{T}(undef, max_arity)
end

function _icn_workspace_dimensions(m::_Model)
    rows = columns = 0
    for constraint in get_constraints(m)
        evaluator = constraint.f
        kind = _workspace_kind(evaluator)
        kind === :unknown && return (_max_vars(m), CompositionalNetworks.max_icn_length())
        if kind === :matrix
            rows = max(rows, length(constraint.vars))
            columns = max(columns, evaluator.columns)
        end
    end
    return rows, columns
end

_icn_event_capacity(arity::Int) = Base.Checked.checked_mul(2, arity)

function _icn_event_workspaces(m::_Model)
    events = Dict{Int, ICNEventWorkspace}()
    # Evaluations are sequential within the owner; one buffer per exact arity suffices.
    for constraint in get_constraints(m)
        _workspace_kind(constraint.f) === :events || continue
        arity = length(constraint.vars)
        get!(events, arity) do
            ICNEventWorkspace(Vector{Tuple{Float64, Float64}}(
                undef, _icn_event_capacity(arity)))
        end
    end
    return events
end

_icn_workspace(state::_State) = ICNWorkspace(state.icn_computations, state.icn_events)

state(m::_Model, pool = pool(); opt = false) = _fresh_state(m, EmptyState(), opt)

# Reuse exact-shape scratch only. Extra event arities would alter the
# prepared layout reported to consumers after a structural model change.
function _event_scratch(m, previous)
    previous isa _State || return _icn_event_workspaces(m)
    events = previous.icn_events
    for constraint in get_constraints(m)
        _workspace_kind(constraint.f) === :events || continue
        haskey(events, length(constraint.vars)) || return _icn_event_workspaces(m)
    end
    for arity in keys(events)
        any(c -> _workspace_kind(c.f) === :events && length(c.vars) == arity,
            get_constraints(m)) || return _icn_event_workspaces(m)
    end
    return events
end

function _fresh_state(m::_Model, previous, opt)
    dims = _icn_workspace_dimensions(m)
    X = previous isa _State && size(previous.icn_computations) == dims ?
        previous.icn_computations : Matrix{Float64}(undef, dims)
    events = _event_scratch(m, previous)
    workspace = ICNWorkspace(X, events)
    lc, lv = length_cons(m) > 0, length_vars(m) > 0
    config = _draw_configuration(
        m, workspace, previous isa _State ? previous.constraint_input : nothing)
    input = if previous isa _State &&
               previous.constraint_input isa Vector{eltype(config.values)}
        empty!(previous.constraint_input)
        sizehint!(previous.constraint_input,
            maximum(c -> length(c.vars), get_constraints(m); init = 0); shrink = false)
    else
        _constraint_input(config, m)
    end
    neighborhood = _search_scratch(previous, config, m)
    invariants, has_incremental = _constraint_invariants(m, config, workspace, input)
    indexing = _state_indexing(m)
    cons = lc ? zeros(Float64, get_constraints(m)) : Dictionary{Int, Float64}()
    last_improvement = 0
    vars = lv ? zeros(Float64, get_variables(m)) : Dictionary{Int, Float64}()
    fluct = if previous isa _State && keys(previous.fluct.cons) === keys(cons) &&
               keys(previous.fluct.vars) === keys(vars)
        reset!(previous.fluct)
        previous.fluct
    else
        Fluct(cons, vars)
    end
    return _State(
        config, cons, fluct, input, X, events, neighborhood, invariants, indexing,
        has_incremental, opt, last_improvement, vars)
end

# Event arities vary by problem. Keep the receipt type independent of their
# count so template creation and retargeting retain one concrete context.
const _EventLayout = @NamedTuple{arity::Int, events::Int}
const _SearchWorkspaceLayout = @NamedTuple{
    constraint_scope::Int, icn_rows::Int, icn_columns::Int,
    icn_events::Tuple{Vararg{_EventLayout}}, variable_marks::Int,
    constraint_marks::Int, sequence_edit_columns::Int
}
function _search_workspace_layout(model, state::_State)
    workspace = state.neighborhood
    return _SearchWorkspaceLayout((;
        constraint_scope = maximum(c -> length(c.vars), get_constraints(model); init = 0),
        icn_rows = size(state.icn_computations, 1),
        icn_columns = size(state.icn_computations, 2),
        icn_events = Tuple((; arity, events = length(state.icn_events[arity].events))
        for arity in sort!(collect(keys(state.icn_events)))),
        variable_marks = length(workspace.variable_marks),
        constraint_marks = length(workspace.constraint_marks),
        sequence_edit_columns = maximum(
            variable -> _sequence_edit_capacity(variable.domain), get_variables(model); init = 0)
    ))
end

"""
Return whether dictionary keys appear exactly as `1:maximum_id` in iteration order.
"""
function _has_dense_ids(collection, maximum_id)
    length(collection) == maximum_id || return false
    for (position, id) in enumerate(keys(collection))
        position == id || return false
    end
    return true
end

"""
Choose dense access only when both variable and constraint ids are contiguous in dictionary order; otherwise choose sparse lookup.
"""
function _state_indexing(model)
    dense = _has_dense_ids(get_variables(model), _max_vars(model)) &&
            _has_dense_ids(get_constraints(model), _max_cons(model))
    return dense ? DenseStateIndexing() : SparseStateIndexing()
end

# Dictionaries.Dictionary stores values contiguously and preserves its index order. Model ids
# are normally allocated as 1:n in that same order, so the dense policy can bypass hashing in
# the candidate loop while the sparse policy preserves dictionary semantics for future models
# with holes or reordered ids. Keep this low-level dependency isolated in these accessors.
"""
Read a stored value using the selected indexing policy. Dense access assumes the id matches storage position; sparse access raises on a missing key.
"""
@inline _state_value(values::Dictionary, id, ::DenseStateIndexing) = @inbounds getfield(
    values, :values)[id]
@inline _state_value(values::Dictionary, id, ::SparseStateIndexing) = values[id]

"""
Expose contiguous stored values for dense indexing or the dictionary itself for sparse indexing. Both are borrowed mutable containers.
"""
@inline _state_container(values::Dictionary, ::DenseStateIndexing) = getfield(
    values, :values)
@inline _state_container(values::Dictionary, ::SparseStateIndexing) = values
"""
Return the active assignment container appropriate to the state's indexing policy, without copying.
"""
@inline _state_assignment(state::_State) = _state_container(_values(state), state.indexing)

"""
Read a cached cost by id. Sparse lookup inserts a zero for a missing id; dense lookup assumes the id is a valid storage position.
"""
@inline _state_cost(values::Dictionary, id, ::DenseStateIndexing) = @inbounds getfield(
    values, :values)[id]
@inline _state_cost(values::Dictionary, id, ::SparseStateIndexing) = get!(values, id, 0.0)

"""
Replace a value using dense storage or sparse dictionary indexing, returning the assigned value. Does not synchronize other state caches.
"""
@inline function _state_value!(values::Dictionary, id, value, ::DenseStateIndexing)
    @inbounds getfield(values, :values)[id] = value
    return value
end
@inline function _state_value!(values::Dictionary, id, value, ::SparseStateIndexing)
    values[id] = value
    return value
end

_constraint_input(s::_State) = s.constraint_input
"""
Return a state's owned neighborhood scratch buffers, or allocate them for a configuration's value type and model ids.
"""
_neighborhood_workspace(s::_State) = s.neighborhood

function _neighborhood_workspace(config::Configuration{T}, model) where {T}
    NeighborhoodWorkspace(T, model)
end
"""
Return the state's stored invariant dictionary, or `nothing` when no incremental evaluators were found.
"""
_invariants(s::_State) = s.invariants
"""
Read the invariant associated with a constraint id using the state's indexing policy. Requires an initialized invariant dictionary.
"""
_invariant(s::_State, constraint) = _state_value(_invariants(s), constraint, s.indexing)
"""
Return whether the state was initialized with at least one evaluator advertising incremental support.
"""
_has_incremental(s::_State) = s.has_incremental

"""
Initialize invariants for every constraint when any evaluator supports incrementality. Reuse input scratch and pass each evaluator its trajectory-owned workspace. Return the dictionary and capability flag; evaluator failures propagate.
"""
function _constraint_invariants(model, configuration, external, input)
    has_incremental = any(
        constraint -> supports_incremental(constraint.f), get_constraints(model))
    has_incremental || return nothing, false

    built = map(pairs(get_constraints(model))) do (id, constraint)
        values = constraint_input!(input, constraint, get_values(configuration))
        return id => initialize_invariant(constraint.f, values;
            X = _constraint_workspace(constraint, external))
    end
    isempty(built) && return nothing, false

    invariant_type = _to_union(typeof(last(pair)) for pair in built)
    invariants = Dictionary{Int, invariant_type}()
    foreach(pair -> insert!(invariants, first(pair), last(pair)), built)
    return invariants, true
end

"""
    _cons_costs(s::S) where S <: Union{_State, AbstractSolver}

Access the constraints costs.
"""
_cons_costs(s::_State) = s.cons_costs

"""
    _vars_costs(s::S) where S <: Union{_State, AbstractSolver}

Access the variables costs.
"""
_vars_costs(s::_State) = s.vars_costs

"""
    _vars_costs(s::S) where S <: Union{_State, AbstractSolver}

Access the variables costs.
"""
_values(s::_State) = get_values(s)

"""
    _optimizing(s::S) where S <: Union{_State, AbstractSolver}

Check if `s` is in an optimizing state.
"""
_optimizing(s::_State) = s.optimizing
_optimizing(::EmptyState) = false

"""
    _cons_costs!(s::S, costs) where S <: Union{_State, AbstractSolver}

Set the constraints costs.
"""
_cons_costs!(s::_State, costs) = s.cons_costs = costs

"""
    _vars_costs!(s::S, costs) where S <: Union{_State, AbstractSolver}

Set the variables costs.
"""
_vars_costs!(s::_State, costs) = s.vars_costs = costs

"""
    _values!(s::S, values) where S <: Union{_State, AbstractSolver}

Set the variables values.
"""
_values!(s::_State{T}, values) where {T <: Number} = set_values!(s, values)

"""
    _optimizing!(s::S) where S <: Union{_State, AbstractSolver}

Set the solver `optimizing` status to `true`.
"""
_optimizing!(s::_State) = s.optimizing = true

"""
    _satisfying!(s::S) where S <: Union{_State, AbstractSolver}

Set the solver `optimizing` status to `false`.
"""
_satisfying!(s::_State) = s.optimizing = false

"""
    _cons_cost(s::S, c) where S <: Union{_State, AbstractSolver}

Return the cost of constraint `c`.
"""
_cons_cost(s::_State, c) = _state_cost(_cons_costs(s), c, s.indexing)

"""
    _var_cost(s::S, x) where S <: Union{_State, AbstractSolver}

Return the cost of variable `x`.
"""
_var_cost(s::_State, x) = _state_cost(_vars_costs(s), x, s.indexing)

"""
    _value(s::S, x) where S <: Union{_State, AbstractSolver}

Return the value of variable `x`.
"""
_value(s::_State, x) = _state_value(_values(s), x, s.indexing)

"""
    _cons_cost!(s::S, c, cost) where S <: Union{_State, AbstractSolver}

Set the `cost` of constraint `c`.
"""
_cons_cost!(s::_State, c, cost) = _state_value!(_cons_costs(s), c, cost, s.indexing)

"""
    _var_cost!(s::S, x, cost) where S <: Union{_State, AbstractSolver}

Set the `cost` of variable `x`.
"""
_var_cost!(s::_State, x, cost) = _state_value!(_vars_costs(s), x, cost, s.indexing)

"""
    _value!(s::S, x, val) where S <: Union{_State, AbstractSolver}

Set the value of variable `x` to `val`.
"""
_value!(s::_State, x, val) = _state_value!(_values(s), x, val, s.indexing)

"""
    _set!(s::S, x, val) where S <: Union{_State, AbstractSolver}

Set the value of variable `x` to `val`.
"""
_set!(s::_State, x, val) = set!(_values(s), x, val)

"""
    _set!(s::S, x, y) where S <: Union{_State, AbstractSolver}

Swap the values of variables `x` and `y`.
"""
function _swap_value!(s::_State, x, y)
    aux = _value(s, x)
    _value!(s, x, _value(s, y))
    return _value!(s, y, aux)
end

"""
Read the counter of consecutive iterations since the last recorded improvement.
"""
_last_improvement(s::_State) = s.last_improvement
"""
Increment the state's consecutive non-improvement counter.
"""
_inc_last_improvement!(s::_State) = s.last_improvement += 1
"""
Reset the state's consecutive non-improvement counter to zero.
"""
_reset_last_improvement!(s::_State) = s.last_improvement = 0

has_solution(s::_State) = is_solution(s.configuration)

"""
Set cached feasibility from approximate equality of `penalty` to zero, then cache zero for a feasible state or the supplied penalty otherwise. Does not change assignments or individual costs.
"""
function set_penalty!(s::_State, penalty)
    sat = penalty ≈ 0.0
    set_sat!(s, sat)
    return set_value!(s, sat ? 0.0 : penalty)
end

get_penalty(::EmptyState) = Inf

@testitem "State indexing selects dense access without changing dictionary APIs" default_imports=false begin
    import ConstraintDomains: domain
    import LocalSearchSolvers as LS
    import Test: @inferred, @test

    model = LS.model()
    foreach(_ -> LS.variable!(model, domain(1:3)), 1:3)
    LS.constraint!(model, (values; X) -> abs(sum(values) - 4), [1, 2, 3])
    solver = LS.solver(
        model; options = LS.Options(
            print_level = :silent,
            iteration = 1,
            process_threads_map = Dict(1 => 1)
        )
    )
    LS._init!(solver)

    @test solver.state.indexing isa LS.DenseStateIndexing
    @test LS._cons_costs(solver) isa LS.Dictionary
    @test LS._vars_costs(solver) isa LS.Dictionary
    @test LS._values(solver) isa LS.Dictionary

    state = LS._search_context(solver).state
    @test @inferred(LS._value(state, 2)) == LS._values(state)[2]
    @test @inferred(LS._cons_cost(state, 1)) == LS._cons_costs(state)[1]
    @test @inferred(LS._var_cost(state, 2)) == LS._vars_costs(state)[2]

    LS._value!(solver, 2, 3)
    LS._cons_cost!(solver, 1, 2.5)
    LS._var_cost!(solver, 2, 1.5)
    @test LS._values(solver)[2] == 3
    @test LS._cons_costs(solver)[1] == 2.5
    @test LS._vars_costs(solver)[2] == 1.5
end

@testitem "Sparse state indexing preserves keyed fallback semantics" default_imports=false begin
    import Dictionaries: Dictionary
    import LocalSearchSolvers as LS
    import Test: @test

    values = Dictionary([2, 4], [20, 40])
    indexing = LS.SparseStateIndexing()
    @test LS._state_value(values, 4, indexing) == 40
    LS._state_value!(values, 2, 21, indexing)
    @test values[2] == 21

    costs = Dictionary([2, 4], [2.0, 4.0])
    @test LS._state_cost(costs, 6, indexing) == 0.0
    @test costs[6] == 0.0
end

_search_scratch(previous, config, model) = _neighborhood_workspace(config, model)

# Only reuse internal scratch. Assignment, invariants, costs and published
# solutions must have independent lifetimes across successive solves.
function _search_scratch(previous::_State{T}, config::Configuration{T}, model) where {T}
    w = previous.neighborhood
    if length(w.constraint_marks) != _max_cons(model) ||
       length(w.variable_marks) != _max_vars(model)
        return _neighborhood_workspace(config, model)
    end
    fill!(w.constraint_marks, 0)
    fill!(w.variable_marks, 0)
    w.generation = w.variable_generation = zero(UInt32)
    empty!(w.affected_constraints)
    empty!(w.changes)
    empty!(w.moved_variables)
    empty!(w.moved_values)
    empty!(w.neighbor_variables)
    empty!(w.neighbor_values)
    empty!(w.worst_variables)
    empty!(w.best_values)
    empty!(w.best_swaps)
    empty!(w.restart_variables)
    empty!(w.edit_previous)
    empty!(w.edit_current)
    _reserve_continuous_neighbors!(w.neighbor_values, model)
    _reserve_sequence_edit_rows!(w.edit_previous, w.edit_current, model)
    return w
end
