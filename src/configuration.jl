"""
Mutable cached search result: feasibility flag, normalized score and assignment dictionary. The model constructor draws values and evaluates constraints, then uses the signed objective only for a feasible optimization model.
"""
mutable struct Configuration{T}
    solution::Bool
    value::Float64
    values::Dictionary{Int, T}
end

"""
Return the configuration's stored feasibility flag without evaluating its assignment.
"""
is_solution(c) = c.solution

"""
Return a configuration's cached score, or its stored value for a specified variable. Missing variable ids raise a dictionary lookup error.
"""
get_value(c) = c.value
"""
Return zero for a cached feasible configuration and its penalty otherwise. An empty solver state returns `Inf`; no callbacks are invoked.
"""
get_penalty(c) = is_solution(c) ? 0.0 : get_value(c)
"""
Return the stored assignment dictionary by reference. Mutating it directly does not synchronize solver cost or invariant caches.
"""
get_values(c) = c.values
get_value(c, x) = get_values(c)[x]

"""
Replace the configuration's cached score. Does not recompute constraints or change feasibility.
"""
set_value!(c, val) = c.value = val
"""
Replace the configuration's assignment dictionary by reference. The caller must separately synchronize feasibility, costs and invariants.
"""
set_values!(c, values) = c.values = values
"""
Replace the configuration's cached feasibility flag without changing its assignment or score.
"""
set_sat!(c, b) = c.solution = b

"""
Evaluate a model's constraint cost for the given assignment or configuration. User evaluator failures propagate.
"""
compute_cost(m::_Model, config::Configuration) = compute_costs(
    m, get_values(config), nothing)
"""
Re-evaluate a configuration's constraint cost and replace its score. This operation does not update its feasibility flag or apply objective normalization.
"""
compute_cost!(m::_Model, config::Configuration) = set_value!(
    config, compute_cost(m, config))

Configuration(m::_Model, X) = _draw_configuration(m, X, nothing)

# The same borrowed input vector serves the initial cost and all subsequent
# evaluations. Fall back to the original path when assignment types change.
function _draw_configuration(m::_Model, X, input)
    values = draw(m)
    val = if input isa Vector{eltype(values)}
        sum(c -> compute_cost(c, values, X, input), get_constraints(m); init = 0.0)
    else
        compute_costs(m, values, X)
    end
    sol = val ≈ 0.0
    opt = sol && !is_sat(m)
    return Configuration(sol, opt ? sense(m) * compute_objective(m, values) : val, values)
end
