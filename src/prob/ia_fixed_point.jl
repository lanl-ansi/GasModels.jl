# Fixed point of the Inner Approximation: attaching it to a gas model and reading its values

function _prepare_ia_fixed_point!(gm::AbstractGasModel)
    raw = get(gm.ext, :fixed_point, nothing)
    isnothing(raw) && @_error("the IA requires a fixed point: set `gm.ext[:fixed_point] = previous_result`")
    ia_ext = get!(gm.ext, :ia, Dict{Symbol,Any}())

    fp = parse_solution(raw, gm.data)  # handles result dict, solution dict, or JSON file
    _complete_ia_fixed_point!(fp)

    ia_ext[:fixed_point] = fp
    # [not used] Flow reversal is set by `build_ia_model(...; reversal_allowed)`; this stored copy
    # was never read, so setting `gm.ext[:reversal_allowed]` had no effect.
    # ia_ext[:reversal_allowed] = _ia_reversal_allowed(gm)
    return fp
end

#= [not used] reversal_allowed from gm.ext, from before it became a build_ia_model keyword
function _ia_reversal_allowed(gm::AbstractGasModel)::Bool
    ia_ext = get(gm.ext, :ia, Dict{Symbol,Any}())
    value = get(ia_ext, :reversal_allowed, get(gm.ext, :reversal_allowed, false))
    value isa Bool || @_error("IA `reversal_allowed` must be true or false")
    return value
end
=#

function _complete_ia_fixed_point!(fp::AbstractDict)
    if haskey(fp, "nw")
        for (_, nw_fp) in fp["nw"]
            _complete_ia_fixed_point_nw!(nw_fp)
        end
    else
        _complete_ia_fixed_point_nw!(fp)
    end
    return fp
end

function _complete_ia_fixed_point_nw!(fp::AbstractDict)
    for (_, junc) in get(fp, "junction", Dict())
        if !haskey(junc, "psqr") && haskey(junc, "p")
            junc["psqr"] = junc["p"]^2
        end
    end

    for (_, comp) in get(fp, "compressor", Dict())
        if !haskey(comp, "rsqr") && haskey(comp, "r")
            comp["rsqr"] = comp["r"]^2
        end
    end

    return fp
end

#Helper1 
function _ia_fixed_point(gm::AbstractGasModel, n::Int = nw_id_default)
    fp = gm.ext[:ia][:fixed_point]
    if haskey(fp, "nw")
        nws = fp["nw"]
        return get(nws, string(n), get(nws, n, nothing))
    end

    return fp
end
#Helper1 
function _ia_fp_value(gm::AbstractGasModel, n::Int, comp::Symbol, id, field::String)
    fp = _ia_fixed_point(gm, n)
    isnothing(fp) && @_error("fixed point missing network $(n)")

    comp_key = string(comp)
    haskey(fp, comp_key) || @_error("fixed point missing $(comp)")

    comp_dict = fp[comp_key]
    item = get(comp_dict, string(id), get(comp_dict, id, nothing))

    isnothing(item) && @_error("fixed point missing $(comp)[$(id)]")
    haskey(item, field) || @_error("fixed point missing $(comp)[$(id)][\"$(field)\"]")

    return item[field]
end
