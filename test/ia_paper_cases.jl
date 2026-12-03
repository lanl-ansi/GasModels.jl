"""
Test cases for the IA paper: GasLib-40 and the case-6 scenarios. Included by `ia_paper.jl`.

Each case is built by a function returning an IA gas model with its fixed point attached:
  - `gaslib40_gm(φ)`              GasLib-40 at the GasLib nomination, deliveries on [0, φ × nominal]
  - `case6_gm(mutate_fp!, mutate_box!)` one case-6 scenario (see `CASE6_SCENARIOS`)
`PAPER_CASES` lists every case with the SCIP settings it is solved with.

GasLib-40 setup and flagged modifications
-----------------------------------------
Network: original ZIB GasLib-40 XML (~/Documents/GitHub/GasLib/data/GasLib-40.zip), parsed with
`GasModels.parse_gaslib`. Matches GasSteadySim's GasLib-40 example where applicable.
  1. Friction factor: `parse_gaslib` now uses log10 (Nikuradse); it previously used ln, giving
     λ ≈ 5.3× too low. GasSteadySim and GasSteadyHierarchicalNetworkPartitioningSim GasLib-40
     data still carry the ln values.
  2. Compressors: directionality forced to 1 (forward only; parse_gaslib sets 2 = bypass, which
     needs binaries) and c_ratio_min raised from 0.0 to 1.0 (no decompression). Ratios are chosen
     by the OGF at the fixed point and held fixed in the IA.
  3. Slack: source_1 at 50 bar, as in GasSteadySim (boundary_pslack {"38": 5000000}). GasLib only
     gives 0–80 barg bounds. Its receipt is dispatchable on [0, 2180.56] kg/s (GasLib source flowMax,
     10000 × 10³ Nm³/h) and balances the network; sources 2 and 3 stay at their nominations.
  4. Delivery max: GasLib has no meaningful delivery maximum (generic flowMax 10000 × 10³ Nm³/h on
     every node; the single scenario fixes each sink at 75 × 10³ Nm³/h = 16.354 kg/s). The IA box
     uses [0, φ × nominal].
  5. Gas properties from the XML via parse_gaslib: Z = 1.0, G = 0.641, a = 349.7 m/s.
  6. Compressor-station pressure limits (inlet ≥ 31.01 bar, outlet ≤ 71.01 bar) are NOT enforced by
     GasModels and are not imposed here (ENFORCE_COMPRESSOR_PRESSURE_LIMITS = false). With Z = 1 the
     nomination is infeasible under the 71.01 bar outlet limit (proven by SCIP). At the fixed point
     the outlets of stations 1 / 5 / 6 reach 72.6 / 77.1 / 75.9 bar.
Fixed point: OGF with every delivery pinned at its nomination (the GasSteadySim operating point).

Case-6 scenarios
----------------
Each scenario applies one change to the data the OGF fixed point is solved on (`mutate_fp!`) and one
to the data whose bounds define the IA box (`mutate_box!`), and is named after both:
`fp-<change>_box-<change>`, e.g. `fp-rcap30_box-base` (fixed point with receipt 1 capped at
30 kg/s, IA box with the original bounds). Changes: `base` (none), `rcap<c>` (receipt 1's injection
and nominal capped at c kg/s), `pmin<s>` (every junction's p_min × s). The case-6 fixed point is
solved with Ipopt's bound relaxation off (by default Ipopt relaxes bounds by ~1e-4 kg/s here);
GasLib-40's default fixed point already respects every bound.

Solver tolerance (both networks)
--------------------------------
SCIP's feasibility tolerance is 1e-7 per-unit (default 1e-6). The residual bounds r ≥ ω·ℓ² hold
only up to this tolerance, so for pipes whose bound is about that small the solver can drop the
curvature term. At 1e-6 that is worth up to 0.083 kg/s on GasLib-40 (about 5% of its smallest
certified width) and ~0.008 kg/s on case-6 (above δ). At 1e-7 it is ≤ 0.018 kg/s (≤ 1% of the
smallest width) with no change in run time and no failed solves; 1e-8 gains little and can hit
the time limit (GasLib-40 φ = 2, log).
"""

using GasModels, JuMP, Ipopt, SCIP

const π_SCALE = 200.0
const TOLERANCE = 1e-3  # kg/s: δ in the log objective, and the max-min screening threshold
const ACCEPTABLE_STATUSES = (MOI.LOCALLY_SOLVED, MOI.OPTIMAL, MOI.ALMOST_LOCALLY_SOLVED, MOI.ALMOST_OPTIMAL)

const IPOPT = optimizer_with_attributes(Ipopt.Optimizer, "print_level" => 0)
const IPOPT_EXACT_BOUNDS = optimizer_with_attributes(Ipopt.Optimizer, "print_level" => 0, "bound_relax_factor" => 0.0,
                                                     "honor_original_bounds" => "yes", "tol" => 1e-10, "constr_viol_tol" => 1e-10)
const SCIP_OPT = optimizer_with_attributes(SCIP.Optimizer, "display/verblevel" => 0, "limits/time" => 300.0,
                                           "numerics/feastol" => 1e-7)


#=============================================================================
    GasLib-40
=============================================================================#

const GASLIB40_ZIP = joinpath(homedir(), "Documents", "GitHub", "GasLib", "data", "GasLib-40.zip")
const SLACK_NAME = "source_1"
const SLACK_PRESSURE = 5.0e6  # Pa
const ENFORCE_COMPRESSOR_PRESSURE_LIMITS = false

"Parse GasLib-40 and apply the slack, receipt and compressor settings (flags 2, 3, 6)."
function load_gaslib40()
    data = GasModels.parse_gaslib(GASLIB40_ZIP)

    # Slack junction (must be set before correct_network_data!, which converts to per-unit)
    slack_id = only(k for (k, j) in data["junction"] if j["edi_id"] == SLACK_NAME)
    data["junction"][slack_id]["junction_type"] = 1
    data["junction"][slack_id]["p_nominal"] = SLACK_PRESSURE

    # Slack receipt absorbs imbalance; other receipts stay at their nominations
    for (_, r) in data["receipt"]
        if string(r["junction_id"]) == slack_id
            r["is_dispatchable"] = 1
            r["injection_min"] = 0.0
            # GasLib-40 source flowMax is 10000 (1000 m³/h); convert to kg/s with the norm density
            r["injection_max"] = 10000.0 * data["standard_density"] / 3.6
        end
    end

    # Forward-only compressors, no decompression (parse_gaslib uses bypass mode and c_ratio_min = 0)
    for (_, c) in data["compressor"]
        c["directionality"] = 1
        c["c_ratio_min"] = 1.0
    end

    # GasModels never enforces compressor inlet_p_min / outlet_p_max; this would impose GasLib's
    # pressureInMin / pressureOutMax as bounds on the compressor's inlet / outlet junctions.
    if ENFORCE_COMPRESSOR_PRESSURE_LIMITS
        for (_, c) in data["compressor"]
            fr, to = data["junction"][string(c["fr_junction"])], data["junction"][string(c["to_junction"])]
            fr["p_min"] = max(fr["p_min"], c["inlet_p_min"])
            to["p_max"] = min(to["p_max"], c["outlet_p_max"])
        end
    end
    return data
end

"GasLib-40 data with every delivery dispatchable on [lo(d), hi(d)] (SI), converted to per-unit."
function gaslib40_data(lo, hi)
    data = load_gaslib40()
    for (_, d) in data["delivery"]
        d["is_dispatchable"] = 1
        d["withdrawal_min"], d["withdrawal_max"] = lo(d), hi(d)
    end
    GasModels.correct_network_data!(data)
    return data
end

"IA box data: deliveries on [0, φ × nominal]."
gaslib40_box_data(φ) = gaslib40_data(d -> 0.0, d -> φ * d["withdrawal_nominal"])

"Fixed-point data: deliveries pinned at their nominations."
gaslib40_fp_data() = gaslib40_data(d -> d["withdrawal_nominal"], d -> d["withdrawal_nominal"])

"GasLib-40 IA gas model at the nominal fixed point, deliveries on [0, φ × nominal]."
function gaslib40_gm(φ)
    result = solve_ogf(gaslib40_fp_data(), WPGasModel, IPOPT)
    gm = GasModels.instantiate_model(gaslib40_box_data(φ), GasModels.WPGasModel, GasModels.build_ogf)
    gm.ext[:fixed_point] = result["solution"]
    GasModels._prepare_ia_fixed_point!(gm)
    return gm
end

"""
Uniform-scaling capacity: the largest λ such that every delivery can be served at λ × nominal
simultaneously (OGF with fl = λ·nominal, maximize λ; Ipopt, so a local optimum). Returns λ, its
status, the nominal total delivery (kg/s), and the OGF status with deliveries fixed at 0.99 λ and
1.01 λ as a check.
"""
function gaslib40_uniform_scaling_capacity()
    gm = GasModels.instantiate_model(gaslib40_box_data(10.0), GasModels.WPGasModel, GasModels.build_ogf)
    fl = GasModels.var(gm, 0, :fl)
    λ = JuMP.@variable(gm.model, lower_bound = 0.0)
    for (i, d) in GasModels.ref(gm, 0, :delivery)
        JuMP.@constraint(gm.model, fl[i] == λ * d["withdrawal_nominal"])
    end
    JuMP.@objective(gm.model, Max, λ)
    JuMP.set_optimizer(gm.model, IPOPT)
    JuMP.optimize!(gm.model)
    λ_star = JuMP.value(λ)
    nominal_total = sum(d["withdrawal_nominal"] for d in values(GasModels.ref(gm, 0, :delivery))) *
                    gm.ref[:it][:gm][:base_flow]

    status_at(s) = solve_ogf(gaslib40_data(d -> s * d["withdrawal_nominal"], d -> s * d["withdrawal_nominal"]),
                             WPGasModel, IPOPT)["termination_status"]
    return (λ = λ_star, status = JuMP.termination_status(gm.model), nominal_total = nominal_total,
            below = status_at(0.99λ_star), above = status_at(1.01λ_star))
end


#=============================================================================
    Case-6
=============================================================================#

const CASE6_FILE = joinpath(@__DIR__, "data", "matgas", "case-6.m")

"No-op mutator: base case, no changes to case-6 data."
scenario_base!(_) = nothing

"Mutator capping receipt 1's injection (and nominal) at `cap` kg/s, so the OGF re-solves at the new equilibrium."
function scenario_receipt_cap(cap::Real)
    return function (data)
        GasModels.make_si_units!(data)
        data["receipt"]["1"]["injection_max"] = float(cap)
        data["receipt"]["1"]["injection_nominal"] = float(cap)
        GasModels.make_per_unit!(data)
    end
end

"Mutator scaling every junction's minimum pressure by `scale` (0.5 loosens, 1.2 tightens)."
function scenario_pmin_scale(scale::Real)
    return function (data)
        GasModels.make_si_units!(data)
        for k in 1:length(data["junction"])
            data["junction"][string(k)]["p_min"] *= scale
        end
        GasModels.make_per_unit!(data)
    end
end

"A change to the case-6 data: short label (for file names), title label (for plots), and mutator."
const CASE6_BASE = (label = "base", title = "base", mutate! = scenario_base!)
case6_receipt_cap(cap) = (label = "rcap$(cap)", title = "receipt ≤ $(cap) kg/s", mutate! = scenario_receipt_cap(cap))
case6_pmin_scale(scale) = (label = "pmin$(scale)", title = "p_min × $(scale)", mutate! = scenario_pmin_scale(scale))

"A scenario applies one change to the fixed-point (OGF) data and one to the IA box data."
case6_scenario(fp, box) = (
    name = "fp-$(fp.label)_box-$(box.label)",
    title = "Fixed point: $(fp.title) · IA box: $(box.title)",
    mutate_fp! = fp.mutate!, mutate_box! = box.mutate!,
)

# Same change for the fixed point and the IA box first, then the two that change them separately
const CASE6_SCENARIOS = [
    case6_scenario(CASE6_BASE, CASE6_BASE),
    case6_scenario(case6_receipt_cap(30), case6_receipt_cap(30)),
    case6_scenario(case6_receipt_cap(100), case6_receipt_cap(100)),
    case6_scenario(case6_pmin_scale(0.5), case6_pmin_scale(0.5)),
    case6_scenario(case6_pmin_scale(1.2), case6_pmin_scale(1.2)),
    case6_scenario(case6_receipt_cap(30), CASE6_BASE),
    case6_scenario(CASE6_BASE, case6_pmin_scale(0.5)),
]

"Case-6 IA gas model at the scenario's fixed point (exact bounds), with the scenario's box bounds."
function case6_gm(mutate_fp!, mutate_box!)
    data_fp = GasModels.parse_file(CASE6_FILE)
    mutate_fp!(data_fp)
    result = solve_ogf(data_fp, WPGasModel, IPOPT_EXACT_BOUNDS)
    data_box = GasModels.parse_file(CASE6_FILE)
    mutate_box!(data_box)
    gm = GasModels.instantiate_model(data_box, GasModels.WPGasModel, GasModels.build_ogf)
    gm.ext[:fixed_point] = result["solution"]
    GasModels._prepare_ia_fixed_point!(gm)
    return gm
end


#=============================================================================
    All cases
=============================================================================#

"""
Every case in the paper: `name` (for the summary and file names), `title` (for plots), `network`,
`φ` (GasLib-40 only), `make_gm` (builds the gas model at its fixed point), and `optimizer` (SCIP).
"""
const PAPER_CASES = vcat(
    [(name = "case6_$(sc.name)", title = "Case-6 — $(sc.title)", network = :case6, φ = nothing,
      make_gm = () -> case6_gm(sc.mutate_fp!, sc.mutate_box!), optimizer = SCIP_OPT) for sc in CASE6_SCENARIOS],
    [(name = "gaslib40_phi$(Int(φ))", title = "GasLib-40 — delivery max = $(Int(φ)) × nominal", network = :gaslib40, φ = φ,
      make_gm = () -> gaslib40_gm(φ), optimizer = SCIP_OPT) for φ in (1.0, 2.0)],
)
