# Entry points for the Inner Approximation (IA) at a given fixed point:
# `solve_ia_flexibility` builds and solves the IA model (`build_ia_model`) with one of three
# objectives; `ia_inflexible_inputs` / `compute_ia_achievable_widths` screen the inputs.


#= [not used] Original entry points, from before the matrix-based IA (`build_ia_model`).
They do not run: `build_ia` calls `variable_ia`, `constraint_ia_mass_flow_balance`, and
`constraint_ia_pipe_weymouth`, which are not defined anywhere. Use `solve_ia_flexibility`.

"entry point into running the ia problem"
function solve_ia(file, model_type, optimizer; kwargs...)

    return run_model(
        file,
        model_type,
        optimizer,
        build_ia;
        solution_processors = [
            # sol_psqr_to_p!,
            # sol_compressor_p_to_r!,
            # sol_regulator_p_to_r!,
        ],
        kwargs...,
    )
end


"Helper function to run a version of the ia problem which uses nominal values as bounds on gas consumption and production rather than
the physical engineering bounds on consumption and production. This allows the seperatation of engineering limits from a specific proposed
usage scenario"
function solve_ia_nominal(file, model_type, optimizer; kwargs...)
    return run_model(
        file,
        model_type,
        optimizer,
        build_ia;
        ref_extensions = [ref_nominal_flow_as_capacity!],
        solution_processors = [
            sol_psqr_to_p!,
            sol_compressor_p_to_r!,
            sol_regulator_p_to_r!,
        ],
        kwargs...,
    )
end


""
function solve_soc_ia(file, optimizer; kwargs...)
    return solve_ia(file, CRDWPGasModel, optimizer; kwargs...)
end


""
function solve_dwp_ia(file, optimizer; kwargs...)
    return solve_ia(file, DWPGasModel, optimizer; kwargs...)
end

"construct the ia problem"
function build_ia(gm::AbstractGasModel)
    # bounded_compressors = Dict(
    #     x for x in ref(gm, :compressor) if
    #     _calc_is_compressor_energy_bounded(
    #         get_specific_heat_capacity_ratio(gm.data),
    #         get_gas_specific_gravity(gm.data),
    #         get_temperature(gm.data),
    #         x.second
    #     )
    # )
    _prepare_ia_fixed_point!(gm)

    variable_ia(gm)
    @info "Added variables"
    # objective_min_economic_costs(gm)

    for (i, junction) in ref(gm, :junction)
        constraint_ia_mass_flow_balance(gm, i)

    #     if (junction["junction_type"] == 1)
    #         constraint_ia_pressure(gm, i)
    #     end
    end

    for i in ids(gm, :pipe)
        # constraint_pipe_pressure(gm, i)
        # constraint_pipe_mass_flow(gm, i)
        constraint_ia_pipe_weymouth(gm, i)
    end

    # for i in ids(gm, :compressor)
    #     # constraint_compressor_ratios(gm, i)
    #     # constraint_compressor_mass_flow(gm, i)
    #     constraint_ia_compressor_ratio_value(gm, i)
    # end

    # for i in keys(bounded_compressors)
    #     constraint_compressor_energy(gm, i)
    # end


end
=#


#= [not used for the paper] two-step approach: certify compressor-ratio ranges after the withdrawals
"""
    set_ia_ratio_stage!(model, gm, n; hold=:widths, objective=:sum, tolerance=1e-6, ...)

Second stage of the two-step approach. After `model` has been optimized for the withdrawal
inputs (typically with `ratio_mode = :fixed`), release the compressor-ratio widths and replace
the objective by their aggregate (`objective`, default `:sum` of the α = r² widths), while
holding the withdrawal result:
  - `hold = :widths`    : every withdrawal width ℓ_u^± stays at least (1 - `tolerance`) × its
                          stage-one value, so the certified withdrawal box is unchanged
  - `hold = :objective` : only the withdrawal objective (`model[:ia_primary]`) is held at its
                          optimum; widths may be redistributed among the withdrawals
The caller then re-optimizes `model`. Returns the stage-one withdrawal objective value.
"""
function set_ia_ratio_stage!(
    model, gm::AbstractGasModel, n::Int=nw_id_default;
    hold::Symbol=:widths,
    objective::Symbol=:sum,
    normalization::Union{Nothing,Symbol}=nothing,
    achievable=nothing,
    log_offset::Real=1e-6,
    tolerance::Real=1e-6
)
    normalization = something(normalization, :none)
    p_star = JuMP.value(model[:ia_primary])
    input_map = build_ia_input_map(gm, n)
    ℓ_u_plus, ℓ_u_minus = model[:ℓ_u_plus], model[:ℓ_u_minus]

    if hold == :widths
        # Read every stage-one value first: adding a constraint invalidates the solution
        held = [(ℓ, JuMP.value(ℓ)) for (idx, _) in _ia_withdrawal_targets(gm, n, input_map)
                for ℓ in (ℓ_u_plus[idx], ℓ_u_minus[idx])]
        for (ℓ, v) in held
            JuMP.@constraint(model, ℓ >= (1 - tolerance) * v)
        end
    elseif hold == :objective
        JuMP.@constraint(model, model[:ia_primary] >= p_star - tolerance * max(abs(p_star), 1e-12))
    else
        @_error("unknown hold $(hold); use :widths or :objective")
    end

    # Release ratios that stage one held at the fixed point
    for idx in values(input_map[:compressor_ratio]), ℓ in (ℓ_u_plus[idx], ℓ_u_minus[idx])
        if JuMP.is_fixed(ℓ)
            JuMP.unfix(ℓ)
            JuMP.set_lower_bound(ℓ, 0.0)
        end
    end

    ratio_terms = _ia_normalized_widths(ℓ_u_plus, ℓ_u_minus, _ia_ratio_targets(gm, n, input_map), normalization, achievable)
    JuMP.@objective(model, JuMP.MOI.MAX_SENSE, _ia_aggregate!(model, ratio_terms, objective; log_offset=log_offset))
    return p_star
end
=#


"""
    compute_ia_achievable_widths(gm, n, optimizer; kwargs...)

For every withdrawal-role input, the largest certified width it can have when it alone is
maximized. Other inputs are left free; widening them can only shrink the maximized one, so
this equals its individual maximum. Returns Dict(input index => width) in model units.
`kwargs` are passed to `build_ia_model` (e.g. `π_scale`, `ratio_mode`).
"""
function compute_ia_achievable_widths(gm::AbstractGasModel, n::Int, optimizer; ratio_mode::Symbol=:free, kwargs...)
    model = build_ia_model(gm, n; objective=:sum, ratio_mode=ratio_mode, kwargs...)
    JuMP.set_optimizer(model, optimizer)
    input_map = build_ia_input_map(gm, n)
    idxs = [idx for (idx, _) in _ia_withdrawal_targets(gm, n, input_map)]
    # [not used for the paper] also the compressor ratios:
    # include_ratios && append!(idxs, [idx for (idx, _) in _ia_ratio_targets(gm, n, input_map)])

    ℓp, ℓm = model[:ℓ_u_plus], model[:ℓ_u_minus]
    achievable = Dict{Int,Float64}()
    for j in idxs
        JuMP.@objective(model, JuMP.MOI.MAX_SENSE, ℓp[j] + ℓm[j])
        JuMP.optimize!(model)
        JuMP.is_solved_and_feasible(model) ||
            @_error("achievable-width solve for input $(j) ended with $(JuMP.termination_status(model))")
        achievable[j] = JuMP.value(ℓp[j] + ℓm[j])
    end
    return achievable
end


"""
    ia_inflexible_inputs(gm, n, optimizer; tolerance_si=1e-3, kwargs...)

Withdrawal-role inputs that cannot move at this operating point: their achievable width
(the width when that input alone is maximized) is below `tolerance_si` (kg/s). Returns
`(inflexible::Set{Int}, achievable::Dict{Int,Float64})`, with widths in per-unit.
`kwargs` are passed to `build_ia_model`.
"""
function ia_inflexible_inputs(gm::AbstractGasModel, n::Int, optimizer; tolerance_si::Real=1e-3, kwargs...)
    achievable = compute_ia_achievable_widths(gm, n, optimizer; kwargs...)
    base_flow = gm.ref[:it][gm_it_sym][:base_flow]
    inflexible = Set(j for (j, w) in achievable if w * base_flow < tolerance_si)
    return inflexible, achievable
end


"""
    solve_ia_flexibility(gm, n, optimizer; objective=:sum, tolerance_si=1e-3, kwargs...)

Build and solve the IA with one of three objectives over the withdrawal-role inputs, with
widths wⱼ in physical units (no normalization):
  - `:sum`    : max Σ wⱼ
  - `:log`    : max Σ log(wⱼ + δ), with δ = `tolerance_si` (kg/s)
  - `:maxmin` : max minⱼ wⱼ over the inputs that can move. Inputs whose achievable width is
                below `tolerance_si` are found first (`ia_inflexible_inputs`) and left out.
`kwargs` are passed to `build_ia_model` (e.g. `π_scale`, `ratio_mode`).
Returns `(model, inflexible)`; `inflexible` is empty unless `objective = :maxmin`.
"""
function solve_ia_flexibility(gm::AbstractGasModel, n::Int, optimizer; objective::Symbol=:sum, tolerance_si::Real=1e-3, kwargs...)
    inflexible = Set{Int}()
    if objective == :maxmin
        inflexible, _ = ia_inflexible_inputs(gm, n, optimizer; tolerance_si=tolerance_si, kwargs...)
    end
    model = build_ia_model(
        gm, n; objective=objective,
        log_offset_si=(objective == :log ? tolerance_si : nothing),
        exclude_inputs=inflexible, kwargs...
    )
    JuMP.set_optimizer(model, optimizer)
    JuMP.optimize!(model)

    #= [not used for the paper] two-step approach (kwarg `ratio_stage::Bool=false`): with
    `ratio_mode = :fixed`, release the ratios and maximize the sum of their widths with every
    withdrawal width held at its step-one value (`set_ia_ratio_stage!`).
    if ratio_stage
        JuMP.is_solved_and_feasible(model) || return model, inflexible
        # Record the stage-one withdrawal widths before the model is re-optimized
        stage_one = Dict(idx => (JuMP.value(model[:ℓ_u_plus][idx]), JuMP.value(model[:ℓ_u_minus][idx]))
                         for (idx, _) in _ia_withdrawal_targets(gm, n, build_ia_input_map(gm, n)))
        model[:ia_stage_one_widths] = stage_one
        model[:ia_stage_one_status] = JuMP.termination_status(model)
        set_ia_ratio_stage!(model, gm, n)
        try
            JuMP.optimize!(model)
        catch e
            # A failed ratio stage leaves the stage-one withdrawal result valid
            model[:ia_stage_two_error] = sprint(showerror, e)
            @_warn("IA ratio stage failed: $(model[:ia_stage_two_error])")
        end
    end
    =#
    return model, inflexible
end
