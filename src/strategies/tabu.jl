"""
Interface for mutable variable-exclusion tables and their duration policies.
"""
abstract type TabuStrategy end

"Owned fixed-capacity pair slots used while the exclusion table compacts itself."
mutable struct TabuWorkspace
    entries::Vector{Pair{Int, Int}}
    used::Int
end
TabuWorkspace() = TabuWorkspace(Pair{Int, Int}[], 0)

"""
    EventTabu(local_tenure; selected_tenure=0, clock=:accepted)

Tabu durations counted in accepted moves or in proposals (`clock=:proposal`).
Unlike compatibility tabu, zero means no insertion. Rejected local minima and
plateaus can mark a variable without advancing the accepted-move clock.
"""
struct EventTabu{Clock} <: TabuStrategy
    tabu_tenure::Int
    pick_tenure::Int
    tabu_list::Dictionary{Int, Int}
    workspace::TabuWorkspace
end
function EventTabu{Clock}(local_tenure, selected_tenure, table) where {Clock}
    EventTabu{Clock}(local_tenure, selected_tenure, table, TabuWorkspace())
end
function EventTabu(local_tenure; selected_tenure = 0, clock = :accepted)
    local_tenure >= 0 && selected_tenure >= 0 ||
        throw(ArgumentError("negative tabu tenure"))
    clock in (:accepted, :proposal) ||
        throw(ArgumentError("tabu clock must be :accepted or :proposal"))
    return EventTabu{clock}(local_tenure, selected_tenure, Dictionary{Int, Int}())
end
"""
Read the configured local-minimum (`:tabu`) or selected-variable (`:pick`) duration. Missing selected tenure defaults to zero; unsupported kinds have no matching method.
"""
tenure(ts::EventTabu, ::Val{:pick}) = ts.pick_tenure
function insert_tabu!(ts::EventTabu, x, kind)
    duration = tenure(ts, kind)
    duration > 0 && set!(tabu_list(ts), x, duration)
    return nothing
end
"""
Decay exclusions according to their clock: ordinary/proposal-clock strategies tick for every event, accepted-clock EventTabu ticks only on `:accepted`.
"""
_advance_proposal_tabu!(ts, event) = decay_tabu!(ts)
function _advance_proposal_tabu!(ts::EventTabu{:accepted}, event)
    event === :accepted ? decay_tabu!(ts) : nothing
end
_advance_proposal_tabu!(ts::EventTabu{:proposal}, event) = decay_tabu!(ts)
export EventTabu

"""
Executable policy with no exclusion table: insertion, deletion and decay are no-ops and its tenures are zero.
"""
struct NoTabu <: TabuStrategy end

"""
Compatibility tabu policy using one local-minimum tenure. Selected-variable insertions are ignored; local-minimum insertions last at least one tick.
"""
struct KeenTabu <: TabuStrategy
    tabu_tenure::Int
    tabu_list::Dictionary{Int, Int}
    workspace::TabuWorkspace
end
KeenTabu(local_tenure, table) = KeenTabu(local_tenure, table, TabuWorkspace())

"""
Compatibility policy with distinct local-minimum and selected-variable tenures and an owned mutable exclusion table.
"""
struct WeakTabu <: TabuStrategy
    tabu_tenure::Int
    pick_tenure::Int
    tabu_list::Dictionary{Int, Int}
    workspace::TabuWorkspace
end
function WeakTabu(local_tenure, selected_tenure, table)
    WeakTabu(local_tenure, selected_tenure, table, TabuWorkspace())
end

_prepare_tabu_workspace!(strategy, variables) = nothing
function _prepare_tabu_workspace!(strategy::Union{KeenTabu, WeakTabu, EventTabu}, variables)
    workspace = strategy.workspace
    required = max(Int(variables), length(strategy.tabu_list))
    previous = length(workspace.entries)
    if previous < required
        resize!(workspace.entries, required)
        for index in (previous + 1):required
            workspace.entries[index] = 0 => 0
        end
    end
    return nothing
end
function _snapshot_tabu!(strategy::Union{KeenTabu, WeakTabu, EventTabu})
    table, workspace = strategy.tabu_list, strategy.workspace
    _prepare_tabu_workspace!(strategy, length(table))
    workspace.used = 0
    for entry in pairs(table)
        workspace.used += 1
        workspace.entries[workspace.used] = entry
    end
    return workspace
end

"""
Return `NoTabu()` without arguments, a one-tenure `KeenTabu`, or a two-tenure `WeakTabu` with an empty owned table. These compatibility constructors do not validate tenure signs.
"""
tabu() = NoTabu()
function tabu(tabu_tenure)
    tabu_list = Dictionary{Int, Int}()
    return KeenTabu(tabu_tenure, tabu_list)
end
function tabu(tabu_tenure, pick_tenure)
    tabu_list = Dictionary{Int, Int}()
    return WeakTabu(tabu_tenure, pick_tenure, tabu_list)
end

tenure(strategy, ::Val{:tabu}) = strategy.tabu_tenure
tenure(strategy::WeakTabu, ::Val{:pick}) = strategy.pick_tenure
tenure(::TabuStrategy, ::Val{:pick}) = zero(Int)
tenure(::NoTabu, ::Val{:tabu}) = zero(Int)
function tenure(strategy, field::Symbol)
    field === :tabu && return tenure(strategy, Val(:tabu))
    field === :pick && return tenure(strategy, Val(:pick))
    throw(MethodError(tenure, (strategy, field)))
end
tenure(strategy, field) = tenure(strategy, Val(field))

"""
    _tabu(s::S) where S <: Union{_State, AbstractSolver}

Access the list of tabu variables.
"""
tabu_list(ts) = ts.tabu_list
tabu_list(::NoTabu) = nothing

"""
    _tabu(s::S, x) where S <: Union{_State, AbstractSolver}

Return the tabu value of variable `x`.
"""
tabu_value(ts, x) = tabu_list(ts)[x]

"""
    _decrease_tabu!(s::S, x) where S <: Union{_State, AbstractSolver}

Decrement the tabu value of variable `x`.
"""
decrease_tabu!(ts, x) = tabu_list(ts)[x] -= 1
decrease_tabu!(::NoTabu, x) = nothing

"""
    _delete_tabu!(s::S, x) where S <: Union{_State, AbstractSolver}

Delete the tabu entry of variable `x`.
"""
delete_tabu!(ts, x) = delete!(tabu_list(ts), x)
delete_tabu!(::NoTabu, x) = nothing

"""
    _empty_tabu!(s::S) where S <: Union{_State, AbstractSolver}
Clear a strategy's mutable exclusion table through its public collection API. `NoTabu` is a no-op.
"""
empty_tabu!(ts) = empty!(tabu_list(ts))
function empty_tabu!(ts::Union{KeenTabu, WeakTabu, EventTabu})
    # Dictionary deletion may compact indices; visit the owned snapshot instead
    # of mutating an independently traversed index table. Retain allocated arrays.
    workspace = _snapshot_tabu!(ts)
    try
        for index in 1:(workspace.used)
            delete!(ts.tabu_list, first(workspace.entries[index]))
        end
    finally
        workspace.used = 0
    end
    return ts.tabu_list
end
empty_tabu!(::NoTabu) = nothing

"""
    _length_tabu!(s::S) where S <: Union{_State, AbstractSolver}

Return the length of the tabu list.
"""
length_tabu(ts) = length(tabu_list(ts))
length_tabu(::NoTabu) = 0

"""
    _insert_tabu!(s::S, x, tabu_time) where S <: Union{_State, AbstractSolver}

Insert the bariable `x` as tabu for `tabu_time`.
"""
function insert_tabu!(ts::KeenTabu, x, ::Val{:tabu})
    return set!(tabu_list(ts), x, max(1, tenure(ts, :tabu)))
end
insert_tabu!(::KeenTabu, x, ::Val) = nothing
insert_tabu!(ts::KeenTabu, x, kind::Symbol) = insert_tabu!(ts, x, Val(kind))
insert_tabu!(ts::WeakTabu, x, kind) = set!(tabu_list(ts), x, max(1, tenure(ts, kind)))
insert_tabu!(::NoTabu, x, kind) = nothing

@testitem "Tabu insertion renews an aspirated entry" default_imports=false begin
    import LocalSearchSolvers as LS
    import Test: @test

    strategy = LS.tabu(4, 2)
    LS.insert_tabu!(strategy, 3, :tabu)
    LS.decrease_tabu!(strategy, 3)
    LS.insert_tabu!(strategy, 3, :tabu)
    @test LS.tabu_value(strategy, 3) == 4
end

"""
    _decay_tabu!(s::S) where S <: Union{_State, AbstractSolver}

Decay the tabu list.
"""
function decay_tabu!(ts)
    return _decay_tabu_entries!(tabu_list(ts))
end
function decay_tabu!(ts::Union{KeenTabu, WeakTabu, EventTabu})
    workspace = _snapshot_tabu!(ts)
    try
        for index in 1:(workspace.used)
            variable, remaining = workspace.entries[index]
            remaining == 1 ? delete!(ts.tabu_list, variable) :
            (ts.tabu_list[variable] = remaining - 1)
        end
    finally
        workspace.used = 0
    end
    return nothing
end

"""
Remove entries at one remaining tick, then decrement the rest without deleting during dictionary traversal. The owned pair sequence avoids invalidation when Dictionary compacts its indices; zero/negative inputs are not validated.
"""
function _decay_tabu_entries!(table)
    # Preserve the generic collection protocol for external tabu strategies.
    for (variable, remaining) in collect(pairs(table))
        remaining == 1 ? delete!(table, variable) : (table[variable] = remaining - 1)
    end
    return nothing
end
decay_tabu!(::NoTabu) = nothing

@testitem "NoTabu is an executable strategy" default_imports=false begin
    import LocalSearchSolvers as LS
    import Test: @test

    strategy = LS.tabu()
    @test LS.tabu_list(strategy) === nothing
    @test LS.length_tabu(strategy) == 0
    @test LS.decay_tabu!(strategy) === nothing
    @test LS.empty_tabu!(strategy) === nothing
end
