"""
IA results and figures for the paper: three objectives on GasLib-40 and the case-6 scenarios.

Objectives (`solve_ia_flexibility`, widths wⱼ of the withdrawal inputs in kg/s, no normalization):
  - sum    : max Σ wⱼ
  - log    : max Σ log(wⱼ + δ), δ = TOLERANCE
  - maxmin : max minⱼ wⱼ over the inputs that can move (achievable width ≥ δ); the rest are
             reported as inflexible
Compressor ratios are held at their fixed-point values. Cases and their setup: `ia_paper_cases.jl`.

Outputs, under ~/Documents/Github/JuliaProjects/NG-IA/:
  - summaries/paper_results.txt   results for every case and objective
  - plots/paper/gaslib40_map_phi<φ>_<objective>.{png,pdf}   network map with per-delivery ranges
  - plots/paper/gaslib40_ranges_phi<φ>.{png,pdf}            per-delivery ranges, one panel per objective
  - plots/paper/case6_fp-<change>_box-<change>.{png,pdf}   per-transfer ranges, one panel per objective

Run from GasModels.jl directory (Plots must be available in the active environment stack):
    julia --project=. test/ia_paper.jl
"""

using GasModels, JuMP, Ipopt, SCIP, Printf, Plots
gr()

include(joinpath(@__DIR__, "ia_paper_cases.jl"))

const NG_IA = joinpath(homedir(), "Documents", "Github", "JuliaProjects", "NG-IA")
const SUMMARY_FILE = joinpath(NG_IA, "summaries", "paper_results.txt")
const PLOT_DIR = joinpath(NG_IA, "plots", "paper")
mkpath(dirname(SUMMARY_FILE))
mkpath(PLOT_DIR)

const OBJECTIVES = [:sum, :log, :maxmin]
const OBJECTIVE_LABELS = Dict(:sum => "max Σ width", :log => "max Σ log(width + δ)", :maxmin => "max min width")

# Plot colors (dataviz reference palette slots 1-2, plus neutral ink and gray)
const C_CERTIFIED = "#2a78d6"
const C_COMPRESSOR = "#eb6834"
const C_PHYSICAL = "#dcdad3"
const C_PIPE = "#9e9c96"
const C_INK = "#0b0b0b"


#=============================================================================
    Results
=============================================================================#

"""
Label and sort key for an input: a delivery at a GasLib junction `sink_N` is labelled `N`, any
other delivery `D<id>`, and a transfer `T<id>`.
"""
function input_label(gm, kind, k)
    if kind == :delivery
        name = string(get(GasModels.ref(gm, 0, :junction, GasModels.ref(gm, 0, :delivery, k)["junction_id"]), "edi_id", ""))
        m = match(r"^sink_(\d+)$", name)
        return isnothing(m) ? ("D$k", (0, k)) : (m[1], (0, parse(Int, m[1])))
    end
    return ("T$k", (1, k))
end

"""
Certified range (kg/s) of every input in the objective, i.e. the withdrawal-role inputs
(`_ia_withdrawal_targets`: deliveries, and transfers with withdrawal_min ≥ 0), sorted by label.
Returns `(records, not_in_objective)`, where `not_in_objective` labels any other delivery or
transfer input (e.g. a transfer that can inject).
"""
function input_records(gm, model, inflexible)
    solution = GasModels.extract_ia_solution(gm, model, 0, π_scale = π_SCALE)
    input_map = GasModels.build_ia_input_map(gm, 0)
    targets = Set(j for (j, _) in GasModels._ia_withdrawal_targets(gm, 0, input_map))
    records, not_in_objective = [], String[]
    for kind in (:delivery, :transfer), (k, j) in input_map[kind]
        label, sort_key = input_label(gm, kind, k)
        if !(j in targets)
            push!(not_in_objective, label)
            continue
        end
        b = solution[:input_bounds][(kind, k)]
        junction = GasModels.ref(gm, 0, :junction, GasModels.ref(gm, 0, kind, k)["junction_id"])
        push!(records, (
            label = label, sort_key = sort_key,
            lat = get(junction, "lat", NaN), lon = get(junction, "lon", NaN),
            fixed = b.fixed_point, lo = b.actual_lower, hi = b.actual_upper,
            pmin = b.physical_min, pmax = b.physical_max, inflexible = j in inflexible,
        ))
    end
    return sort(records, by = r -> r.sort_key), sort(not_in_objective)
end

"Solve one case with one objective; returns a summary NamedTuple (status only, if the IA fails)."
function run_case(gm, optimizer, objective)
    t0 = time()
    model, inflexible = GasModels.solve_ia_flexibility(gm, 0, optimizer; objective = objective, tolerance_si = TOLERANCE,
                                                       π_scale = π_SCALE, ratio_mode = :fixed)
    status = termination_status(model)
    status in ACCEPTABLE_STATUSES || return (objective = objective, status = status)

    records, not_in_objective = input_records(gm, model, inflexible)
    widths = [max(r.hi - r.lo, 0.0) for r in records]
    movable = [w for (r, w) in zip(records, widths) if !r.inflexible]
    return (
        objective = objective, status = status, records = records, time = time() - t0,
        total = sum(widths), min = minimum(movable), max = maximum(widths),
        increase = sum(r.hi - r.fixed for r in records), decrease = sum(r.fixed - r.lo for r in records),
        n_flexible = count(>(TOLERANCE), widths), n = length(records),
        inflexible = [r.label for r in records if r.inflexible], not_in_objective = not_in_objective,
    )
end


#=============================================================================
    Plots
=============================================================================#

rect(x0, x1, y0, y1) = Shape([x0, x1, x1, x0], [y0, y0, y1, y1])

"Width label: widths below δ are below the solver's resolution and shown as 0."
width_text(w) = w < TOLERANCE ? "0" : @sprintf("%.3g", w)

"Legend entries for the range glyphs, independent of which inputs have a nonzero range."
function add_range_legend!(p)
    plot!(p, rect(NaN, NaN, NaN, NaN), color = C_PHYSICAL, linecolor = C_PHYSICAL, label = "physical range")
    plot!(p, rect(NaN, NaN, NaN, NaN), color = C_CERTIFIED, linecolor = C_CERTIFIED, label = "certified range")
    plot!(p, [NaN], [NaN], color = C_INK, linewidth = 1.5, label = "fixed point")
end

"Range glyph at x: physical range (gray), certified range (blue), fixed point (black tick)."
function range_glyph!(p, x, r; half_width = 0.32, y0 = 0.0, scale = 1.0, ring = false)
    y(v) = y0 + v * scale
    plot!(p, rect(x - half_width, x + half_width, y(r.pmin), y(r.pmax)), color = C_PHYSICAL,
          linecolor = ring ? :white : C_PHYSICAL, linewidth = ring ? 1 : 0, label = "")
    r.hi - r.lo > TOLERANCE && plot!(p, rect(x - half_width, x + half_width, y(r.lo), y(r.hi)),
                                     color = C_CERTIFIED, linecolor = C_CERTIFIED, linewidth = 0, label = "")
    plot!(p, [x - 1.3half_width, x + 1.3half_width], [y(r.fixed), y(r.fixed)], color = C_INK, linewidth = 1.5, label = "")
end

"GasLib-40 network map with a range glyph at every delivery."
function plot_gaslib40_map(gm, φ, s; kg_per_degree = 32.708 / 0.24, half_width = 0.04)
    data = gm.data
    junctions = data["junction"]
    xy(id) = (junctions[string(id)]["lon"], junctions[string(id)]["lat"])
    lons, lats = [j["lon"] for j in values(junctions)], [j["lat"] for j in values(junctions)]

    # Degrees of longitude shrink by cos(latitude); correct the aspect so the map is not stretched
    p = plot(size = (1000, 980), dpi = 300, legend = :outerright, grid = false, framestyle = :box,
             xlabel = "Longitude (°)", ylabel = "Latitude (°)", aspect_ratio = 1 / cosd(sum(lats) / length(lats)),
             xlims = (minimum(lons) - 0.15, maximum(lons) + 0.15), ylims = (minimum(lats) - 0.12, maximum(lats) + 0.3),
             title = "GasLib-40 delivery flexibility — $(OBJECTIVE_LABELS[s.objective]), max = $(Int(φ)) × nominal",
             titlefontsize = 10, guidefontsize = 9, tickfontsize = 8, legendfontsize = 8, foreground_color_legend = nothing)

    for (i, pipe) in enumerate(values(data["pipe"]))
        (x0, y0), (x1, y1) = xy(pipe["fr_junction"]), xy(pipe["to_junction"])
        plot!(p, [x0, x1], [y0, y1], color = C_PIPE, linewidth = 1, label = i == 1 ? "pipe" : "")
    end
    # Compressors are short; mark each with a triangle at its midpoint as well as a thick segment
    midpoints = map(collect(values(data["compressor"]))) do comp
        (x0, y0), (x1, y1) = xy(comp["fr_junction"]), xy(comp["to_junction"])
        plot!(p, [x0, x1], [y0, y1], color = C_COMPRESSOR, linewidth = 3, label = "")
        ((x0 + x1) / 2, (y0 + y1) / 2)
    end
    scatter!(p, first.(midpoints), last.(midpoints), marker = :utriangle, markersize = 7, color = C_COMPRESSOR,
             markerstrokecolor = :white, label = "compressor")

    slack_xy = [xy(r["junction_id"]) for r in values(data["receipt"]) if r["is_dispatchable"] == 1]
    fixed_xy = [xy(r["junction_id"]) for r in values(data["receipt"]) if r["is_dispatchable"] == 0]
    scatter!(p, first.(slack_xy), last.(slack_xy), marker = :diamond, markersize = 8, color = C_INK,
             markerstrokecolor = :white, label = "slack receipt (50 bar)")
    scatter!(p, first.(fixed_xy), last.(fixed_xy), marker = :square, markersize = 6, color = :white,
             markerstrokecolor = C_INK, markerstrokewidth = 1.5, label = "fixed receipt")

    # Delivery glyphs: bar base on the node; a white ring separates overlapping glyphs
    add_range_legend!(p)
    for r in s.records
        range_glyph!(p, r.lon, r; half_width = half_width, y0 = r.lat, scale = 1 / kg_per_degree, ring = true)
    end
    # Scale reference for the glyph height
    xs, ys = minimum(lons) - 0.05, minimum(lats) - 0.05
    plot!(p, [xs, xs], [ys, ys + 16.354 / kg_per_degree], color = C_INK, linewidth = 1.5, label = "")
    annotate!(p, xs + 0.05, ys + 16.354 / 2kg_per_degree, text("16.35 kg/s (nominal)", 7, :left, C_INK))
    return p
end

"""
Per-input ranges, one panel per objective. `stacked` puts the panels in a column (many inputs);
otherwise in a row (few inputs), with each certified width labelled above its bar. `ymax` sets the
y-axis limit (default: from this case's bounds); pass the same value to make cases comparable.
"""
function plot_ranges(title, summaries, xlabel; stacked = true, ymax = nothing)
    labels = [r.label for r in summaries[1].records]
    n = length(labels)
    ymax = something(ymax, 1.12 * maximum(r.pmax for r in summaries[1].records))
    panels = map(enumerate(summaries)) do (k, s)
        show_ticks = !stacked || k == length(summaries)
        p = plot(legend = k == 1 ? :outertop : false, legend_column = 3, grid = :y, gridalpha = 0.25,
                 ylims = (0, ymax), xlims = (0.3, n + 0.7), ylabel = (stacked || k == 1) ? "kg/s" : "",
                 xticks = (1:n, show_ticks ? labels : fill("", n)), xlabel = show_ticks ? xlabel : "",
                 foreground_color_legend = nothing,
                 title = "$(OBJECTIVE_LABELS[s.objective]) — total $(width_text(s.total)) kg/s, min $(width_text(s.min)) kg/s",
                 titlefontsize = 9, guidefontsize = 8, tickfontsize = 7, legendfontsize = 8)
        k == 1 && add_range_legend!(p)
        for (i, r) in enumerate(s.records)
            range_glyph!(p, i, r)
            stacked || annotate!(p, i, r.pmax + 0.04ymax,
                                 text(r.inflexible ? "inflexible" : width_text(r.hi - r.lo), 7, C_INK))
        end
        p
    end
    layout = stacked ? (length(panels), 1) : (1, length(panels))
    size = stacked ? (1000, 260 * length(panels)) : (420 * length(panels), 440)
    return plot(panels..., layout = layout, size = size, dpi = 300, plot_title = title, plot_titlefontsize = 11,
                plot_titlevspan = stacked ? 0.03 : 0.1,
                left_margin = 5Plots.mm, bottom_margin = 4Plots.mm)
end

function save_plot(p, name)
    for ext in ("png", "pdf")
        savefig(p, joinpath(PLOT_DIR, "$name.$ext"))
    end
end


#=============================================================================
    Main
=============================================================================#

lines = String[]
log!(s) = (println(s); flush(stdout); push!(lines, s))

log!("IA paper results: objectives sum, log (δ = $TOLERANCE kg/s), maxmin over movable inputs " *
     "(achievable ≥ $TOLERANCE kg/s); compressor ratios fixed. Widths in kg/s.")

capacity = gaslib40_uniform_scaling_capacity()
log!(@sprintf("\nGasLib-40 uniform-scaling capacity: λ* = %.4f (%s); total delivery %.2f kg/s vs nominal %.2f kg/s",
              capacity.λ, capacity.status, capacity.nominal_total * capacity.λ, capacity.nominal_total))
log!("  OGF with deliveries at 0.99 λ*: $(capacity.below); at 1.01 λ*: $(capacity.above)")

all_results = []
for case in PAPER_CASES
    gm = case.make_gm()
    summaries = [run_case(gm, case.optimizer, objective) for objective in OBJECTIVES]
    push!(all_results, (case, gm, summaries))

    log!("\n== $(case.name)  ($(case.title))")
    for s in summaries
        if !haskey(s, :records)
            log!(@sprintf("  %-7s %s", s.objective, s.status))
            continue
        end
        log!(@sprintf("  %-7s %-8s total %9.4f  min %8.4f  max %8.4f  up %8.3f  down %8.3f  flexible %2d/%-2d  %5.1fs%s",
                      s.objective, s.status, s.total, s.min, s.max, s.increase, s.decrease, s.n_flexible, s.n, s.time,
                      isempty(s.inflexible) ? "" : "  inflexible: " * join(s.inflexible, ",")))
        s.n <= 6 && log!("          widths " * join([@sprintf("%s=%.4f", r.label, max(r.hi - r.lo, 0.0)) for r in s.records], "  "))
        isempty(s.not_in_objective) || log!("          not in the objective (can inject): " * join(s.not_in_objective, ","))
    end
end

# Plots: one y-axis limit per network, so its cases can be compared side by side (e.g. GasLib-40 φ = 1 vs 2)
solved_cases = [(case, gm, summaries) for (case, gm, summaries) in all_results
                if all(s -> haskey(s, :records), summaries)]
ymax = Dict(net => 1.12 * maximum(r.pmax for (case, _, summaries) in solved_cases if case.network == net
                                  for s in summaries for r in s.records)
            for net in unique(case.network for (case, _, _) in solved_cases))
for (case, gm, summaries) in solved_cases
    if case.network == :gaslib40
        for s in summaries
            save_plot(plot_gaslib40_map(gm, case.φ, s), "gaslib40_map_phi$(Int(case.φ))_$(s.objective)")
        end
        save_plot(plot_ranges(case.title, summaries, "GasLib sink"; ymax = ymax[:gaslib40]), "gaslib40_ranges_phi$(Int(case.φ))")
    else
        save_plot(plot_ranges(case.title, summaries, "transfer"; stacked = false, ymax = ymax[:case6]), case.name)
    end
end

log!("\n" * "="^100)
log!("SUMMARY")
log!(@sprintf("%-38s %-7s %9s %9s %9s %9s  %s", "case", "obj", "total", "min*", "max", "flexible", "inflexible (maxmin)"))
for (case, _, summaries) in all_results, s in summaries
    if haskey(s, :records)
        log!(@sprintf("%-38s %-7s %9.4f %9.4f %9.4f %6d/%-2d  %s", case.name, s.objective, s.total, s.min, s.max,
                      s.n_flexible, s.n, join(s.inflexible, ",")))
    else
        log!(@sprintf("%-38s %-7s %s", case.name, s.objective, s.status))
    end
end
log!("* min over the inputs in the objective (movable inputs for maxmin)")

write(SUMMARY_FILE, join(lines, "\n") * "\n")
println("\nSummary written to $SUMMARY_FILE; plots in $PLOT_DIR")
