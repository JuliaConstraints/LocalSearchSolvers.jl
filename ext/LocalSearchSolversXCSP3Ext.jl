module LocalSearchSolversXCSP3Ext

import XCSP3
import LocalSearchSolvers as LS

const _XCSP3_OPERATORS = Dict{Symbol, Function}(
    :eq => (==),
    :ne => (!=),
    :lt => (<),
    :le => (<=),
    :gt => (>),
    :ge => (>=)
)

# Read-only assignment borrowed for one evaluation. Only the static name index
# survives preparation. No candidate vector is retained or copied here.
struct AssignmentView{T, V} <: AbstractDict{String, T}
    positions::Dict{String, Int}
    values::V
end
function AssignmentView(positions::Dict{String, Int}, values::AbstractVector{T}) where {T}
    AssignmentView{T, typeof(values)}(positions, values)
end
function AssignmentView(positions::Dict{String, Int}, values)
    AssignmentView{Any, typeof(values)}(positions, values)
end
Base.length(a::AssignmentView) = length(a.positions)
Base.haskey(a::AssignmentView, key) = haskey(a.positions, key)
Base.getindex(a::AssignmentView, key) = a.values[a.positions[key]]
function Base.get(a::AssignmentView, key, default)
    i = get(a.positions, key, 0)
    return iszero(i) ? default : a.values[i]
end
function Base.iterate(a::AssignmentView, state...)
    item = iterate(a.positions, state...)
    isnothing(item) && return nothing
    ((name, index), next) = item
    return (name => a.values[index], next)
end

"""An exact XCSP3 predicate using the scope prepared by the parser."""
struct XCSP3Predicate{A} <: Function
    accepts::A
    positions::Dict{String, Int}
end

function (predicate::XCSP3Predicate)(values; X = nothing)
    length(values) == length(predicate.positions) ||
        throw(DimensionMismatch("XCSP3 predicate scope and assignment differ"))
    return predicate.accepts(AssignmentView(predicate.positions, values)) ? 0.0 : 1.0
end

struct XCSP3Objective{O} <: Function
    objective::O
    instance::XCSP3.Instance
    positions::Dict{String, Int}
end

function (evaluator::XCSP3Objective)(values; X = nothing)
    return XCSP3.objective_value(
        evaluator.objective, AssignmentView(evaluator.positions, values);
        instance = evaluator.instance)
end

function _plain_core(constraint)
    constraint isa XCSP3.CoreConstraint &&
        !hasproperty(constraint.arguments, :element) &&
        all(name -> name in ("id", "class"), keys(constraint.attributes))
end

function _variable_names(items, positions)
    items isa Union{AbstractVector, Tuple} || return nothing
    names = String[]
    for item in items
        item isa AbstractString || return nothing
        name = String(item)
        haskey(positions, name) || return nothing
        push!(names, name)
    end
    return names
end

function _simple_scope(arguments, positions)
    hasproperty(arguments, :list) || return nothing
    for key in (:lists, :matrix, :expressions)
        hasproperty(arguments, key) || continue
        value = getproperty(arguments, key)
        if !isnothing(value) && !(value isa Union{AbstractVector, Tuple} && isempty(value))
            return nothing
        end
    end
    return _variable_names(arguments.list, positions)
end

function _integer_vector(values)
    values isa Union{AbstractVector, Tuple} || return nothing
    collected = collect(values)
    all(value -> value isa Integer, collected) || return nothing
    if all(value -> typemin(Int) <= value <= typemax(Int), collected)
        return Int[Int(value) for value in collected]
    end
    return BigInt[BigInt(value) for value in collected]
end

function _native_all_different(constraint, positions)
    _plain_core(constraint) && constraint.semantic === :all_different || return nothing
    names = _simple_scope(constraint.arguments, positions)
    isnothing(names) && return nothing
    arguments = constraint.arguments
    vals = nothing
    if hasproperty(arguments, :except) && !isnothing(arguments.except)
        vals = _integer_vector(arguments.except)
        isnothing(vals) && return nothing
    end
    return (; vars = [positions[name] for name in names], vals)
end

function _native_sum(constraint, positions)
    _plain_core(constraint) && constraint.semantic === :sum || return nothing
    names = _simple_scope(constraint.arguments, positions)
    isnothing(names) && return nothing
    arguments = constraint.arguments
    hasproperty(arguments, :condition) || return nothing
    condition = arguments.condition
    condition isa NamedTuple && hasproperty(condition, :operator) &&
        hasproperty(condition, :target) || return nothing
    op = get(_XCSP3_OPERATORS, condition.operator, nothing)
    isnothing(op) && return nothing
    condition.target isa Integer || return nothing
    coefficients = nothing
    if hasproperty(arguments, :coeffs) && !isnothing(arguments.coeffs)
        coefficients = _integer_vector(arguments.coeffs)
        isnothing(coefficients) && return nothing
        length(coefficients) == length(names) || return nothing
    end
    return (; vars = [positions[name] for name in names], op,
        val = condition.target, pair_vars = coefficients)
end

function _post_predicate!(m, relation, plan)
    # The predicate itself resolves repeated mentions through the same position.
    scope = Int[relation.scope...]
    positions = Dict{String, Int}(plan.variables[i] => j for (j, i) in enumerate(scope))
    LS.constraint!(m, XCSP3Predicate(relation.accepts, positions), scope)
    return nothing
end

function _objective_sense(objective)
    objective isa XCSP3.MinimizeObjective && return :min
    objective isa XCSP3.MaximizeObjective && return :max
    if objective isa XCSP3.GenericObjective
        objective.sense === :minimize && return :min
        objective.sense === :maximize && return :max
    end
    throw(ArgumentError("unsupported XCSP3 objective sense"))
end

function _common_objective_sense(objectives)
    isempty(objectives) && return nothing
    senses = map(_objective_sense, objectives)
    first_sense = first(senses)
    all(sense -> sense == first_sense, senses) || throw(ArgumentError(
        "LocalSearchSolvers has one global objective sense; mixed XCSP3 senses are unsupported"))
    return first_sense
end

function _objective_name(objective, index)
    hasproperty(objective, :id) || return "o$index"
    id = objective.id
    return isnothing(id) || isempty(string(id)) ? "o$index" : string(id)
end

function _common_domain_values(values)
    as_int = all(domain -> all(value -> typemin(Int) <= value <= typemax(Int), domain),
        values)
    return [as_int ? Int[Int(value) for value in domain] :
            BigInt[BigInt(value) for value in domain] for domain in values]
end

include("xcsp3_real.jl")

"""
    LocalSearchSolvers.model(instance::XCSP3.Instance; kwargs...)

Build a native model without MOI, JuMP, CBLS or CPE. Bounded affine real
satisfaction models use an exact feasibility check and accept open endpoints.
For finite integer models, simple
scalar `allDifferent` and `sum` constraints use the semantic LS penalty API;
all other forms use predicates prepared by XCSP3. `max_domain_values` and
`max_variables` bound domain storage. No Cartesian product is built. An optional `max_assignments` limits its size. The remaining keywords go to
`LocalSearchSolvers.model` (including `penalties` and `penalty_policy`).
"""
function LS.model(instance::XCSP3.Instance;
        max_assignments::Union{Nothing, Integer} = nothing, max_variables::Integer = 10_000,
        max_domain_values::Integer = 1_000_000,
        kind = :xcsp3, kwargs...)
    XCSP3._has_real_variables(instance) &&
        return _real_model(instance; max_variables, kind, kwargs...)
    objectives = something(instance.objectives, ())
    objective_sense = _common_objective_sense(objectives)
    plan = XCSP3.prepare_integer_relations(instance;
        max_assignments, max_variables, max_domain_values)
    m = LS.model(; kind, kwargs...)
    positions = Dict(name => index for (index, name) in enumerate(plan.variables))
    for values in _common_domain_values(plan.values)
        LS.variable!(m, LS.arbitrary_domain(values))
    end

    relations = plan.local_relations()
    length(relations) == length(plan.constraints) || throw(ArgumentError(
        "XCSP3 prepared relations do not align with posted constraints"))
    for (constraint, relation) in zip(plan.constraints, relations)
        native = constraint isa XCSP3.CoreConstraint &&
                 constraint.semantic === :all_different ?
                 _native_all_different(constraint, positions) :
                 constraint isa XCSP3.CoreConstraint && constraint.semantic === :sum ?
                 _native_sum(constraint, positions) : nothing
        if isnothing(native)
            _post_predicate!(m, relation, plan)
        elseif constraint.semantic === :all_different
            if isnothing(native.vals) || isempty(native.vals)
                LS.constraint!(m, :all_different, native.vars)
            else
                LS.constraint!(m, :all_different, native.vars; vals = native.vals)
            end
        elseif isnothing(native.pair_vars) || isempty(native.pair_vars)
            LS.constraint!(m, :sum, native.vars; op = native.op, val = native.val)
        else
            LS.constraint!(m, :sum, native.vars; op = native.op, val = native.val,
                pair_vars = native.pair_vars)
        end
    end

    if objective_sense === :min
        LS.sense!(m, Val(:min))
    elseif objective_sense === :max
        LS.sense!(m, Val(:max))
    end
    for (index, objective) in enumerate(objectives)
        evaluator = XCSP3Objective(objective, instance, positions)
        LS.add!(m, LS.objective(evaluator, _objective_name(objective, index)))
    end
    return m
end

end
