"""A surrogate guides the search while the original predicate decides feasibility."""
struct GuardedPenalty{F, C, P} <: Function
    evaluator::F
    predicate::C
    parameters::P
    columns::Int
end

function (g::GuardedPenalty)(values; X = nothing)
    g.predicate(values; g.parameters...) && return 0.0
    score = g.evaluator(values; X)
    isfinite(score) && score >= 0 || throw(DomainError(score, "invalid penalty"))
    return iszero(score) ? 1.0 : score
end

_workspace_kind(g::GuardedPenalty) = _workspace_kind(g.evaluator)
function _evaluator_workspace(g::GuardedPenalty, n, w::ICNWorkspace)
    _evaluator_workspace(g.evaluator, n, w)
end

function _selected_constraint(m::_Model, id, vars, parameters;
        profile = nothing, variant = id, domain_kind = :any)
    if isnothing(m.penalties)
        isnothing(profile) || throw(ArgumentError("profile requires a penalty library"))
        return nothing
    end
    parameters = _normalized_constraint_parameters(id, parameters)
    entry = Constraints.select_penalty(m.penalties, id; arity = length(vars),
        signature = keys(parameters), name = profile, policy = m.penalty_policy,
        variant, domain = domain_kind, evaluations = m.penalty_evaluations)
    isnothing(entry) && return nothing
    reason = !isnothing(profile) ? :explicit :
             isnothing(m.penalty_policy) ? :preferred : :policy
    trace = (; reason, candidate = entry.candidate, variant, domain = domain_kind,
        arity = length(vars), signature = entry.signature, evaluations = m.penalty_evaluations,
        decision = get(entry, :decision, nothing))
    f = entry.evaluator
    if f isa CompositionalNetworks.DecodedPrimitiveICN{:wired_graph}
        bound_primitive = let primitive = CompositionalNetworks.prepare_primitive(f),
            params = parameters

            values -> primitive(values; params...)
        end
        selected = constraint(bound_primitive, vars)
    elseif f isa CompositionalNetworks.Composition
        selected = constraint(f, vars; parameters...)
    else
        f isa Constraints.PenaltyProfile && (f = Constraints.penalty_f(f))
        bound = if isempty(parameters)
            f
        elseif entry.evaluator isa Constraints.PenaltyProfile || _accepts_workspace(f)
            Constraints.bind_penalty(f; parameters...)
        else
            let callback = f, params = parameters
                values -> callback(values; params...)
            end
        end
        selected = constraint(bound, vars)
    end
    entry.candidate.exactness === :exact &&
        entry.evaluator isa Constraints.PenaltyProfile && return (; selected, trace)
    evaluator = selected.f
    columns = _workspace_kind(evaluator) === :matrix ? evaluator.columns : 0
    guarded = GuardedPenalty(evaluator, Constraints.concept(id), parameters, columns)
    return (; selected = Constraint(guarded, selected.vars), trace)
end

function _penalty_parameter_empty(value)
    isnothing(value) ||
        (value isa Union{AbstractArray, Tuple, AbstractSet} && isempty(value))
end

function _normalized_constraint_parameters(id, parameters)
    key = id === :all_different ? :vals : id === :sum ? :pair_vars : nothing
    isnothing(key) && return parameters
    haskey(parameters, key) || return parameters
    _penalty_parameter_empty(parameters[key]) || return parameters
    names = Tuple(name for name in keys(parameters) if name != key)
    return NamedTuple{names}(Tuple(parameters[name] for name in names))
end

"""
    constraint!(m, id::Symbol, vars; profile=nothing, variant=id, domain_kind=:any, parameters...)

Resolve a penalty once when posting a semantic constraint. Without a matching
preference, use the standard penalty. An explicit profile must be compatible.
`all_different` accepts optional `vals`; `sum` accepts `op`, `val` and optional
`pair_vars`. Empty optional collections are omitted before selection and binding.
"""
function constraint!(m::_Model, id::Symbol, vars::AbstractVector{<:Number};
        profile = nothing, variant = id, domain_kind = :any, parameters...)
    bound_parameters = _normalized_constraint_parameters(id, (; parameters...))
    selected = _selected_constraint(
        m, id, vars, bound_parameters; profile, variant, domain_kind)
    if isnothing(selected)
        f = Constraints.penalty_f(Constraints.USUAL_CONSTRAINTS[id])
        return constraint!(m,
            isempty(bound_parameters) ? f :
            Constraints.bind_penalty(f; bound_parameters...),
            vars)
    end
    return _post_selected!(m, selected)
end

function _post_selected!(m, choice)
    add!(m, choice.selected)
    index = _max_cons(m)
    m.penalty_trace[index] = choice.trace
    return index
end

"""Return the preparation decision for a library-selected constraint, or nothing for a native default."""
penalty_selection(m::_Model, index::Integer) = isnothing(m.penalty_trace) ? nothing :
                                               get(m.penalty_trace, index, nothing)
