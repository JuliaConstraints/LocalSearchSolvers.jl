
"""
Typed runtime-depth schedule used by a neighborhood family.
"""
struct DepthSchedule{D <: Tuple}
    depths::D

    function DepthSchedule(depths::D) where {D <: Tuple}
        isempty(depths) && throw(ArgumentError("a depth schedule cannot be empty"))
        all(depth -> depth isa Integer && depth >= 0, depths) ||
            throw(ArgumentError("neighborhood depths must be non-negative integers"))
        return new{D}(depths)
    end
end

DepthSchedule(depths::Integer...) = DepthSchedule(map(Int, depths))

"""
Original assignment neighborhood followed by one-hop swaps when needed.
"""
compatibility_depths() = DepthSchedule(0, 1)

Base.iterate(schedule::DepthSchedule) = iterate(schedule.depths)
Base.iterate(schedule::DepthSchedule, state) = iterate(schedule.depths, state)
"""
Return a depth schedule's stored tuple length, or a variable's domain length. Domain implementations determine whether cardinality is exact or representable.
"""
Base.length(schedule::DepthSchedule) = length(schedule.depths)

function _continuous_interval_limits(interval)
    lower, upper = first(interval), last(interval)
    lower isa AbstractFloat && upper isa AbstractFloat && isfinite(lower) &&
        isfinite(upper) ||
        throw(ArgumentError("continuous search requires finite interval bounds"))
    return lower in interval ? lower : nextfloat(_open_continuous_endpoint(lower, upper)),
    upper in interval ? upper : prevfloat(_open_continuous_endpoint(upper, lower))
end

_open_continuous_endpoint(endpoint, other) = endpoint
function _open_continuous_endpoint(endpoint::BigFloat, other::BigFloat)
    bits = max(precision(BigFloat), precision(endpoint), precision(other))
    return precision(endpoint) == bits ? endpoint : BigFloat(endpoint; precision = bits)
end

function _check_proposal_domain(domain::ConstraintDomains.Intervals{T}) where {T <:
                                                                               AbstractFloat}
    has_value = false
    for interval in ConstraintDomains.get_domain(domain)
        lower, upper = _continuous_interval_limits(interval)
        has_value |= lower <= upper
    end
    has_value ||
        throw(ArgumentError("continuous proposal domains require a representable value"))
    return nothing
end

function _check_proposal_domain(domain::ConstraintDomains.Intervals{<:Rational})
    has_value = false
    for interval in ConstraintDomains.get_domain(domain)
        has_value |= ConstraintDomains._rational_interval_has_value(interval)
    end
    has_value ||
        throw(ArgumentError("continuous proposal domains require a representable value"))
    return nothing
end

_continuous_midpoint(a, b) = signbit(a) == signbit(b) ? a + (b - a) / 2 : (a + b) / 2

function _sample_continuous_component(rng, lower::T, upper::T) where {T <: AbstractFloat}
    lower == upper && return lower
    weight = rand(rng, T)
    return clamp((one(T) - weight) * lower + weight * upper, lower, upper)
end

function _sample_initial_component(rng, lower, upper)
    _sample_continuous_component(rng, lower, upper)
end
function _sample_initial_component(rng, lower::BigFloat, upper::BigFloat)
    # BigFloat arithmetic uses the task precision, which can be below either bound's.
    return setprecision(
        BigFloat, max(precision(BigFloat), precision(lower), precision(upper))) do
        _sample_continuous_component(rng, lower, upper)
    end
end

function _draw_continuous_domain(
        rng, domain::ConstraintDomains.Intervals{T}) where {T <: AbstractFloat}
    available = 0
    selected = (zero(T), zero(T))
    for interval in ConstraintDomains.get_domain(domain)
        lower, upper = _continuous_interval_limits(interval)
        lower <= upper || continue
        available += 1
        if available == 1 || rand(rng, 1:available) == 1
            selected = (lower, upper)
        end
    end
    available > 0 ||
        throw(ArgumentError("continuous search requires a representable value"))
    return _sample_initial_component(rng, selected...)
end

function _push_continuous_candidate!(values, candidate, old, interval)
    candidate != old && candidate in interval && candidate ∉ values &&
        push!(values, candidate)
    return nothing
end

function _continuous_neighbors!(
        values, domain::ConstraintDomains.Intervals{T}, old, rng) where {T <: AbstractFloat}
    empty!(values)
    center = convert(T, old)
    for interval in ConstraintDomains.get_domain(domain)
        lower, upper = _continuous_interval_limits(interval)
        lower <= upper || continue
        _interval_neighbors!(values, interval, center, lower, upper, rng)
    end
    return values
end

function _interval_neighbors!(values, interval, center, lower, upper, rng)
    _refine_interval_neighbors!(values, interval, center, lower, upper, rng)
end

function _interval_neighbors!(
        values, interval, center::BigFloat, lower::BigFloat, upper::BigFloat, rng)
    bits = max(precision(BigFloat), precision(center), precision(lower), precision(upper))
    return setprecision(BigFloat, bits) do
        _refine_interval_neighbors!(values, interval, center, lower, upper, rng)
    end
end

_continuous_refinement_steps(::Type{T}) where {T <: AbstractFloat} = min(40, precision(T))
_continuous_refinement_steps(::Type{BigFloat}) = 40

function _refine_interval_neighbors!(
        values, interval, center::T, lower, upper, rng) where {T <: AbstractFloat}
    _push_continuous_candidate!(values, lower, center, interval)
    lower == upper && return nothing
    _push_continuous_candidate!(values, upper, center, interval)
    _push_continuous_candidate!(
        values, _continuous_midpoint(lower, upper), center, interval)
    _push_continuous_candidate!(
        values, _sample_continuous_component(rng, lower, upper), center, interval)
    center in interval || return nothing
    for edge in (lower, upper)
        candidate = edge
        for _ in 1:_continuous_refinement_steps(T)
            refined = _continuous_midpoint(center, candidate)
            (refined == center || refined == candidate) && break
            _push_continuous_candidate!(values, refined, center, interval)
            candidate = refined
        end
    end
    return nothing
end

function _continuous_neighbors!(values, domain::ContinuousDomain, old, rng)
    empty!(values)
    for _ in 1:32
        _push_continuous_candidate!(values, rand(rng, domain), old, domain)
    end
    return values
end

function _continuous_neighbors!(values, domain::ConstraintDomains.Intervals{Rational{T}},
        old, rng) where {T <: Integer}
    empty!(values)
    for (index, interval) in enumerate(ConstraintDomains.get_domain(domain))
        ConstraintDomains._rational_interval_has_value(interval) || continue
        lower, upper = ConstraintDomains._finite_rational_bounds(interval)
        for endpoint in (lower, upper)
            _push_continuous_candidate!(values, endpoint, old, interval)
        end
        midpoint = (Rational{BigInt}(lower) + Rational{BigInt}(upper)) / 2
        candidate = ConstraintDomains._bounded_rational(T, midpoint)
        candidate === nothing ||
            _push_continuous_candidate!(values, candidate, old, interval)
        _push_continuous_candidate!(values, rand(rng, domain, index), old, interval)
    end
    return values
end

_continuous_neighbor_capacity(domain) = 0
_continuous_neighbor_capacity(::ContinuousDomain) = 32
function _continuous_neighbor_capacity(domain::ConstraintDomains.Intervals{<:Rational})
    4length(ConstraintDomains.get_domain(domain))
end
function _continuous_neighbor_capacity(domain::ConstraintDomains.Intervals{T}) where {T <:
                                                                                      AbstractFloat}
    # At most two endpoints, a midpoint, a sample and two refinement chains.
    return length(ConstraintDomains.get_domain(domain)) *
           (4 + 2 * _continuous_refinement_steps(T))
end

"""
Only changes of one variable's value; positive depths are intentionally unsupported.
"""
struct AssignmentNeighborhood <: AbstractNeighborhoodGenerator end
function generate_moves(::AssignmentNeighborhood, request::NeighborhoodRequest)
    return generate_moves(AssignSwapNeighborhood(), request, Val(:assignment))
end
export AssignmentNeighborhood
