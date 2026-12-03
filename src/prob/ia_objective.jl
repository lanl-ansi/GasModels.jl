# Objective of the Inner Approximation: the certified widths of the withdrawal-role inputs,
# aggregated by one of three objectives (sum, log, max-min)


"Withdrawal-role target inputs (deliveries, and transfers with withdrawal_min ≥ 0) as (input index, physical range)."
function _ia_withdrawal_targets(gm::AbstractGasModel, n::Int, input_map)
    deliveries = [
        (idx, ref(gm, n, :delivery, k)["withdrawal_max"] - ref(gm, n, :delivery, k)["withdrawal_min"])
        for (k, idx) in sort(collect(input_map[:delivery]))
    ]
    transfers = [
        (idx, ref(gm, n, :transfer, k)["withdrawal_max"] - ref(gm, n, :transfer, k)["withdrawal_min"])
        for (k, idx) in sort(collect(input_map[:transfer]))
        if ref(gm, n, :transfer, k)["withdrawal_min"] >= 0
    ]
    return vcat(deliveries, transfers)
end

#= [not used for the paper] compressor-ratio targets, for ratios in the objective
"Compressor-ratio inputs as (input index, physical range of α = r²)."
function _ia_ratio_targets(gm::AbstractGasModel, n::Int, input_map)
    return [
        (idx, ref(gm, n, :compressor, k)["c_ratio_max"]^2 - ref(gm, n, :compressor, k)["c_ratio_min"]^2)
        for (k, idx) in sort(collect(input_map[:compressor_ratio]))
    ]
end
=#

"""
Width terms wⱼ = ℓ_u^+[j] + ℓ_u^-[j] (model units, no normalization) for `targets` =
[(input index, physical range)]. Targets with a zero physical range, and targets in
`exclude_inputs`, are left out.
"""
function _ia_widths(ℓ_u_plus, ℓ_u_minus, targets; exclude_inputs=Set{Int}())
    return [
        ℓ_u_plus[idx] + ℓ_u_minus[idx]
        for (idx, range) in targets
        if range > 0.0 && !(idx in exclude_inputs)
    ]
end

#= [not used for the paper] normalized widths wⱼ / sⱼ
"""
Normalized width terms wⱼ / sⱼ for `targets` = [(input index, physical range)], with the
scale sⱼ chosen by `normalization`:
  - `:none`       : sⱼ = 1 (widths in model units: per-unit flow, or α for ratios)
  - `:range`      : sⱼ = physical range
  - `:achievable` : sⱼ = `achievable[j]`, the width j reaches when it alone is maximized
                    (see `compute_ia_achievable_widths`)
Targets whose scale is ≤ `exclude_tol` × the largest scale (zero range, or not movable at all
at this operating point), and targets in `exclude_inputs`, are excluded.
"""
function _ia_normalized_widths(ℓ_u_plus, ℓ_u_minus, targets, normalization::Symbol, achievable;
                               exclude_tol::Real=1e-4, exclude_inputs=Set{Int}())
    isempty(targets) && return JuMP.AffExpr[]
    scales = if normalization == :none
        ones(length(targets))
    elseif normalization == :range
        [range for (_, range) in targets]
    elseif normalization == :achievable
        isnothing(achievable) && @_error("normalization = :achievable requires the `achievable` widths")
        [get(achievable, idx, 0.0) for (idx, _) in targets]
    else
        @_error("unknown IA normalization $(normalization); use :none, :range, or :achievable")
    end
    largest = maximum(scales)
    return [
        (ℓ_u_plus[idx] + ℓ_u_minus[idx]) / scale
        for ((idx, range), scale) in zip(targets, scales)
        if range > 0.0 && scale > exclude_tol * largest && !(idx in exclude_inputs)
    ]
end
=#

"""
Aggregate width terms into one objective expression:
  - `:sum`    : Σ terms
  - `:log`    : Σ log(term + δ), δ = `log_offset` (maximizes box volume as δ → 0)
  - `:maxmin` : t with t ≤ term for every term
"""
function _ia_aggregate!(model, terms, objective::Symbol; log_offset::Real=1e-6)
    isempty(terms) && return JuMP.AffExpr(0.0)
    if objective == :sum
        return sum(terms)
    elseif objective == :log
        z = JuMP.@variable(model, [1:length(terms)])
        for (i, term) in enumerate(terms)
            JuMP.@constraint(model, z[i] <= log(term + log_offset))
        end
        return sum(z)
    elseif objective == :maxmin
        t = JuMP.@variable(model, lower_bound = 0.0)
        for term in terms
            JuMP.@constraint(model, term >= t)
        end
        return 1.0 * t
    else
        @_error("unknown IA objective $(objective); use :sum, :log, or :maxmin")
    end
end

"""
Add objective: maximize the flexibility of withdrawal-role inputs (deliveries and
transfers with withdrawal_min >= 0).

With wⱼ = ℓ_u^+[j] + ℓ_u^-[j] the certified width of input j (no normalization), `objective`
aggregates the widths:
  - `:sum`    : max Σ wⱼ (any split with the same total is optimal)
  - `:log`    : max Σ log(wⱼ + δ), δ = `log_offset` (box volume / proportional fairness)
  - `:maxmin` : max min wⱼ
Inputs in `exclude_inputs` are left out.

If `ε_secondary` is provided, a secondary term is added with weight ε that
rewards flexibility on every state and every input NOT already in the primary
objective (compressor ratios, receipts, and any non-withdrawal-role transfers).
This is a lexicographic tie-break: for small enough ε it leaves the primary
optimum essentially unchanged, while pushing otherwise-"don't-care" variables
(free at zero cost to the primary objective) outward instead of leaving them
at an arbitrary interior value. Note this secondary term is itself a single
summed objective across many variables, so it is subject to the same
redistribution degeneracy as the primary term: any split that hits the same
sum total is equally optimal, so ties among items in the secondary sum can be
broken arbitrarily by the solver.
"""
function _add_ia_objective!(
    model, gm::AbstractGasModel, n::Int, n_states, n_inputs,
    ℓ_x_plus, ℓ_x_minus, ℓ_u_plus, ℓ_u_minus,
    r_plus, r_minus,
    input_map;
    ε_secondary::Union{Nothing,Real}=nothing,
    objective::Symbol=:sum,
    log_offset::Real=1e-6,
    exclude_inputs=Set{Int}()
    # [not used for the paper]
    # normalization::Union{Nothing,Symbol}=nothing,
    # achievable=nothing,
    # joint_ratios::Bool=false,
    # ratio_weight::Real=0.0
)
    @info "Adding objective function (objective=$objective)"

    withdrawal_targets = _ia_withdrawal_targets(gm, n, input_map)
    target_idxs = [idx for (idx, _) in withdrawal_targets]
    terms = _ia_widths(ℓ_u_plus, ℓ_u_minus, withdrawal_targets; exclude_inputs=exclude_inputs)
    primary = _ia_aggregate!(model, terms, objective; log_offset=log_offset)

    #= [not used for the paper] ratios in the objective (joint, or as a weighted secondary term)
    ratio_targets = _ia_ratio_targets(gm, n, input_map)
    joint_ratios && append!(target_idxs, [idx for (idx, _) in ratio_targets])
    targets = joint_ratios ? vcat(withdrawal_targets, ratio_targets) : withdrawal_targets
    terms = _ia_normalized_widths(ℓ_u_plus, ℓ_u_minus, targets, normalization, achievable; exclude_inputs=exclude_inputs)
    primary = _ia_aggregate!(model, terms, objective; log_offset=log_offset)
    model[:ia_primary] = primary
    if ratio_weight > 0.0
        ratio_terms = _ia_normalized_widths(ℓ_u_plus, ℓ_u_minus, ratio_targets, normalization, achievable)
        primary = primary + ratio_weight * _ia_aggregate!(model, ratio_terms, objective; log_offset=log_offset)
    end
    =#

    if isnothing(ε_secondary)
        JuMP.@objective(model, JuMP.MOI.MAX_SENSE, primary)
        @info "Objective function added ($(length(terms)) target widths)"
    else
        other_input_idxs = setdiff(1:n_inputs, target_idxs)
        secondary = sum(ℓ_x_plus[i] + ℓ_x_minus[i] for i in 1:n_states) +
                    sum(ℓ_u_plus[j] + ℓ_u_minus[j] for j in other_input_idxs)
        JuMP.@objective(model, JuMP.MOI.MAX_SENSE, primary + ε_secondary * secondary)
        @info "Objective function added (primary: $(length(terms)) target widths; ε_secondary=$(ε_secondary) over $(n_states) states + $(length(other_input_idxs)) other inputs)"
    end
end
