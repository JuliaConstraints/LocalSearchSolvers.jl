const _XCSP3_REAL_MODEL_MAX_ROWS = 100_000
const _XCSP3_REAL_MODEL_MAX_BRANCHES = 10_000

struct _XCSP3RealRow
    terms::Vector{Tuple{Int, Rational{BigInt}}}
    upper::Rational{BigInt}
    strict::Bool
end

struct _XCSP3RealPenalty <: Function
    branches::Vector{Vector{_XCSP3RealRow}}
    arity::Int
end

function _xcsp3_real_number(value)
    value isa Bool && return nothing
    value isa Union{Integer, Rational, AbstractFloat} || return nothing
    value isa AbstractFloat && !isfinite(value) && return nothing
    try
        if value isa BigFloat
            # Convert at the value's own precision, not the task default.
            return setprecision(BigFloat, precision(value)) do
                Rational{BigInt}(value)
            end
        end
        return Rational{BigInt}(value)
    catch error
        error isa Union{InexactError, ArgumentError, OverflowError, DomainError} ||
            rethrow()
        return nothing
    end
end

function _xcsp3_real_point(values)
    point = Rational{BigInt}[]
    sizehint!(point, length(values))
    for value in values
        exact = _xcsp3_real_number(value)
        isnothing(exact) && return nothing
        push!(point, exact)
    end
    return point
end

# LS stores costs as Float64. Keep the exact zero decision above this boundary
# and never let a positive rational underflow to a feasible zero cost.
function _xcsp3_real_float(cost::Rational{BigInt})
    cost > 0 || return nextfloat(0.0)
    converted = try
        Float64(cost)
    catch error
        error isa Union{InexactError, ArgumentError, OverflowError, DomainError} ||
            rethrow()
        Inf
    end
    isnan(converted) && return nextfloat(0.0)
    isinf(converted) && return floatmax(Float64)
    return converted > 0.0 ? converted : nextfloat(0.0)
end

function (penalty::_XCSP3RealPenalty)(values; X = nothing)
    length(values) == penalty.arity || return 1.0
    point = _xcsp3_real_point(values)
    isnothing(point) && return 1.0
    best = nothing
    for branch in penalty.branches
        cost = zero(Rational{BigInt})
        satisfied = true
        for row in branch
            residual = -row.upper
            for (slot, coefficient) in row.terms
                residual += coefficient * point[slot]
            end
            violated = row.strict ? residual >= 0 : residual > 0
            if violated
                satisfied = false
                # A strict row violated at equality has zero residual but must
                # still contribute a strictly positive exact cost.
                cost += residual > 0 ? residual : one(residual)
            end
        end
        satisfied && return 0.0
        if isnothing(best) || cost < best
            best = cost
        end
    end
    return isnothing(best) ? 1.0 : _xcsp3_real_float(best)
end

function _xcsp3_real_scope(group)
    seen = Set{Int}()
    scope = Int[]
    for branch in group, row in branch, variable in keys(row.terms)
        if variable ∉ seen
            push!(seen, variable)
            push!(scope, variable)
        end
    end
    return sort!(scope)
end

function _xcsp3_real_penalty(group, scope)
    slots = Dict(variable => slot for (slot, variable) in enumerate(scope))
    branches = Vector{Vector{_XCSP3RealRow}}(undef, length(group))
    for (branch_index, branch) in enumerate(group)
        rows = Vector{_XCSP3RealRow}(undef, length(branch))
        for (row_index, row) in enumerate(branch)
            terms = Tuple{Int, Rational{BigInt}}[]
            sizehint!(terms, length(row.terms))
            for (variable, coefficient) in row.terms
                push!(terms, (slots[variable], convert(Rational{BigInt}, coefficient)))
            end
            rows[row_index] = _XCSP3RealRow(terms,
                convert(Rational{BigInt}, row.upper), row.strict)
        end
        branches[branch_index] = rows
    end
    return _XCSP3RealPenalty(branches, length(scope))
end

function _xcsp3_real_domain(domain)
    isempty(domain) && throw(ArgumentError("XCSP3 real domains must be nonempty"))
    (; Interval, Closed, Open) = LS.ConstraintDomains
    intervals = map(domain) do component
        lower, upper = component.lower, component.upper
        if isnothing(lower) || isnothing(upper)
            throw(ArgumentError("XCSP3 real LS models require finite interval bounds"))
        end
        if !isfinite(lower) || !isfinite(upper)
            throw(ArgumentError("XCSP3 real LS models require finite interval bounds"))
        end
        lower < upper ||
            (lower == upper && !component.open_lower && !component.open_upper) ||
            throw(ArgumentError("XCSP3 real LS models require nonempty intervals"))
        L = component.open_lower ? Open : Closed
        R = component.open_upper ? Open : Closed
        Interval{L, R}(lower, upper)
    end
    return LS.domain(intervals)
end

function _xcsp3_real_prepare(instance, max_variables)
    try
        return XCSP3._prepare_real(instance; max_variables,
            max_rows = _XCSP3_REAL_MODEL_MAX_ROWS,
            max_branches = _XCSP3_REAL_MODEL_MAX_BRANCHES,
            allow_piecewise_objective = false)
    catch error
        if error isa XCSP3._RealSearchLimit
            throw(ArgumentError("XCSP3 real $(error.status) budget exceeded; " *
                                "the native LS adapter accepts at most $(_XCSP3_REAL_MODEL_MAX_ROWS) rows " *
                                "and $(_XCSP3_REAL_MODEL_MAX_BRANCHES) branches"))
        end
        if error isa XCSP3._NonAffineReal
            throw(ArgumentError("unsupported non-affine XCSP3 real model: $(error.message)"))
        end
        rethrow()
    end
end

"""
    _real_model(instance::XCSP3.Instance; max_variables=10000, kind=:xcsp3, kwargs...)

Build a native LocalSearchSolvers satisfaction model for an XCSP3 `CSP` or
`NCSP` instance whose real constraints lower to XCSP3's exact affine rational
rows. Every expanded domain component must be nonempty and have two finite
endpoints. Open and closed endpoints are retained as `Rational{BigInt}`
intervals through `LS.ConstraintDomains`; no floating-point projection or
external solver is used.

Domain groups and source constraint groups are both posted. Consequently a
zero aggregate cost denotes exact feasibility of the supplied point, including
points outside a declared domain. Feasibility and branch selection are computed
with rational arithmetic before the search score is converted to `Float64`.
Positive scores are prevented from underflowing to zero. Invalid or nonfinite
values are infeasible.

Only satisfaction instances without objectives are accepted. Non-affine forms,
unbounded or empty domains, objectives/COP, and preparation budget exceedances
are rejected. Preparation is limited to 100000 rows and 10000 branches in
addition to `max_variables`; remaining keywords are forwarded to `LS.model`.
The search itself remains incomplete: failure to find a zero-cost point is not
an infeasibility proof.
"""
function _real_model(
        instance::XCSP3.Instance; max_variables = 10000, kind = :xcsp3, kwargs...)
    instance.type in ("CSP", "NCSP") || throw(ArgumentError(
        "the XCSP3 real LS adapter supports only CSP/NCSP satisfaction instances"))
    isempty(something(instance.objectives, ())) || throw(ArgumentError(
        "the XCSP3 real LS adapter does not support objectives"))
    source = _xcsp3_real_prepare(instance, max_variables)
    isempty(source.names) && throw(ArgumentError(
        "the XCSP3 real LS adapter requires at least one expanded variable"))

    # Validate and construct every domain before posting any constraints.
    domains = map(_xcsp3_real_domain, source.domains)
    model = LS.model(; kind, kwargs...)
    for domain in domains
        LS.variable!(model, domain)
    end
    for group in source.groups
        scope = _xcsp3_real_scope(group)
        # LS has no useful zero-arity search constraint. Constant rows ignore
        # this dummy scope; an empty branch collection remains always false.
        isempty(scope) && push!(scope, 1)
        LS.constraint!(model, _xcsp3_real_penalty(group, scope), scope)
    end
    return model
end
