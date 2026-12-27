const print_levels = Dict(
    :silent => 0,
    :minimal => 1,
    :partial => 2,
    :verbose => 3
)

const log_modes = Dict(
    :silent => 0,  # No output
    :minimal => 1, # Only progress bars
    :full => 2     # Full logging with progress bars
)

"""
    Options(; kwargs...)

Mutable search, scheduling, logging and preparation configuration. Scalar iteration/time limits become absolute limits; tuples `(true, limit)` apply only after a feasible result exists. Defaults are 100 iterations and one second, with one requested solution.

`process_threads_map` maps worker ids to requested thread counts; `specialize=!dynamic` selects model type specialization. Legacy tabu_time/tabu_local/tabu_delta fields tune compatibility restart bookkeeping; typed MetaStrategy components hold their own policies.

Logger/tracker options apply when these objects are constructed. `diagnostics=nothing` disables events and `execution_builder=nothing` chooses the historical loop. Positive solution capacity is validated; most other fields are interpreted by their consumers. Supplied worker maps, sinks and builders are retained by reference.
"""
mutable struct Options
    dynamic::Bool
    info_path::String
    iteration::Union{Tuple{Bool, Int}, Tuple{Bool, Float64}}
    print_level::Symbol
    process_threads_map::Dict{Int, Int}
    solutions::Int
    specialize::Bool
    tabu_time::Int
    tabu_local::Int
    tabu_delta::Float64
    time_limit::Tuple{Bool, Float64} # seconds

    # Logger options
    log_level::Symbol
    log_mode::Symbol
    log_to_file::Bool
    log_file::String
    progress_mode::Symbol
    progress_bar_width::Int
    progress_update_interval::Float64
    show_sub_progress::Bool
    show_remote_progress::Bool
    progress_layout::Symbol
    use_progress_meter::Bool
    diagnostics::Union{Nothing, DiagnosticLog}
    execution_builder::Any

    function Options(;
            dynamic = false,
            info_path = "",
            iteration = (false, 100),
            print_level = :minimal,
            process_threads_map = Dict{Int, Int}(1 => typemax(0)),
            solutions = 1,
            specialize = !dynamic,
            tabu_time = 0,
            tabu_local = 0,
            tabu_delta = 0.0,
            time_limit = (false, 1.0), # seconds

            # Logger options
            log_level = :info,
            log_mode = :minimal,
            log_to_file = true,
            log_file = default_log_file_path(), # Use logs folder with timestamped filename
            progress_mode = :smart,
            progress_bar_width = 50,
            progress_update_interval = 0.1,
            show_sub_progress = false,
            show_remote_progress = false,
            progress_layout = :stacked,
            use_progress_meter = true,
            diagnostics::Union{Nothing, DiagnosticLog} = nothing,
            execution_builder = nothing
    )
        solutions >= 1 || throw(ArgumentError("solutions must be positive"))
        # Use standard warnings instead of custom logger to avoid circular dependencies
        if dynamic && specialize
            @warn "The model types are specialized to the starting domains, constraints, and objectives types. Dynamic elements that add a new type will raise an error!"
        end

        if !dynamic && !specialize
            @info "The solver types are not specialized in a static model context, which is sub-optimal."
        end

        new_iteration = if iteration isa Tuple{Bool, Union{Int, Float64}}
            iteration
        else
            iteration = (false, iteration)
        end

        new_time_limit = if time_limit isa Tuple{Bool, Float64}
            time_limit
        else
            time_limit = (false, time_limit)
        end

        if new_iteration[2] == Inf && new_time_limit[2] == Inf
            @warn "Both iteration and time limits are disabled. Optimization runs will run infinitely."
        end

        return new(
            dynamic,
            info_path,
            new_iteration,
            print_level,
            process_threads_map,
            solutions,
            specialize,
            tabu_time,
            tabu_local,
            tabu_delta,
            new_time_limit,

            # Logger options
            log_level,
            log_mode,
            log_to_file,
            log_file,
            progress_mode,
            progress_bar_width,
            progress_update_interval,
            show_sub_progress,
            show_remote_progress,
            progress_layout,
            use_progress_meter,
            diagnostics,
            execution_builder
        )
    end
end

# _verbose function removed as it's no longer needed

"""
Read whether dynamic-model behavior is configured.
"""
_dynamic(options) = options.dynamic

"""
Replace the dynamic-model flag. This does not rebuild specialized models or prepared execution contexts; configure between runs.
"""
_dynamic!(options, dynamic) = options.dynamic = dynamic

"""
Return the configured run-summary output path, with an empty string disabling export.
"""
_info_path(options) = options.info_path

"""
Replace the run-summary output path. Its directory is not created or validated here.
"""
_info_path!(options, path) = options.info_path = path

"""
Return `(requires_solution, limit)` for the trajectory iteration budget.
"""
_iteration(options) = options.iteration

"""
Set the iteration budget from a tuple, or wrap a scalar limit as `(false, limit)`. Limits are checked at iteration boundaries.
"""
_iteration!(options, iterations) = options.iteration = iterations
function _iteration!(options, iterations::Union{Int, Float64})
    return options.iteration = (false, iterations)
end

"""
Read the legacy verbosity symbol controlling solver display.
"""
_print_level(options) = options.print_level

"""
Replace the legacy verbosity symbol without validating it or rebuilding the current logger.
"""
_print_level!(options, level) = options.print_level = level

"""
Return the borrowed worker-id to requested-thread-count dictionary.
"""
_process_threads_map(options) = options.process_threads_map

"""
Replace the worker/thread mapping by reference, or convert a vector to a dictionary indexed by enumeration. Running worker/thread availability is checked during initialization.
"""
_process_threads_map!(options, ptm::AbstractDict) = options.process_threads_map = ptm

function _process_threads_map!(options, ptm::AbstractVector)
    return _process_threads_map!(options, Dict(enumerate(ptm)))
end

"""
Read the positive requested pool capacity/solution stopping limit.
"""
_solutions(options) = options.solutions

"""
Set the requested solution capacity, rejecting values below one with `ArgumentError`. Existing pool snapshots are not trimmed immediately.
"""
function _solutions!(options, solutions)
    solutions >= 1 || throw(ArgumentError("solutions must be positive"))
    return options.solutions = solutions
end

"""
Read whether solver initialization should specialize model container types.
"""
_specialize(options) = options.specialize

"""
Replace the specialization flag. Model replacement occurs during initialization rather than in this setter.
"""
_specialize!(options, specialize) = options.specialize = specialize

"""
Read the legacy local-minimum tabu tuning value. A zero value is filled from model size during local initialization.
"""
_tabu_time(options) = options.tabu_time

"""
Replace the legacy tabu tuning value without changing the separately configured MetaStrategy tabu component.
"""
_tabu_time!(options, time) = setfield!(options, :tabu_time, Int(time))

"""
Read the legacy selected-variable tabu tuning value. Zero is filled from tabu_time during local initialization.
"""
_tabu_local(options) = options.tabu_local

"""
Replace the legacy selected-variable tuning value without changing the configured strategy's exclusion table.
"""
_tabu_local!(options, time) = setfield!(options, :tabu_local, Int(time))

"""
Read the legacy restart-adjustment value used by `_restart!`.
"""
_tabu_delta(options) = options.tabu_delta

"""
Replace the legacy restart-adjustment value without validating sign or magnitude.
"""
_tabu_delta!(options, time) = setfield!(options, :tabu_delta, Float64(time))

"""
Read the requested thread count for worker `p` (default one), inserting `typemax(Int)` into the mapping if the worker is absent.
"""
_threads(options, p = 1) = get!(options.process_threads_map, p, typemax(0))

"""
Insert or replace the requested thread count for worker `p` (default one). The actual solver caps it at available Julia threads.
"""
_threads!(options, threads, p = 1) = push!(options.process_threads_map, p => threads)

"""
Read `(requires_solution, seconds)` for the wall-time stopping limit.
"""
_time_limit(options) = options.time_limit

"""
Set a tuple wall-time limit, or wrap a Float64 seconds value as `(false, seconds)`. Limits are checked at iteration boundaries, so long callbacks can exceed them.
"""
_time_limit!(options, time::Tuple{Bool, Float64}) = options.time_limit = time
_time_limit!(options, time::Float64) = options.time_limit = (false, time)

# Logger option accessors

"""
Read the configured `log_level` field. The optional default argument is accepted for compatibility and ignored.
"""
_log_level(options, default = nothing) = options.log_level

"""
    _log_level!(options, level)

Set the log level in options.
"""
_log_level!(options, level) = options.log_level = level

"""
Read the configured `log_mode` field. The optional default argument is accepted for compatibility and ignored.
"""
_log_mode(options, default = nothing) = options.log_mode

"""
    _log_mode!(options, mode)

Set the log mode in options.
"""
_log_mode!(options, mode) = options.log_mode = mode

"""
Read the configured `log_to_file` field. The optional default argument is accepted for compatibility and ignored.
"""
_log_to_file(options, default = nothing) = options.log_to_file

"""
    _log_to_file!(options, flag)

Set the log to file flag in options.
"""
_log_to_file!(options, flag) = options.log_to_file = flag

"""
Read the configured `log_file` field. The optional default argument is accepted for compatibility and ignored.
"""
_log_file(options, default = nothing) = options.log_file

"""
    _log_file!(options, path)

Set the log file path in options.
"""
_log_file!(options, path) = options.log_file = path

"""
Read the configured `progress_mode` field. The optional default argument is accepted for compatibility and ignored.
"""
_progress_mode(options, default = nothing) = options.progress_mode

"""
    _progress_mode!(options, mode)

Set the progress mode in options.
"""
_progress_mode!(options, mode) = options.progress_mode = mode

"""
Read the configured `progress_bar_width` field. The optional default argument is accepted for compatibility and ignored.
"""
_progress_bar_width(options, default = nothing) = options.progress_bar_width

"""
    _progress_bar_width!(options, width)

Set the progress bar width in options.
"""
_progress_bar_width!(options, width) = options.progress_bar_width = width

"""
Read the configured `progress_update_interval` field. The optional default argument is accepted for compatibility and ignored.
"""
_progress_update_interval(options, default = nothing) = options.progress_update_interval

"""
    _progress_update_interval!(options, interval)

Set the progress update interval in options.
"""
_progress_update_interval!(options, interval) = options.progress_update_interval = interval

"""
Read the configured `show_sub_progress` field. The optional default argument is accepted for compatibility and ignored.
"""
_show_sub_progress(options, default = nothing) = options.show_sub_progress

"""
    _show_sub_progress!(options, flag)

Set the show sub-solver progress flag in options.
"""
_show_sub_progress!(options, flag) = options.show_sub_progress = flag

"""
Read the configured `show_remote_progress` field. The optional default argument is accepted for compatibility and ignored.
"""
_show_remote_progress(options, default = nothing) = options.show_remote_progress

"""
    _show_remote_progress!(options, flag)

Set the show remote solver progress flag in options.
"""
_show_remote_progress!(options, flag) = options.show_remote_progress = flag

"""
Read the configured `progress_layout` field. The optional default argument is accepted for compatibility and ignored.
"""
_progress_layout(options, default = nothing) = options.progress_layout

"""
    _progress_layout!(options, layout)

Set the progress layout in options.
"""
_progress_layout!(options, layout) = options.progress_layout = layout

"""
Read the configured `use_progress_meter` field. The optional default argument is accepted for compatibility and ignored.
"""
_use_progress_meter(options, default = nothing) = options.use_progress_meter

"""
    _use_progress_meter!(options, flag)

Set the use progress meter flag in options.
"""
_use_progress_meter!(options, flag) = options.use_progress_meter = flag

"""
Return the configured preparation builder reference, possibly `nothing`. The optional default argument is accepted but ignored.
"""
_execution_builder(options, default = nothing) = options.execution_builder
"""
Replace the options' preparation builder reference. Configure between runs; existing prepared contexts are not rebuilt by this assignment.
"""
_execution_builder!(options, value) = options.execution_builder = value

"""
Return the options' retained diagnostic sink, possibly `nothing`. The optional default argument is accepted but ignored.
"""
_diagnostics(options, default = nothing) = options.diagnostics
"""
Replace the options' diagnostic sink reference. Updating a solver through its public diagnostics setter also propagates it to existing local loggers.
"""
_diagnostics!(options, value) = options.diagnostics = value

const OPTION_ACCESSORS = (
    :dynamic,
    :info_path,
    :iteration,
    :print_level,
    :process_threads_map,
    :solutions,
    :specialize,
    :tabu_time,
    :tabu_local,
    :tabu_delta,
    :threads,
    :time_limit,
    :log_level,
    :log_mode,
    :log_to_file,
    :log_file,
    :progress_mode,
    :progress_bar_width,
    :progress_update_interval,
    :show_sub_progress,
    :show_remote_progress,
    :progress_layout,
    :use_progress_meter,
    :diagnostics,
    :execution_builder
)

for name in OPTION_ACCESSORS
    getter = Symbol(:_, name)
    setter = Symbol(:_, name, :!)
    @eval get_option(options::Options, ::Val{$(QuoteNode(name))}, args...) = $getter(
        options, args...)
    @eval set_option!(options::Options, ::Val{$(QuoteNode(name))}, value) = $setter(
        options, value)
end

@doc """
Read a named option using a Symbol, string or Val. Extra arguments are forwarded to its accessor; built-in logger accessors accept but ignore fallback defaults. Unknown names have no matching Val method.
""" get_option

@doc """
Replace a named option through its accessor. Configure between runs; most setters do not rebuild existing loggers, trackers or prepared contexts. The solver diagnostics setter additionally updates existing local logger sinks. Unknown names have no matching Val method.
""" set_option!

function get_option(options::Options, name::Symbol, args...)
    get_option(options, Val(name), args...)
end
function get_option(options::Options, name::AbstractString, args...)
    get_option(options, Symbol(name), args...)
end
set_option!(options::Options, name::Symbol, value) = set_option!(options, Val(name), value)
function set_option!(options::Options, name::AbstractString, value)
    set_option!(options, Symbol(name), value)
end

@testitem "Option defaults do not override configured values" default_imports=false begin
    import LocalSearchSolvers as LS
    import Test: @test

    options = LS.Options(
        log_mode = :silent,
        progress_mode = :none,
        progress_update_interval = 0.25,
        show_remote_progress = true
    )
    @test LS.get_option(options, "log_mode", :full) === :silent
    @test LS.get_option(options, "progress_mode", :mixed) === :none
    @test LS.get_option(options, "progress_update_interval", 0.1) == 0.25
    @test LS.get_option(options, "show_remote_progress", false)
end
