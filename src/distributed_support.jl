# Distributed's initializer starts a GC-message task even for an otherwise local
# solver. Load its real backend only when distributed communication is requested.
# The default solver constructor still requests that backend; local channels and
# independent prepared trajectories do not initialize it.
function _distributed_channels end
function _remote_storage end
function _remote_stop_channel end
function _remote_worker_ids end
function _remote_call end
function _remote_call_fetch end
function _remote_do end
function _make_remote_solver end
function _run_remote_solver end
_is_distributed_lead(solver) = false

_remote_storage(::Val{:local}) = (Dict{Int, Nothing}(), Dict{Int, Nothing}())
function _load_distributed_backend!()
    Base.require(Base.PkgId(
        Base.UUID("8ba89e20-285c-5b6f-9357-94700520ee1b"), "Distributed"))
    Base.get_extension(@__MODULE__, :LocalSearchSolversDistributedExt) === nothing &&
        throw(ArgumentError("The Distributed backend extension was not loaded; instantiate the locked environment."))
    return nothing
end
function _current_worker_id()
    extension = Base.get_extension(@__MODULE__, :LocalSearchSolversDistributedExt)
    extension === nothing && return 1
    return Base.invokelatest(getglobal(extension, :current_worker_id))::Int
end
