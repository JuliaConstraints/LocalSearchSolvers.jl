"""
    Constraint{F <: Function}

Structure to store a penalty function and the variables it constrains.
"""
struct Constraint{F <: Function} <: FunctionContainer
    f::F
    vars::Vector{Int}
    positions::Dict{Int, Int}
end

"""
Callable wrapper for an evaluator that does not explicitly implement the `X` scratch keyword. Calling the adapter ignores `X` and invokes the wrapped evaluator with values alone.
"""
struct WorkspaceAdapter{F <: Function} <: Function
    evaluator::F
end

(adapter::WorkspaceAdapter)(values; X = nothing) = adapter.evaluator(values)

"""Bound compiled ICN evaluator retaining its declared scratch kind and width."""
struct CompiledCompositionPenalty{Kind, F <: Function, P <: NamedTuple} <: Function
    evaluator::F
    parameters::P
    columns::Int
end

function (penalty::CompiledCompositionPenalty{Kind})(values; X = nothing) where {Kind}
    if Kind === :none
        return penalty.evaluator(values; penalty.parameters...)
    elseif Kind === :events
        workspace = X isa CompositionalNetworks.EventProfileWorkspace ? X : nothing
        return penalty.evaluator(values; X = workspace, penalty.parameters...)
    elseif Kind === :matrix &&
           (!(X isa AbstractMatrix) || size(X, 1) < length(values) ||
            size(X, 2) < penalty.columns)
        # Preserve opaque callbacks' historical dimensions in a mixed model.
        return penalty.evaluator(values; penalty.parameters...)
    end
    return penalty.evaluator(values; X, penalty.parameters...)
end

_workspace_kind(::Function) = :unknown
_workspace_kind(::WorkspaceAdapter) = :none
_workspace_kind(::CompiledCompositionPenalty{Kind}) where {Kind} = Kind

const ICNEventWorkspace = CompositionalNetworks.EventProfileWorkspace{Vector{Tuple{
    Float64, Float64}}}

"""Short-lived view of one trajectory's ICN buffers, selected before invoking each evaluator."""
struct ICNWorkspace
    matrix::Matrix{Float64}
    events::Dict{Int, ICNEventWorkspace}
end

_constraint_workspace(::Constraint, workspace) = workspace
function _constraint_workspace(constraint::Constraint, workspace::ICNWorkspace)
    _evaluator_workspace(constraint.f, length(constraint.vars), workspace)
end
_evaluator_workspace(::Function, arity, workspace::ICNWorkspace) = workspace.matrix
function _evaluator_workspace(
        ::CompiledCompositionPenalty{:events}, arity, workspace::ICNWorkspace)
    workspace.events[arity]
end

function apply(constraint::Constraint, values, workspace::ICNWorkspace)
    apply(constraint, values, _constraint_workspace(constraint, workspace))
end
"""
Forward incremental-support discovery to the adapter's wrapped evaluator.
"""
Constraints.supports_incremental(adapter::WorkspaceAdapter) = supports_incremental(adapter.evaluator)

"""
Initialize the wrapped evaluator's invariant while discarding the adapter's `X` scratch argument and forwarding the remaining keyword parameters.
"""
function Constraints.initialize_invariant(
        adapter::WorkspaceAdapter, values; X = nothing, parameters...)
    return initialize_invariant(adapter.evaluator, values; parameters...)
end

function Constraint(F, c::Constraint{F2}) where {F2 <: Function}
    return Constraint{F}(c.f, c.vars, c.positions)
end

function Constraint(f::F, vars::Vector{Int}) where {F <: Function}
    positions = Dict(variable => position for (position, variable) in pairs(vars))
    return Constraint{F}(f, vars, positions)
end

"""
    _get_vars(c::Constraint)

Returns the variables constrained by `c`.
"""
_get_vars(c::Constraint) = c.vars

"""
    _add!(c::Constraint, x)

Add the variable of indice `x` to `c`.
"""
function _add!(c::Constraint, x)
    push!(c.vars, x)
    c.positions[x] = length(c.vars)
    return c
end

"""
    _delete!(c::Constraint, x::Int)

Delete `x` from `c`.
"""
function _delete!(c::Constraint, x)
    position = findfirst(==(x), c.vars)
    isnothing(position) && return c
    deleteat!(c.vars, position)
    delete!(c.positions, x)
    for index in position:length(c.vars)
        c.positions[c.vars[index]] = index
    end
    return c
end

"""
    _length(c::Constraint)

Return the number of constrained variables by `c`.
"""
_length(c::Constraint) = length(c.vars)

"""
    var::Int ∈ c::Constraint
"""
Base.in(var::Int, c::Constraint) = var ∈ c.vars

"""
Build a constraint with collected variable ids and their positional lookup. Wrap evaluators lacking an explicit `X` keyword so calls ignore scratch; repeated ids remain in the ordered scope.
"""
_accepts_workspace(f) = hasmethod(f, Tuple{Any}, (:X,)) &&
                        !hasmethod(f, Tuple{Any}, (:do_not_use_this_kwarg_name,))

function constraint(f, vars)
    g = _accepts_workspace(f) ? f : WorkspaceAdapter(f)
    return Constraint(g, collect(Int == Int32 ? map(Int, vars) : vars))
end

function constraint(compiled::CompositionalNetworks.Composition, vars; parameters...)
    haskey(parameters, :X) &&
        throw(ArgumentError("the search trajectory owns the X workspace"))
    evaluator = CompositionalNetworks.composition(compiled)
    kind, columns = :unknown, 0
    if isdefined(CompositionalNetworks, :composition_workspace_requirements)
        requirement = CompositionalNetworks.composition_workspace_requirements(
            compiled, length(vars))
        kind, columns = requirement.kind, requirement.columns
    end
    kind === :unknown && !_accepts_workspace(evaluator) && (kind = :none)
    bound = (; parameters...)
    penalty = CompiledCompositionPenalty{kind, typeof(evaluator), typeof(bound)}(
        evaluator, bound, columns)
    return Constraint(penalty, collect(Int == Int32 ? map(Int, vars) : vars))
end
