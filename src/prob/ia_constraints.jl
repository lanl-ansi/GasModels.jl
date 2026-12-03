"""
Constraint generation for Inner Approximation optimization.

Uses matrix-based self-mapping with M and N decompositions:
    Δx = M·Δu + N·r(Δx, Δu)

where M = M^+ - M^- and N = N^+ - N^-.

Self-mapping sufficient conditions:
    ℓ_x^+ ≥ M^+·ℓ_u^+ + M^-·ℓ_u^- + N^+·r^+ - N^-·r^-
    ℓ_x^- ≥ M^+·ℓ_u^- + M^-·ℓ_u^+ - N^+·r^- + N^-·r^+
"""


"""
    build_ia_model(gm, n; optimizer=nothing, reversal_allowed=false, π_scale=1.0,
                   linear_only=false, ε_secondary=nothing, objective=:sum, log_offset=1e-6,
                   log_offset_si=nothing, exclude_inputs=Set{Int}(), ratio_mode=:free)

Build the Inner Approximation optimization model. To build and solve it with one of the three
objectives, see `solve_ia_flexibility`.

Creates a JuMP model with:
- Decision variables: ℓ_x^+, ℓ_x^-, ℓ_u^+, ℓ_u^-
- Auxiliary variables: r^+, r^- (residual bounds)
- Self-mapping constraints (matrix-based)
- Physical feasibility constraints
- Objective: flexibility of the withdrawal-role inputs (sum, log, or max-min of their
  certified widths; see `_add_ia_objective!` in ia_objective.jl)

# Arguments
- `gm::AbstractGasModel`: Gas model with fixed point attached
- `n::Int`: Network ID (default: 0)
- `optimizer`: JuMP optimizer (optional)
- `reversal_allowed::Bool`: Allow flow direction changes (default: false)
  * false: Tighter one-sided residual bounds, flow stays on same side of zero
  * true: Symmetric residual bounds, allows flow reversals
- `π_scale::Float64`: Pressure scaling factor (default: 1.0 = no scaling)
  Use π_scale ≈ 200 to improve conditioning
- `linear_only::Bool`: If true, pin the residual terms r^+, r^- to zero instead
  of bounding them from the Weymouth/bilinear curvature. This drops the
  nonconvex residual-bound constraints entirely, giving a pure LP relaxation
  of the self-mapping condition (default: false)
- `ε_secondary::Union{Nothing,Real}`: If set, adds a small secondary objective
  term (weight ε) that rewards flexibility on every other state/input variable
  not already in the primary (withdrawal) objective. This breaks ties among
  "don't-care" variables that are otherwise free at zero cost to the primary
  objective, at the (typically negligible) cost of ε in primary objective value.
  Default: `nothing` (no secondary term, matches original behavior).
- `objective::Symbol`: `:sum` (default, original behavior), `:log`, or `:maxmin`.
  See `_add_ia_objective!`.
- `log_offset::Real`: offset δ inside the `:log` objective, log(w + δ), in per-unit
  (default 1e-6).
- `log_offset_si`: δ in physical flow units (kg/s); overrides `log_offset`.
- `exclude_inputs`: input indices left out of the objective, e.g. inputs that cannot move at
  this operating point (see `ia_inflexible_inputs`).
- `ratio_mode::Symbol`: how compressor-ratio inputs are treated.
  * `:free` (default): ratio widths are free variables not in the objective, so
    their values are arbitrary (any width that does not cost the objective)
  * `:fixed`: ratio widths fixed to zero (ratios held at the fixed point)

Returns: JuMP model
"""
function build_ia_model(
    gm::AbstractGasModel,
    n::Int=nw_id_default;
    optimizer=nothing,
    reversal_allowed::Bool=false,
    π_scale::Float64=1.0,
    linear_only::Bool=false,
    ε_secondary::Union{Nothing,Real}=nothing,
    objective::Symbol=:sum,
    log_offset::Real=1e-6,
    log_offset_si::Union{Nothing,Real}=nothing,
    exclude_inputs=Set{Int}(),
    ratio_mode::Symbol=:free
    # [not used for the paper]
    # normalization::Union{Nothing,Symbol}=nothing,
    # achievable=nothing,
    # ratio_weight::Real=0.0
)
    @info "Building IA optimization model (linear_only=$linear_only, ε_secondary=$ε_secondary, objective=$objective, ratio_mode=$ratio_mode)"
    # [not used for the paper] ratio modes :joint and :objective
    ratio_mode in (:free, :fixed) ||
        @_error("unknown IA ratio_mode $(ratio_mode); use :free or :fixed")
    if !isnothing(log_offset_si)
        # δ given in physical flow units (kg/s); widths are per-unit
        log_offset = log_offset_si / gm.ref[:it][gm_it_sym][:base_flow]
    end

    # Compute coefficient matrices
    matrices = compute_ia_coefficient_matrices(gm, n, π_scale=π_scale)
    M_pos = matrices.M_pos
    M_neg = matrices.M_neg
    N_pos = matrices.N_pos
    N_neg = matrices.N_neg
    state_map = matrices.state_map
    input_map = matrices.input_map

    n_states = state_map[:dim]
    n_inputs = input_map[:dim]

    # Create JuMP model
    model = isnothing(optimizer) ? JuMP.Model() : JuMP.Model(optimizer)

    # Decision variables: state bounds
    JuMP.@variable(model, ℓ_x_plus[1:n_states] >= 0)
    JuMP.@variable(model, ℓ_x_minus[1:n_states] >= 0)

    # Decision variables: input bounds
    JuMP.@variable(model, ℓ_u_plus[1:n_inputs] >= 0)
    JuMP.@variable(model, ℓ_u_minus[1:n_inputs] >= 0)

    # Auxiliary variables: residual bounds
    JuMP.@variable(model, r_plus[1:n_states])
    JuMP.@variable(model, r_minus[1:n_states])

    @info "Variables created: $(n_states) states, $(n_inputs) inputs"

    if ratio_mode == :fixed
        # Hold compressor ratios at their fixed-point values
        for idx in values(input_map[:compressor_ratio])
            JuMP.fix(ℓ_u_plus[idx], 0.0; force=true)
            JuMP.fix(ℓ_u_minus[idx], 0.0; force=true)
        end
    end

    if linear_only
        # Pure linear self-mapping: ignore Weymouth/bilinear curvature entirely
        JuMP.@constraint(model, r_plus .== 0)
        JuMP.@constraint(model, r_minus .== 0)
        @info "Linear-only mode: residuals pinned to zero (no curvature terms)"
    else
        # Add residual bound constraints
        _add_residual_bound_constraints!(
            model, gm, n, state_map, input_map,
            ℓ_x_plus, ℓ_x_minus, ℓ_u_plus, ℓ_u_minus,
            r_plus, r_minus;
            reversal_allowed=reversal_allowed
        )
    end

    # Add self-mapping constraints
    _add_self_mapping_constraints!(
        model, M_pos, M_neg, N_pos, N_neg,
        ℓ_x_plus, ℓ_x_minus, ℓ_u_plus, ℓ_u_minus,
        r_plus, r_minus
    )

    # Add physical feasibility constraints
    _add_physical_bounds_constraints!(
        model, gm, n, state_map, input_map,
        ℓ_x_plus, ℓ_x_minus, ℓ_u_plus, ℓ_u_minus;
        reversal_allowed=reversal_allowed
    )

    # Add objective: maximize polytope volume
    _add_ia_objective!(
        model, gm, n, n_states, n_inputs,
        ℓ_x_plus, ℓ_x_minus, ℓ_u_plus, ℓ_u_minus,
        r_plus, r_minus,
        input_map;
        ε_secondary=ε_secondary,
        objective=objective,
        log_offset=log_offset,
        exclude_inputs=exclude_inputs
        # [not used for the paper]
        # normalization=normalization,
        # achievable=achievable,
        # joint_ratios=(ratio_mode == :joint),
        # ratio_weight=(ratio_mode == :objective ? ratio_weight : 0.0)
    )

    @info "Model construction complete"
    return model
end


"""
Add residual bound constraints: r^- ≤ r(Δx, Δu) ≤ r^+

Uses two inequalities for max operations (as user requested).
"""
function _add_residual_bound_constraints!(
    model, gm, n, state_map, input_map,
    ℓ_x_plus, ℓ_x_minus, ℓ_u_plus, ℓ_u_minus,
    r_plus, r_minus;
    reversal_allowed::Bool=false
)
    @info "Adding residual bound constraints (reversal_allowed=$reversal_allowed)"

    # Get pressure scaling factor
    π_scale = get(state_map, :π_scale, 1.0)

    row = 1

    # Weymouth residuals: γₑ(Δfₑ) = ωₑ(Δfₑ)²
    # With scaling: r̃ = r/π_scale, so r̃ ∈ [ω·ℓ²/π_scale, ...]

    for k in sort(collect(keys(ref(gm, n, :pipe))))
        pipe = ref(gm, n, :pipe, k)
        f_star = _ia_fp_value(gm, n, :pipe, k, "f")
        w = _calc_pipe_resistance(
            pipe,
            gm.ref[:it][gm_it_sym][:base_length],
            gm.ref[:it][gm_it_sym][:base_pressure],
            gm.ref[:it][gm_it_sym][:base_flow],
            gm.ref[:it][gm_it_sym][:sound_speed]
        )
        ω = 1.0 / w

        # Scale ω for scaled residuals
        ω_scaled = ω / π_scale

        flow_idx = state_map[:pipe_flow][k]

        if !reversal_allowed
            # Flow stays on same side of zero (enforced by physical bounds)
            if f_star > 0
                # Positive flow: r ∈ [0, ω·max(ℓ_f^-, ℓ_f^+)²]
                JuMP.@constraint(model, r_minus[row] == 0.0)
                # r^+ ≥ ω_scaled·(ℓ_f^-)² and r^+ ≥ ω_scaled·(ℓ_f^+)²
                JuMP.@constraint(model, r_plus[row] >= ω_scaled * ℓ_x_minus[flow_idx]^2)
                JuMP.@constraint(model, r_plus[row] >= ω_scaled * ℓ_x_plus[flow_idx]^2)
            else
                # Negative flow: r ∈ [-ω·max(ℓ_f^-, ℓ_f^+)², 0]
                JuMP.@constraint(model, r_plus[row] == 0.0)
                # -r^- ≥ ω_scaled·(ℓ_f^-)² and -r^- ≥ ω_scaled·(ℓ_f^+)²
                JuMP.@constraint(model, -r_minus[row] >= ω_scaled * ℓ_x_minus[flow_idx]^2)
                JuMP.@constraint(model, -r_minus[row] >= ω_scaled * ℓ_x_plus[flow_idx]^2)
            end
        else
            # Flow reversal allowed: the residual can take either sign, but |γ| ≤ ω·Δf²
            # (d(f|f|)/df = 2|f| changes at most at rate 2), so r ∈ [-ω·max(ℓ²), +ω·max(ℓ²)].
            # r⁺ ≥ ω·max(ℓ_f^-, ℓ_f^+)² and r⁻ ≤ -ω·max(ℓ_f^-, ℓ_f^+)², each as two inequalities.
            # The other sides need no bound: the self-mapping constraints only get harder as
            # r⁺ grows or r⁻ falls, so the optimum never goes past these values.
            # Conservative but valid for any flow direction.
            # TODO: Implement tighter bounds from Section 1.4.2 of research document
            JuMP.@constraint(model, r_plus[row] >= ω_scaled * ℓ_x_minus[flow_idx]^2)
            JuMP.@constraint(model, r_plus[row] >= ω_scaled * ℓ_x_plus[flow_idx]^2)
            JuMP.@constraint(model, -r_minus[row] >= ω_scaled * ℓ_x_minus[flow_idx]^2)
            JuMP.@constraint(model, -r_minus[row] >= ω_scaled * ℓ_x_plus[flow_idx]^2)
        end
        row += 1
    end

    # Compressor residuals: ηc(Δα, Δπᵢ) = Δα·Δπᵢ (bilinear)
    for k in sort(collect(keys(ref(gm, n, :compressor))))
        comp = ref(gm, n, :compressor, k)
        i = comp["fr_junction"]

        # Get ratio bounds
        if haskey(input_map[:compressor_ratio], k)
            ratio_idx = input_map[:compressor_ratio][k]
            ℓ_α_minus = ℓ_u_minus[ratio_idx]
            ℓ_α_plus = ℓ_u_plus[ratio_idx]
        else
            # No control: Δα = 0, residual = 0
            JuMP.@constraint(model, r_minus[row] == 0.0)
            JuMP.@constraint(model, r_plus[row] == 0.0)
            row += 1
            continue
        end

        # Get inlet pressure bounds
        pi_i_idx = get_state_index(state_map, :junction_psqr, i)
        if !isnothing(pi_i_idx)
            ℓ_π_minus = ℓ_x_minus[pi_i_idx]
            ℓ_π_plus = ℓ_x_plus[pi_i_idx]
        else
            # Inlet is slack: Δπᵢ = 0, residual = 0
            JuMP.@constraint(model, r_minus[row] == 0.0)
            JuMP.@constraint(model, r_plus[row] == 0.0)
            row += 1
            continue
        end

        # McCormick envelope: evaluate at 4 corners
        # r ∈ [min(corners), max(corners)]
        # Use constraints instead of evaluating corners directly

        # Lower bound: r^- ≤ all 4 corners
        JuMP.@constraint(model, r_minus[row] <= -ℓ_α_minus * (-ℓ_π_minus))
        JuMP.@constraint(model, r_minus[row] <= -ℓ_α_minus * ℓ_π_plus)
        JuMP.@constraint(model, r_minus[row] <= ℓ_α_plus * (-ℓ_π_minus))
        JuMP.@constraint(model, r_minus[row] <= ℓ_α_plus * ℓ_π_plus)

        # Upper bound: r^+ ≥ all 4 corners
        JuMP.@constraint(model, r_plus[row] >= -ℓ_α_minus * (-ℓ_π_minus))
        JuMP.@constraint(model, r_plus[row] >= -ℓ_α_minus * ℓ_π_plus)
        JuMP.@constraint(model, r_plus[row] >= ℓ_α_plus * (-ℓ_π_minus))
        JuMP.@constraint(model, r_plus[row] >= ℓ_α_plus * ℓ_π_plus)

        row += 1
    end

    # Mass balance residuals: always zero (linear equation, no approximation)
    # This applies to ALL junctions (both slack and non-slack)
    for k in sort(collect(keys(ref(gm, n, :junction))))
        JuMP.@constraint(model, r_minus[row] == 0.0)
        JuMP.@constraint(model, r_plus[row] == 0.0)
        row += 1
    end

    @info "Residual bound constraints added"
end


"""
Add self-mapping constraints using M and N matrices.

Upper bound: ℓ_x^+ ≥ M^+·ℓ_u^+ + M^-·ℓ_u^- + N^+·r^+ - N^-·r^-
Lower bound: ℓ_x^- ≥ M^+·ℓ_u^- + M^-·ℓ_u^+ - N^+·r^- + N^-·r^+
"""
function _add_self_mapping_constraints!(
    model, M_pos, M_neg, N_pos, N_neg,
    ℓ_x_plus, ℓ_x_minus, ℓ_u_plus, ℓ_u_minus,
    r_plus, r_minus
)
    @info "Adding self-mapping constraints"

    n_states = size(M_pos, 1)

    # Upper bound: ℓ_x^+ ≥ M^+·ℓ_u^+ + M^-·ℓ_u^- + N^+·r^+ - N^-·r^-
    for i in 1:n_states
        JuMP.@constraint(
            model,
            ℓ_x_plus[i] >=
                sum(M_pos[i, j] * ℓ_u_plus[j] for j in 1:length(ℓ_u_plus)) +
                sum(M_neg[i, j] * ℓ_u_minus[j] for j in 1:length(ℓ_u_minus)) +
                sum(N_pos[i, k] * r_plus[k] for k in 1:n_states) -
                sum(N_neg[i, k] * r_minus[k] for k in 1:n_states)
        )
    end

    # Lower bound: ℓ_x^- ≥ M^+·ℓ_u^- + M^-·ℓ_u^+ - N^+·r^- + N^-·r^+
    for i in 1:n_states
        JuMP.@constraint(
            model,
            ℓ_x_minus[i] >=
                sum(M_pos[i, j] * ℓ_u_minus[j] for j in 1:length(ℓ_u_minus)) +
                sum(M_neg[i, j] * ℓ_u_plus[j] for j in 1:length(ℓ_u_plus)) -
                sum(N_pos[i, k] * r_minus[k] for k in 1:n_states) +
                sum(N_neg[i, k] * r_plus[k] for k in 1:n_states)
        )
    end

    @info "Self-mapping constraints added"
end


"""
Add physical feasibility constraints.

Ensures state/input bounds respect physical limits:
- Pressure: within allowed range
- Flow: within capacity limits
- Compressor ratio: within operational bounds

# Arguments
- `reversal_allowed::Bool`: If false (default), adds constraints to keep flow
  on same side of zero. If true, allows flow direction changes.
"""
function _add_physical_bounds_constraints!(
    model, gm, n, state_map, input_map,
    ℓ_x_plus, ℓ_x_minus, ℓ_u_plus, ℓ_u_minus;
    reversal_allowed::Bool=false
)
    @info "Adding physical feasibility constraints (reversal_allowed=$reversal_allowed)"

    # Pipe flow bounds

    for k in sort(collect(keys(ref(gm, n, :pipe))))
        pipe = ref(gm, n, :pipe, k)
        f_star = _ia_fp_value(gm, n, :pipe, k, "f")
        flow_idx = state_map[:pipe_flow][k]

        # Physical limits from data
        f_min = pipe["flow_min"]
        f_max = pipe["flow_max"]

        if !reversal_allowed
            # No flow reversal: additional constraints to keep flow on same side of zero
            if f_star > 0
                # Flow must stay non-negative
                JuMP.@constraint(model, f_star - ℓ_x_minus[flow_idx] >= 0.0)
                # Upper bound from data
                JuMP.@constraint(model, f_star + ℓ_x_plus[flow_idx] <= f_max)
            elseif f_star < 0
                # Flow must stay non-positive
                JuMP.@constraint(model, f_star + ℓ_x_plus[flow_idx] <= 0.0)
                # Lower bound from data
                JuMP.@constraint(model, f_star - ℓ_x_minus[flow_idx] >= f_min)
            else
                # f_star = 0: This is ambiguous, for now just use data bounds
                # TODO: Handle f_star = 0 case properly when reversal_allowed is implemented
                JuMP.@constraint(model, f_star - ℓ_x_minus[flow_idx] >= f_min)
                JuMP.@constraint(model, f_star + ℓ_x_plus[flow_idx] <= f_max)
            end
        else
            # Flow reversal allowed: just use data bounds
            JuMP.@constraint(model, f_star - ℓ_x_minus[flow_idx] >= f_min)
            JuMP.@constraint(model, f_star + ℓ_x_plus[flow_idx] <= f_max)
        end
    end

    # Compressor flow bounds
    for k in sort(collect(keys(ref(gm, n, :compressor))))
        comp = ref(gm, n, :compressor, k)
        f_star = _ia_fp_value(gm, n, :compressor, k, "f")
        flow_idx = state_map[:compressor_flow][k]

        f_min = comp["flow_min"]
        f_max = comp["flow_max"]

        JuMP.@constraint(model, f_star - ℓ_x_minus[flow_idx] >= f_min)
        JuMP.@constraint(model, f_star + ℓ_x_plus[flow_idx] <= f_max)
    end

    # Junction pressure bounds
    # Get pressure scaling factor
    π_scale = get(state_map, :π_scale, 1.0)

    for k in sort(collect(keys(ref(gm, n, :junction))))
        junction = ref(gm, n, :junction, k)
        junction["junction_type"] == 1 && continue  # Skip slack

        pi_idx = state_map[:junction_psqr][k]
        pi_star = _ia_fp_value(gm, n, :junction, k, "psqr")

        p_min = junction["p_min"]
        p_max = junction["p_max"]
        pi_min = p_min^2
        pi_max = p_max^2

        # Scale pressure bounds
        pi_star_scaled = pi_star / π_scale
        pi_min_scaled = pi_min / π_scale
        pi_max_scaled = pi_max / π_scale

        JuMP.@constraint(model, pi_star_scaled - ℓ_x_minus[pi_idx] >= pi_min_scaled)
        JuMP.@constraint(model, pi_star_scaled + ℓ_x_plus[pi_idx] <= pi_max_scaled)
    end

    # Compressor ratio bounds
    for k in sort(collect(keys(ref(gm, n, :compressor))))
        comp = ref(gm, n, :compressor, k)
        haskey(input_map[:compressor_ratio], k) || continue

        ratio_idx = input_map[:compressor_ratio][k]

        # Get α* (r²)
        fp_comp = _ia_fixed_point(gm, n)["compressor"][string(k)]
        α_star = haskey(fp_comp, "rsqr") ? fp_comp["rsqr"] : fp_comp["r"]^2

        # Ratio limits
        c_ratio_min = comp["c_ratio_min"]
        c_ratio_max = comp["c_ratio_max"]
        α_min = c_ratio_min^2
        α_max = c_ratio_max^2

        JuMP.@constraint(model, α_star - ℓ_u_minus[ratio_idx] >= α_min)
        JuMP.@constraint(model, α_star + ℓ_u_plus[ratio_idx] <= α_max)
    end

    # Receipt bounds
    for k in sort(collect(keys(ref(gm, n, :receipt))))
        haskey(input_map[:receipt], k) || continue
        receipt = ref(gm, n, :receipt, k)
        receipt_idx = input_map[:receipt][k]

        fg_star = _ia_fp_value(gm, n, :receipt, k, "fg")
        fg_min = receipt["injection_min"]
        fg_max = receipt["injection_max"]

        JuMP.@constraint(model, fg_star - ℓ_u_minus[receipt_idx] >= fg_min)
        JuMP.@constraint(model, fg_star + ℓ_u_plus[receipt_idx] <= fg_max)
    end

    # Delivery bounds (non-slack only, slack deliveries are handled as state variables)
    for k in sort(collect(keys(ref(gm, n, :delivery))))
        haskey(input_map[:delivery], k) || continue
        delivery = ref(gm, n, :delivery, k)
        delivery_idx = input_map[:delivery][k]

        fd_star = _ia_fp_value(gm, n, :delivery, k, "fd")
        fd_min = delivery["withdrawal_min"]
        fd_max = delivery["withdrawal_max"]

        JuMP.@constraint(model, fd_star - ℓ_u_minus[delivery_idx] >= fd_min)
        JuMP.@constraint(model, fd_star + ℓ_u_plus[delivery_idx] <= fd_max)
    end

    # Transfer bounds (non-slack only, slack transfers are handled as state variables)
    for k in sort(collect(keys(ref(gm, n, :transfer))))
        haskey(input_map[:transfer], k) || continue
        transfer = ref(gm, n, :transfer, k)
        transfer_idx = input_map[:transfer][k]

        ft_star = _ia_fp_value(gm, n, :transfer, k, "ft")
        ft_min = transfer["withdrawal_min"]
        ft_max = transfer["withdrawal_max"]

        JuMP.@constraint(model, ft_star - ℓ_u_minus[transfer_idx] >= ft_min)
        JuMP.@constraint(model, ft_star + ℓ_u_plus[transfer_idx] <= ft_max)
    end

    # Slack receipt bounds (state variables, not inputs)
    for (k, receipt_idx) in state_map[:slack_receipt]
        receipt = ref(gm, n, :receipt, k)
        fg_star = _ia_fp_value(gm, n, :receipt, k, "fg")
        fg_min = receipt["injection_min"]
        fg_max = receipt["injection_max"]

        JuMP.@constraint(model, fg_star - ℓ_x_minus[receipt_idx] >= fg_min)
        JuMP.@constraint(model, fg_star + ℓ_x_plus[receipt_idx] <= fg_max)
    end

    # Slack delivery bounds (state variables, not inputs)
    for (k, delivery_idx) in state_map[:slack_delivery]
        delivery = ref(gm, n, :delivery, k)
        fd_star = _ia_fp_value(gm, n, :delivery, k, "fd")
        fd_min = delivery["withdrawal_min"]
        fd_max = delivery["withdrawal_max"]

        JuMP.@constraint(model, fd_star - ℓ_x_minus[delivery_idx] >= fd_min)
        JuMP.@constraint(model, fd_star + ℓ_x_plus[delivery_idx] <= fd_max)
    end

    # Slack transfer bounds (state variables, not inputs)
    for (k, transfer_idx) in state_map[:slack_transfer]
        transfer = ref(gm, n, :transfer, k)
        ft_star = _ia_fp_value(gm, n, :transfer, k, "ft")
        ft_min = transfer["withdrawal_min"]
        ft_max = transfer["withdrawal_max"]

        JuMP.@constraint(model, ft_star - ℓ_x_minus[transfer_idx] >= ft_min)
        JuMP.@constraint(model, ft_star + ℓ_x_plus[transfer_idx] <= ft_max)
    end

    @info "Physical feasibility constraints added"
end
