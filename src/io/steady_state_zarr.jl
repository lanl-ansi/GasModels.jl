"""
    SteadyStateRecord(; scenario_id, operating_point_id=scenario_id, case=nothing,
        result=nothing, scenario=nothing, application_results=nothing,
        baseline_id=nothing, split_group_id=operating_point_id, run_id="")

A prepared case and optional steady-state solve result. Pass the native scenario and
ordered return value from `apply_contingency!` for a contingency row.
A row without a scenario represents a baseline. `baseline_id` names an optional
baseline row in the same store.
"""
Base.@kwdef struct SteadyStateRecord
    scenario_id::String
    operating_point_id::String = scenario_id
    case::Union{AbstractDict,Nothing} = nothing
    result::Union{AbstractDict,Nothing} = nothing
    scenario::Union{ContingencyScenario,Nothing} = nothing
    application_results::Union{AbstractVector{ContingencyResult},Nothing} = nothing
    baseline_id::Union{String,Nothing} = nothing
    split_group_id::String = operating_point_id
    run_id::String = ""
end

"""
    write_steady_state_zarr(path, base_case, records; source_case_id, provenance=Dict())

Publish a new local Zarr v3 store for a batch of prepared [`SteadyStateRecord`](@ref)s.
Load `ZarrCore` and `ZarrZlib` to enable the writer. The parsed `base_case` supplies
the graph, and `source_case_id` identifies the externally stored master case.
Optional `provenance` maps nonempty record `run_id`s to JSON-compatible metadata
supplied by the solve workers. Returns the absolute store path.
"""
function write_steady_state_zarr(path::AbstractString, base_case::AbstractDict,
        records::AbstractVector{SteadyStateRecord}; source_case_id::AbstractString, provenance=Dict())
    storage = Base.get_extension(@__MODULE__, :GasModelsZarrExt)
    if isnothing(storage)
        throw(ArgumentError("load the optional ZarrCore and ZarrZlib packages to write a Zarr store"))
    end
    return storage._write_steady_state_zarr(path, base_case, records; source_case_id, provenance)
end
