module LocalSearchSolversMetaStrategistExt
import LocalSearchSolvers as LS
import MetaStrategist as MS
import Random

"""
Prepared phase callable assigning its retained value to one symbolic binding key. Invoking it mutates the bindings dictionary and returns `nothing`.
"""
struct BindComponent{K, V}
    value::V
end
(b::BindComponent{K})(bindings) where {K} = (bindings[K] = b.value; nothing)
"""
Return a fresh MetaStrategist phase catalog and compatibility profile describing selection, neighborhood, depth, acceptance, tabu and restart. Restart binds to the exact tabu instance created by the same unit.
"""
function LS.strategy_catalog()
    c = MS.PhaseCatalog()
    function add(role, impl, f; kw...)
        MS.register_phase!(c, MS.PhaseDefinition(role, impl, f; writes = (role,), kw...))
    end
    add(:selection,
        :worst,
        (p, m) -> BindComponent{:selection, LS.WorstVariableSelector}(LS.WorstVariableSelector()))
    add(
        :neighborhood,
        :assign_swap,
        (p, m) -> BindComponent{:neighborhood, LS.AssignSwapNeighborhood}(LS.AssignSwapNeighborhood())
    )
    add(:depth, :fixed, (p, m) -> begin
        x = LS.DepthSchedule(p.values...)
        BindComponent{:depth, typeof(x)}(x)
    end)
    add(
        :acceptance,
        :best_improving,
        (p, m) -> BindComponent{:acceptance, LS.BestImprovingAcceptance}(LS.BestImprovingAcceptance())
    )
    add(:tabu, :keen,
        (p, m) -> begin
            tenure = get(p, :tenure, min(LS.length_vars(m) ÷ 2, 10))
            x = LS.tabu(tenure, get(p, :pick, tenure ÷ 2))
            BindComponent{:tabu, typeof(x)}(x)
        end)
    # The restart phase reads the exact tabu created by this unit, preserving its alias.
    add(:restart,
        :universal,
        (p, m) -> bindings -> begin
            bindings[:restart] = LS.restart(bindings[:tabu], Val(:universal))
            nothing
        end;
        dependencies = (:tabu,),
        reads = (:tabu,))
    defaults = Dict(
        :selection => MS.PhaseChoice(:worst), :neighborhood => MS.PhaseChoice(:assign_swap),
        :depth => MS.PhaseChoice(:fixed; values = (0, 1)), :acceptance => MS.PhaseChoice(:best_improving),
        :tabu => MS.PhaseChoice(:keen), :restart => MS.PhaseChoice(:universal))
    return c, MS.StrategyProfile(:cbls_compatibility, "1", defaults)
end
"""
Prepare and execute a resolved component IR into fresh bindings, requiring exactly the six MetaStrategy components. Return their bound strategy with semantic-plan/source provenance; invalid binding sets raise `ArgumentError`.
"""
function LS.materialize_strategy(
        ir::MS.ExecutionIR, model; mode = :generated, budget = MS.default_preparation_service()
)
    prepared = MS.prepare_strategy(ir, model; mode, budget)
    bindings = Dict{Symbol, Any}()
    MS.execute!(prepared.kernel, bindings)
    expected = Set((:selection, :neighborhood, :depth, :acceptance, :restart, :tabu))
    Set(keys(bindings)) == expected ||
        throw(ArgumentError("CBLS binding contract needs exactly $expected"))
    return LS.MetaStrategy(bindings[:selection], bindings[:neighborhood], bindings[:depth],
        bindings[:acceptance], bindings[:restart], bindings[:tabu],
        (; key = ir.semantic_key, plan = MS.strategy_snapshot(ir),
            provenance = MS.source_inventory((LS, MS))))
end

"""
Prepared CBLS iteration callable retaining model, state, logger, strategy and cost policy references. It executes one step and writes the result to `frame.found`.
"""
struct SearchStep{M, S, L, T, C}
    model::M
    state::S
    logger::L
    strategy::T
    cost_update::C
end
@inline function (step::SearchStep)(frame)
    frame.found = LS._step!(
        frame.solver, step.model, step.state, step.logger, step.strategy, step.cost_update)
    nothing
end
"""
Per-trajectory observer retaining the best lexicographic violation/objective rank. On strict improvement, record an owned value snapshot in the event sink.
"""
mutable struct ImprovementObserver{S}
    sink::MS.EventBuffer
    state::S
    best::Tuple{Float64, Float64}
end
function (o::ImprovementObserver)(frame)
    error = LS.get_penalty(o.state)
    objective = LS._optimizing(o.state) ? LS.get_value(o.state) : Inf
    score = (Float64(error), Float64(objective))
    if score < o.best
        o.best = score
        MS.observe!(
            o.sink, :improvement; iteration = LS.iterations(frame.solver), error, objective,
            values = collect(LS.get_values(o.state)))
    end
    return nothing
end
"""
Prepared observer recording an iteration event with the current cached error. Retains the state and sink references.
"""
struct DiagnosticObserver{S}
    sink::MS.EventBuffer
    state::S
end
function (o::DiagnosticObserver)(frame)
    return MS.observe!(o.sink, :iteration; iteration = LS.iterations(frame.solver),
        error = LS.get_penalty(o.state))
end
"""
Prepared iteration graph tied to exact solver/state/model/strategy/logger/tracker identities, model revision and invariant policy. Its lock prevents simultaneous execution; optional sink ownership follows the executing task.
"""
struct ExecutionContext{K, F, P, S, M, T, L, R, N}
    kernel::K
    frame::F
    progress::P
    state::S
    model::M
    strategy::T
    logger::L
    revision::UInt64
    incremental::Bool
    lock::ReentrantLock
    sink::N
    receipt::R
end

"Cold contract for the initialized model, state, logger, strategy, progress and cost policy types."
struct ExecutionLayout{M, S, L, T, P, C, K, N}
    evaluator_name::Union{Nothing, String}
end

"Concrete borrowed inputs to strict phase factories; the legacy solver/sink fields remain available."
struct PreparedExecutionInputs{B, N, M, S, L, T, P, C}
    solver::B
    sink::N
    model::M
    state::S
    logger::L
    strategy::T
    progress::P
end

function LS.execution_layout(s; cost_update = :auto, telemetry = :none)
    s.state isa LS._State ||
        throw(ArgumentError("initialize the solver before preparing its execution layout"))
    assert_idle(s)
    policy = select_cost_update(cost_update, s.state)
    telemetry in (:none, :improvements, :diagnostic) ||
        throw(ArgumentError("unknown telemetry profile"))
    return ExecutionLayout{
        typeof(s.model), typeof(s.state), typeof(s.logger), typeof(s.strategies),
        typeof(s.progress_tracker), typeof(policy), Union{
            LS.EmptyPool, typeof(LS._pool_snapshot(s))},
        telemetry == :none ? Nothing : MS.EventBuffer}(_evaluator_name(LS.get_constraints(s.model)))
end

_execution_inputs(s, sink, ::Nothing) = (; solver = s, sink)
function _execution_inputs(
        s, sink, ::ExecutionLayout{M, S, L, T, P, C, K, N}) where {M, S, L, T, P, C, K, N}
    return PreparedExecutionInputs{typeof(s), N, M, S, L, T, P, C}(s, sink::N,
        s.model::M, s.state::S, s.logger::L, s.strategies::T, s.progress_tracker::P)
end
_execution_model(context) = context.solver.model
_execution_model(context::PreparedExecutionInputs) = context.model
_execution_state(context) = context.solver.state
_execution_state(context::PreparedExecutionInputs) = context.state
_execution_logger(context) = context.solver.logger
_execution_logger(context::PreparedExecutionInputs) = context.logger
_execution_strategy(context) = context.solver.strategies
_execution_strategy(context::PreparedExecutionInputs) = context.strategy
_execution_progress(context) = context.solver.progress_tracker
_execution_progress(context::PreparedExecutionInputs) = context.progress
_execution_sink(context) = context.sink
function _execution_cost(parameters, context)
    select_cost_update(parameters.policy, _execution_state(context))
end
function _execution_cost(parameters,
        context::PreparedExecutionInputs{B, N, M, S, L, T, P, C}) where {
        B, N, M, S, L, T, P, C}
    return select_cost_update(parameters.policy, context.state)::C
end
"""
Clear `frame.found`, execute the prepared kernel and return its published result. Retains solver/state references established during preparation.
"""
@inline function LS._context_step!(context::ExecutionContext, s)
    context.frame.found = false
    MS.execute!(context.kernel, context.frame)
    context.frame.found
end
"""
Update the prepared context's retained progress tracker from its retained state and the current iteration count.
"""
@inline LS._context_progress!(context::ExecutionContext, s, iter) = LS._update_iteration_progress!(
    context.progress, context.state, iter)

"""
Mutable preparation template with mode, budget, telemetry buffers, receipt decisions and provenance. Building a context is synchronized and bounded by `max_buffers`; drain stopped trajectories before exceeding the quota.
"""
mutable struct ExecutionBuilder{T, E, P <: Tuple, R <: NamedTuple}
    template::T
    mode::Symbol
    telemetry::Symbol
    budget::MS.GenerationBudget
    lock::ReentrantLock
    buffers::Vector{MS.EventBuffer}
    max_buffers::Int
    last_decisions::Vector{NamedTuple}
    provenance::P
    model_reference::R
    layout::E
end

"Construct a closed solver owner only when its actual execution layout was prepared."
LS.solver_layout(builder::ExecutionBuilder) = _solver_layout(builder.layout)
_solver_layout(::Nothing) = nothing
function _solver_layout(::ExecutionLayout{M, S, L, T, P, C, K}) where {M, S, L, T, P, C, K}
    LS.MainSolverLayout{M, S, L, T, P, K}()
end
"""
Package-specific deep-copy rules preserve graph aliases via the supplied IdDict. Builders and model lifecycles obtain fresh locks; builder buffers/decisions and lifecycle readers reset, while DiagnosticLog deliberately remains shared across local trajectories.
"""
function Base.deepcopy_internal(builder::B, dict::IdDict)::B where {B <: ExecutionBuilder}
    haskey(dict, builder) && return dict[builder]::B
    copy = ExecutionBuilder(builder.template, builder.mode, builder.telemetry,
        Base.deepcopy_internal(builder.budget, dict), ReentrantLock(), MS.EventBuffer[],
        builder.max_buffers, NamedTuple[], builder.provenance, builder.model_reference, builder.layout)
    dict[builder] = copy
    copy.template = builder.layout === nothing ?
                    Base.deepcopy_internal(builder.template, dict) :
                    copy_prepared_graph(builder.template, dict, PreparedGraphCopy(builder))
    return copy
end

# The streaming codec emits the same bytes for built-in scalars. Preserve the
# dynamic codec's support for custom immutable integer types in open layouts.
function _validate_execution_metadata(value)
    try
        MS.canonical_value(value, Val(:prepared))
    catch error
        error isa ArgumentError || rethrow()
        MS.canonical_value(value)
    end
    return nothing
end

function _execution_receipt(description, ::Nothing)
    try
        return _execution_receipt(description, Val(:prepared))
    catch error
        error isa ArgumentError || rethrow()
        return _execution_receipt(description, Val(:dynamic))
    end
end

function _execution_receipt(description, ::ExecutionLayout)
    _execution_receipt(description, Val(:prepared))
end
function _execution_receipt(description, codec::Val)
    MS.receipt_snapshot(MS.preparation_receipt(; description..., codec))
end

function LS.execution_builder(;
        mode = :generated, telemetry = :none, budget = MS.default_preparation_service(),
        max_buffers = 64, cost_update = :auto,
        model_reference = (;), provenance = MS.source_inventory((LS, MS)), layout = nothing)
    mode in (:generated, :typed, :reference) ||
        throw(ArgumentError("unknown execution mode"))
    cost_update in (:auto, :runtime, :full, :incremental) ||
        throw(ArgumentError("unknown cost update policy"))
    telemetry in (:none, :improvements, :diagnostic) ||
        throw(ArgumentError("unknown telemetry profile"))
    max_buffers > 0 || throw(ArgumentError("max_buffers must be positive"))
    layout === nothing || (layout isa ExecutionLayout && mode == :typed) ||
        throw(ArgumentError("an explicit execution layout requires mode=:typed"))
    _validate_layout_telemetry(layout, telemetry)
    _validate_execution_metadata(model_reference)
    provenance = Tuple(provenance)
    _validate_execution_metadata(provenance)
    c = MS.PhaseCatalog()
    MS.register_phase!(
        c,
        MS.PhaseDefinition(:step, :cbls,
            (p, ctx) -> SearchStep(_execution_model(ctx), _execution_state(ctx),
                _execution_logger(ctx), _execution_strategy(ctx),
                _execution_cost(p, ctx));
            reads = (:search,), writes = (:search, :found))
    )
    defaults = Dict(:step => MS.PhaseChoice(:cbls; policy = cost_update))
    roots = [:step]
    if telemetry != :none
        factory = telemetry == :improvements ?
                  (
            (p, ctx) -> ImprovementObserver(ctx.sink, _execution_state(ctx),
            (
                Float64(LS.get_penalty(_execution_state(ctx))),
                LS._optimizing(_execution_state(ctx)) ?
                Float64(LS.get_value(_execution_state(ctx))) : Inf
            ))
        ) :
                  ((p, ctx) -> DiagnosticObserver(ctx.sink, _execution_state(ctx)))
        MS.register_phase!(
            c, MS.PhaseDefinition(:observe, telemetry, factory;
                dependencies = (:step,), reads = (:search,))
        )
        defaults[:observe] = MS.PhaseChoice(telemetry)
        push!(roots, :observe)
    end
    ir = MS.resolve_strategy(
        c, MS.StrategyProfile(:cbls_execution, "1", defaults); roots, inputs = (:search,))
    return ExecutionBuilder(
        MS.strategy_template(ir),
        mode,
        telemetry,
        MS.preparation_service(budget),
        ReentrantLock(),
        MS.EventBuffer[],
        max_buffers,
        NamedTuple[],
        provenance,
        model_reference,
        layout
    )
end
_validate_layout_telemetry(::Nothing, telemetry) = nothing
function _validate_layout_telemetry(
        ::ExecutionLayout{M, S, L, T, P, C, K, N}, telemetry) where {M, S, L, T, P, C, K, N}
    (N === Nothing) == (telemetry == :none) ||
        throw(ArgumentError("Telemetry ownership changed; prepare a matching execution layout explicitly."))
    return nothing
end
"Use an independently resolved iteration plan. Factories receive (solver, sink)."
function LS.execution_builder(
        ir::MS.ExecutionIR; mode = :generated, budget = MS.default_preparation_service(),
        max_buffers = 64,
        model_reference = (;),
        provenance = MS.source_inventory((
            LS, MS, (parentmodule(typeof(p.definition.factory)) for p in ir.phases)...)), layout = nothing)
    mode in (:reference, :typed, :generated) && max_buffers > 0 ||
        throw(ArgumentError("invalid builder options"))
    layout === nothing || (layout isa ExecutionLayout && mode == :typed) ||
        throw(ArgumentError("an explicit execution layout requires mode=:typed"))
    available = Set(ir.inputs)
    for phase in ir.phases
        setdiff!(available, phase.definition.invalidates)
        union!(available, phase.definition.writes)
    end
    :search in ir.inputs && issubset(Set((:search, :found)), available) ||
        throw(ArgumentError("CBLS iteration plan requires search input and search/found outputs"))
    _validate_execution_metadata(model_reference)
    provenance = Tuple(provenance)
    _validate_execution_metadata(provenance)
    return ExecutionBuilder(
        MS.strategy_template(ir),
        mode,
        :none,
        MS.preparation_service(budget),
        ReentrantLock(),
        MS.EventBuffer[],
        max_buffers,
        NamedTuple[],
        provenance,
        model_reference,
        layout
    )
end

function _instantiate_execution(builder, inputs, ::Nothing)
    return MS.instantiate_strategy(
        builder.template, inputs; mode = builder.mode, budget = builder.budget,
        execution_type = LS.PreparedStepState{typeof(inputs.solver)})
end
function _instantiate_execution(builder, inputs, ::ExecutionLayout)
    builder.mode == :typed ||
        throw(ArgumentError("an execution layout requires strict typed realization; prepare a new builder"))
    return MS.instantiate_strategy(
        builder.template, inputs, Val(:typed); budget = builder.budget,
        execution_type = LS.PreparedStepState{typeof(inputs.solver)})
end
"""
Reject dynamic model options for prepared execution. The historical solver loop remains the supported dynamic-model path.
"""
function LS._validate_execution_builder(builder::ExecutionBuilder, s)
    LS.get_option(s, Val(:dynamic)) &&
        throw(ArgumentError("prepared execution requires dynamic=false; use the historical loop for dynamic models"))
    return nothing
end
# Typed models often share one evaluator type across thousands of constraints.
# Keep the receipt's ordered tuple, but render that type only once.
# Plain sessions have no retained layout. Bound the cache to one type and
# invalidate it when new bindings or display methods enter the caller's world.
const _last_evaluator = Ref{Tuple{UInt, DataType, String}}((0, Nothing, ""))
const _evaluator_lock = ReentrantLock()

_evaluator_name(constraints) = nothing
function _evaluator_name(::LS.Dictionary{Int, LS.Constraint{F}}) where {F}
    isconcretetype(F) || return nothing
    world = Base.tls_world_age()
    age, evaluator, name = @lock _evaluator_lock _last_evaluator[]
    age == world && evaluator === F && return name
    # Formatting can call arbitrary show methods, so keep it outside the lock.
    rendered = string(F)
    @lock _evaluator_lock _last_evaluator[]=(world, F, rendered)
    return rendered
end
_evaluator_types(constraints, ::Nothing) = Tuple(string(typeof(c.f)) for c in constraints)
_evaluator_types(constraints, name::String) = ntuple(_ -> name, length(constraints))
function _receipt_evaluators(model, ::Nothing)
    constraints = LS.get_constraints(model)
    return _evaluator_types(constraints, _evaluator_name(constraints))
end
# M fixes the constraint dictionary type while the number of constraints may vary.
function _receipt_evaluators(model::M, layout::ExecutionLayout{M}) where {M}
    _evaluator_types(LS.get_constraints(model), layout.evaluator_name)
end

function (builder::ExecutionBuilder)(
        s; unit_id = string(getpid(), ':', s.meta_local_id, ':', time_ns()),
        restored = nothing, borrowed = ()
)
    LS.get_option(s, Val(:dynamic)) &&
        throw(ArgumentError("prepared execution requires dynamic=false; use the historical loop for dynamic models"))
    _validate_layout_telemetry(builder.layout, builder.telemetry)
    lock(builder.lock)
    try
        length(builder.last_decisions) < builder.max_buffers ||
            throw(ArgumentError("drain take_strategy_events! before preparing further trajectories"))
        sink = restored === nothing ?
               (builder.telemetry == :none ? nothing : MS.EventBuffer()) : restored.sink
        if restored !== nothing && sink !== nothing
            empty!(sink.records)
            sink.dropped = 0
            sink.started_ns = time_ns()
            sink.owner = current_task()
        end
        isnothing(sink) || push!(builder.buffers, sink)
        builder.budget = MS.preparation_service(builder.budget)
        inputs = _execution_inputs(s, sink, builder.layout)
        prepared = restored === nothing ?
                   _instantiate_execution(builder, inputs, builder.layout) :
                   MS.PreparedStrategy(
            restored.kernel, builder.template.semantic_key, builder.template.shape_key,
            restored.mode, "restored owned phase graph at an iteration boundary")
        kernel = restored === nothing ?
                 own_kernel(prepared.kernel, s, sink, borrowed, builder) : prepared.kernel
        # Constraint counts may change without changing the prepared evaluator
        # representation. Keep their exact descriptions in one stable field.
        model_record = NamedTuple{(:scope, :reference, :identity, :evaluator_types),
            Tuple{Symbol, typeof(builder.model_reference), String, Tuple{Vararg{String}}}}((
            isempty(builder.model_reference) ? :process_local : :externally_identified,
            builder.model_reference, string(objectid(s.model)),
            _receipt_evaluators(_execution_model(inputs), builder.layout)))
        description = (;
            unit = unit_id, component = component_description(_execution_strategy(inputs)),
            execution = (; key = prepared.semantic_key, shape = prepared.shape_key,
                plan = builder.template.snapshot,
                requested = builder.mode, effective = prepared.mode, reason = prepared.reason),
            model_revision = LS.model_revision(s.model), provenance = builder.provenance,
            resources = (; process = getpid(), threads = Threads.nthreads(),
                model = model_record,
                prepared_workspaces = LS._search_workspace_layout(
                    _execution_model(inputs), _execution_state(inputs)),
                cost_contract = LS._has_incremental(_execution_state(inputs)) ?
                                :incremental : :full))
        receipt = _execution_receipt(description, builder.layout)
        push!(
            builder.last_decisions,
            (mode = prepared.mode, reason = prepared.reason,
                semantic_key = prepared.semantic_key, shape_key = prepared.shape_key,
                receipt)
        )
        return ExecutionContext(kernel, LS.PreparedStepState(s, false),
            _execution_progress(inputs), _execution_state(inputs),
            _execution_model(inputs), _execution_strategy(inputs), _execution_logger(inputs),
            LS.model_revision(_execution_model(inputs)),
            LS._has_incremental(_execution_state(inputs)), ReentrantLock(),
            _execution_sink(inputs), receipt)
    finally
        unlock(builder.lock)
    end
end
"Drain only after all trajectories have stopped; retains the worker generation quota."
function LS.take_strategy_events!(builder::ExecutionBuilder)
    lock(builder.lock) do
        result = (events = Tuple(MS.events(b) for b in builder.buffers),
            dropped = Tuple(b.dropped for b in builder.buffers), decisions = Tuple(builder.last_decisions),
            recycle_requested = builder.budget.recycle_requested)
        empty!(builder.buffers)
        empty!(builder.last_decisions)
        return result
    end
end
include("strategy_units.jl")
end
