const _ENDPOINTS = ("fr_junction", "to_junction")
const _ATTACHMENT = ("junction_id",)
const _CONNECTIONS = (
    "junction" => (),
    "pipe" => _ENDPOINTS,
    "compressor" => _ENDPOINTS,
    "short_pipe" => _ENDPOINTS,
    "resistor" => _ENDPOINTS,
    "loss_resistor" => _ENDPOINTS,
    "regulator" => _ENDPOINTS,
    "valve" => _ENDPOINTS,
    "receipt" => _ATTACHMENT,
    "delivery" => _ATTACHMENT,
    "transfer" => _ATTACHMENT,
    "storage" => _ATTACHMENT,
    "ne_pipe" => _ENDPOINTS,
    "ne_compressor" => _ENDPOINTS,
)

const _PRESSURE_BOUNDS = ("p_min" => "Pa", "p_max" => "Pa")
const _FLOW_BOUNDS = ("flow_min" => "kg/s", "flow_max" => "kg/s")
const _INJECTION = ("injection_min" => "kg/s", "injection_max" => "kg/s", "injection_nominal" => "kg/s")
const _WITHDRAWAL = ("withdrawal_min" => "kg/s", "withdrawal_max" => "kg/s", "withdrawal_nominal" => "kg/s")
const _INPUT_FIELDS = Dict(
    "junction" => (_PRESSURE_BOUNDS..., "p_nominal" => "Pa", "junction_type" => "1"),
    "pipe" => (_PRESSURE_BOUNDS..., _FLOW_BOUNDS..., "length" => "m", "diameter" => "m",
        "friction_factor" => "1", "is_bidirectional" => "1"),
    "compressor" => (_FLOW_BOUNDS..., "c_ratio_min" => "1", "c_ratio_max" => "1",
        "inlet_p_min" => "Pa", "inlet_p_max" => "Pa", "outlet_p_min" => "Pa", "outlet_p_max" => "Pa",
        "power_max" => "W", "directionality" => "1"),
    "receipt" => (_INJECTION..., "is_dispatchable" => "1", "offer_price" => nothing),
    "delivery" => (_WITHDRAWAL..., "is_dispatchable" => "1", "bid_price" => nothing),
    "transfer" => (_WITHDRAWAL..., "is_dispatchable" => "1", "bid_price" => nothing, "offer_price" => nothing),
)

const _TARGET_FIELDS = (
    ("junction", "p", "junction_pressure", "Pa"),
    ("pipe", "f", "pipe_mass_flow", "kg/s"),
    ("compressor", "f", "compressor_mass_flow", "kg/s"),
)
const _EMPTY = Dict{String,Any}()

function _single_network(data)
    if get(data, "multinetwork", false) || haskey(data, "nw") || haskey(data, "it")
        throw(ArgumentError("expected a flat, single-network GasModels dictionary"))
    end
end

function _topology(data)
    _single_network(data)
    graph = Dict{String,Vector{Int64}}()
    junctions = Set{Int64}()
    for (kind, connections) in _CONNECTIONS
        assets = get(data, kind, _EMPTY)
        isempty(assets) && continue
        ids = Int64[]
        for key in keys(assets)
            id = tryparse(Int64, key)
            if isnothing(id) || string(id) != key
                throw(ArgumentError("expected a canonical Int64 key for $kind, got $(repr(key))"))
            end
            push!(ids, id)
        end
        graph[kind] = sort!(ids)
        kind == "junction" && union!(junctions, ids)
        for field in connections
            endpoints = Int64[]
            for id in ids
                node = get(assets[string(id)], field, nothing)
                if !(node isa Integer && node in junctions)
                    throw(ArgumentError("$kind $id has an unknown junction for $field"))
                end
                push!(endpoints, node)
            end
            graph[kind * "_" * field] = endpoints
        end
    end
    isempty(junctions) && throw(ArgumentError("the case needs at least one junction"))
    return graph
end

function _graph_id(graph)
    canonical = join((name * ":" * join(graph[name], ',') for name in sort!(collect(keys(graph)))), '\n')
    return bytes2hex(sha256(canonical))
end

_number(value) = (value === nothing || ismissing(value) || !isfinite(value)) ? NaN : Float64(value)
_text(value) = (value === nothing || ismissing(value)) ? "" : string(value)
_asset(data, kind, id) = get(get(data, kind, _EMPTY), string(id), _EMPTY)
_value(data, kind, id, field) = _number(get(_asset(data, kind, id), field, nothing))

function _input_fields(kind)
    return ("status" => "1", get(_INPUT_FIELDS, kind, ())...)
end

# Project onto the exported fields before converting, so the native case and result
# dictionaries are left intact and missing numeric fields never reach the converter.
function _si_fields(data, fields, label; assume_si=false)
    _single_network(data)
    projected = Dict{String,Any}(k => v for (k, v) in data if startswith(k, "base_"))
    needs_units = false
    for (kind, names) in fields
        group = Dict{String,Any}()
        for (key, asset) in get(data, kind, _EMPTY)
            values = Dict{String,Any}()
            for (field, units) in names
                value = _number(get(asset, field, nothing))
                isfinite(value) || continue
                values[field] = value
                needs_units |= units != "1"
            end
            group[key] = values
        end
        projected[kind] = group
    end
    needs_units || return projected

    per_unit = get(data, "per_unit", false) == true
    english = get(data, "english_units", false) == true
    si = get(data, "si_units", false) == true
    if english || (per_unit && si)
        throw(ArgumentError("$label must use SI or per-unit values with consistent unit flags"))
    end
    if !per_unit && !si && !(assume_si && get(data, "per_unit", nothing) == false)
        throw(ArgumentError("$label has finite values with unknown units"))
    end
    if per_unit
        for base in ("base_pressure", "base_flow", "base_length")
            if haskey(projected, base) && !(isfinite(projected[base]) && projected[base] > 0)
                throw(ArgumentError("$label has an invalid $base"))
            end
        end
        projected["per_unit"] = true
        projected["english_units"] = false
        projected["si_units"] = false
        try
            GasModels.make_si_units!(projected)
        catch err
            err isa KeyError || rethrow()
            throw(ArgumentError("$label is missing unit conversion metadata $(repr(err.key))"))
        end
    end
    return projected
end

function _event(contingency, result, i)
    kind, fraction = if contingency isa GasModels.FailedComponentContingency
        "component_outage", NaN
    elseif contingency isa GasModels.PowerOutageContingency
        "power_derate", contingency.available_power_fraction
    else
        throw(ArgumentError("unsupported contingency type $(typeof(contingency))"))
    end
    if !isnothing(result) && result.contingency != contingency
        throw(ArgumentError("application result $i does not match the scenario's contingency"))
    end
    status = isnothing(result) ? "not_attempted" : (result.success ? "applied" : "failed")
    key = contingency.asset_id
    return (event_order=Int64(i - 1), event_type=kind, asset_type=contingency.asset_type,
        asset_id=something(tryparse(Int64, key), Int64(0)), asset_id_text=key,
        available_power_fraction=fraction, application_status=status,
        message=isnothing(result) ? "" : result.message)
end

function _events(record)
    scenario = record.scenario
    events = isnothing(scenario) ? GasModels.Contingency[] : scenario.contingencies
    results = record.application_results
    if !isnothing(results) && length(results) != length(events)
        throw(ArgumentError("application result count does not match scenario $(record.scenario_id)"))
    end
    return [_event(event, isnothing(results) ? nothing : results[i], i) for (i, event) in enumerate(events)]
end

function _prepare(record, graph)
    events = _events(record)
    baseline = isnothing(record.scenario)
    outcome = if baseline
        "baseline"
    elseif isempty(events) || all(e -> e.application_status == "applied", events)
        "applied"
    else
        isnothing(record.application_results) ? "not_attempted" : "application_failed"
    end
    has_inputs = outcome in ("baseline", "applied")
    if has_inputs && isnothing(record.case)
        throw(ArgumentError("scenario $(record.scenario_id) needs a case snapshot"))
    elseif !has_inputs && !isnothing(record.result)
        throw(ArgumentError("scenario $(record.scenario_id) has a solve result after incomplete application"))
    end
    if !isnothing(record.case) && _topology(record.case) != graph
        throw(ArgumentError("scenario $(record.scenario_id) does not match the master case topology"))
    end

    result = something(record.result, _EMPTY)
    raw_solution = something(get(result, "solution", nothing), _EMPTY)
    termination = _text(get(result, "termination_status", nothing))
    primal = _text(get(result, "primal_status", nothing))
    usable = has_inputs && primal == "FEASIBLE_POINT" && termination in ("OPTIMAL", "LOCALLY_SOLVED")
    input_fields = (kind => _input_fields(kind) for (kind, _) in _CONNECTIONS if haskey(graph, kind))
    target_fields = (kind => (field => units, "status" => "1") for (kind, field, _, units) in _TARGET_FIELDS)
    inputs = has_inputs ? _si_fields(record.case, input_fields, "case $(record.scenario_id)") : _EMPTY
    solution = _si_fields(raw_solution, target_fields, "solution $(record.scenario_id)";
        assume_si=has_inputs && get(record.case, "si_units", false) == true)
    return (; events, outcome, termination, primal, usable, inputs, solution,
        objective=_number(get(result, "objective", nothing)), solve_time=_number(get(result, "solve_time", nothing)))
end

function _baseline_rows(records, by_id)
    return map(enumerate(records)) do (i, record)
        link = record.baseline_id
        if isnothing(record.scenario)
            if !(isnothing(link) || link == record.scenario_id)
                throw(ArgumentError("a baseline can only reference itself"))
            end
            return Int64(i - 1)
        end
        isnothing(link) && return Int64(-1)
        j = get(by_id, link, 0)
        j != 0 || throw(ArgumentError("baseline ID $(repr(link)) is missing from the batch"))
        base = records[j]
        if !isnothing(base.scenario) || base.operating_point_id != record.operating_point_id ||
                base.split_group_id != record.split_group_id
            throw(ArgumentError("a paired baseline must share the variant's operating point and split group"))
        end
        return Int64(j - 1)
    end
end

function _array(group, name, values, dims; units=nothing)
    chunks = ntuple(i -> max(1, min(size(values, i), dims[i] == "scenario" ? 32 : typemax(Int))), ndims(values))
    attrs = isnothing(units) ? Dict() : Dict("units" => units)
    data = ZarrCore.zcreate(eltype(values), group, name, size(values)...; dimension_names=dims,
        chunks, attrs, compressor=ZarrZlib.ZlibCompressor(4),
        fill_value=eltype(values) == Float64 ? NaN : nothing)
    isempty(values) || (data[axes(values)...] = values)
    return nothing
end

function _write_scenarios(root, records, prepared, scenario_rows, baselines)
    group = ZarrCore.zgroup(root, "scenarios")
    dim = ("scenario",)
    _array(group, "scenario", scenario_rows, dim)
    for field in (:scenario_id, :operating_point_id, :split_group_id, :run_id)
        _array(group, string(field), [getproperty(r, field) for r in records], dim)
    end
    _array(group, "is_baseline", [isnothing(r.scenario) for r in records], dim)
    _array(group, "baseline_scenario", baselines, dim)
    _array(group, "name", [isnothing(r.scenario) ? "" : r.scenario.name for r in records], dim)
    _array(group, "description", [isnothing(r.scenario) ? "" : r.scenario.description for r in records], dim)
    for (name, field) in (("application_outcome", :outcome), ("termination_status", :termination),
            ("primal_status", :primal), ("usable_for_regression", :usable), ("objective", :objective))
        _array(group, name, [getproperty(r, field) for r in prepared], dim)
    end
    _array(group, "solve_time", [r.solve_time for r in prepared], dim; units="s")
end

function _write_contingencies(root, prepared)
    group = ZarrCore.zgroup(root, "contingencies")
    offsets = cumsum(Int64[0; [length(r.events) for r in prepared]])
    _array(group, "event_offset", offsets, ("scenario_boundary",))
    events = reduce(vcat, [r.events for r in prepared])
    _array(group, "event", collect(Int64, 0:(length(events) - 1)), ("event",))
    for (field, type) in ((:event_order, Int64), (:event_type, String), (:asset_type, String),
            (:asset_id, Int64), (:asset_id_text, String), (:available_power_fraction, Float64),
            (:application_status, String), (:message, String))
        _array(group, string(field), type[getproperty(event, field) for event in events], ("event",))
    end
end

function _target_valid(row, kind, id, value, endpoints)
    row.usable && isfinite(value) || return false
    _value(row.inputs, kind, id, "status") == 1 || return false
    _value(row.solution, kind, id, "status") == 0 && return false
    return all(node -> _value(row.inputs, "junction", node, "status") == 1, endpoints)
end

function _write_graph(root, graph, prepared, scenario_rows)
    topology = ZarrCore.zgroup(root, "topology")
    inputs = ZarrCore.zgroup(root, "inputs")
    targets = ZarrCore.zgroup(root, "targets")
    _array(inputs, "scenario", scenario_rows, ("scenario",))
    _array(targets, "scenario", scenario_rows, ("scenario",))
    for (kind, connections) in _CONNECTIONS
        haskey(graph, kind) || continue
        ids = graph[kind]
        _array(topology, kind, ids, (kind,))
        _array(inputs, kind, ids, (kind,))
        for connection in connections
            name = kind * "_" * connection
            _array(topology, name, graph[name], (kind,))
        end
        for (field, units) in _input_fields(kind)
            values = [_value(row.inputs, kind, id, field) for id in ids, row in prepared]
            _array(inputs, kind * "_" * field, values, (kind, "scenario"); units)
        end
    end
    for (kind, field, name, units) in _TARGET_FIELDS
        haskey(graph, kind) || continue
        ids = graph[kind]
        endpoints = kind == "junction" ? fill((), length(ids)) :
            collect(zip(graph[kind * "_fr_junction"], graph[kind * "_to_junction"]))
        values = [_value(row.solution, kind, id, field) for id in ids, row in prepared]
        valid = [_target_valid(row, kind, ids[i], values[i, j], endpoints[i])
            for i in eachindex(ids), (j, row) in enumerate(prepared)]
        _array(targets, kind, ids, (kind,))
        _array(targets, name, values, (kind, "scenario"); units)
        _array(targets, name * "_valid", valid, (kind, "scenario"))
    end
end

function _write_steady_state_zarr(path, base_case, records; source_case_id, provenance)
    isempty(records) && throw(ArgumentError("provide at least one scenario record"))
    isempty(source_case_id) && throw(ArgumentError("provide a source case identifier"))
    destination = abspath(path)
    isdir(dirname(destination)) || throw(ArgumentError("the destination parent directory must exist"))
    (ispath(destination) || islink(destination)) && throw(ArgumentError("destination already exists: $destination"))

    by_id = Dict{String,Int}()
    for (i, record) in enumerate(records)
        id = record.scenario_id
        if isempty(id) || haskey(by_id, id)
            throw(ArgumentError("scenario IDs must be nonempty and unique, got $(repr(id))"))
        end
        if isempty(record.operating_point_id) || isempty(record.split_group_id)
            throw(ArgumentError("scenario $id needs nonempty operating point and split group IDs"))
        end
        if !isempty(record.run_id) && !haskey(provenance, record.run_id)
            throw(ArgumentError("scenario $id references missing run metadata $(repr(record.run_id))"))
        end
        by_id[id] = i
    end
    baselines = _baseline_rows(records, by_id)
    graph = _topology(base_case)
    prepared = [_prepare(record, graph) for record in records]
    scenario_rows = collect(Int64, 0:(length(records) - 1))
    attrs = Dict{String,Any}("schema_name" => "gasmodels_steady_state", "schema_version" => 1,
        "source_case_id" => source_case_id, "graph_id" => _graph_id(graph), "created_at_utc" => string(now(UTC), 'Z'))

    mktempdir(dirname(destination); prefix=".gasmodels-zarr-") do staging
        root = ZarrCore.zgroup(ZarrCore.DirectoryStore(staging), "", 3; attrs)
        _write_scenarios(root, records, prepared, scenario_rows, baselines)
        _write_contingencies(root, prepared)
        _write_graph(root, graph, prepared, scenario_rows)
        ZarrCore.zgroup(root, "provenance"; attrs=Dict("runs" => provenance))
        mv(staging, destination)
    end
    return destination
end
