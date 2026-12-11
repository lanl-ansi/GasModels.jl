using GasModels, ZarrCore, ZarrZlib, Ipopt, Test

struct InterruptedRunMetadata <: AbstractDict{String,Any} end
Base.length(::InterruptedRunMetadata) = 1
Base.iterate(::InterruptedRunMetadata) = error("interrupted metadata write")

@testset "Steady-state Zarr writer" begin
    master = parse_file(GasModels.CASE6PATH)
    optimizer = optimizer_with_attributes(Ipopt.Optimizer, "print_level" => 0)
    baseline_result = solve_ogf(master, CWPGasModel, optimizer)
    baseline_si = deepcopy(master)
    result_si = deepcopy(baseline_result)
    make_si_units!(baseline_si)
    make_si_units!(result_si["solution"])

    outage = FailedComponentContingency(asset_type="pipe", asset_id="2")
    derate = PowerOutageContingency(asset_type="compressor", asset_id="1", available_power_fraction=0.5)
    invalid = FailedComponentContingency(asset_type="pipe", asset_id="missing")
    records = [
        SteadyStateRecord(scenario_id="base", operating_point_id="point", case=master, result=baseline_result,
            run_id="worker-1"),
        SteadyStateRecord(scenario_id="base-si", case=baseline_si, result=result_si),
    ]
    for (name, events) in (("pipe outage", [outage]), ("derate", [derate]),
            ("multi", [outage, derate, derate]), ("failure", [derate, invalid]))
        scenario = ContingencyScenario(; name, description="Prepared case", contingencies=events)
        case = deepcopy(master)
        applied = apply_contingency!(case, scenario)
        result = all_applied(applied) ? solve_ogf(case, CWPGasModel, optimizer) : nothing
        push!(records, SteadyStateRecord(; scenario_id=name, operating_point_id="point", case,
            result, scenario, application_results=applied, baseline_id="base"))
    end

    snapshots = [deepcopy((r.case, r.result)) for r in records]
    @test master["pipe"]["2"]["status"] == 1
    @test records[4].case["pipe"]["2"]["status"] == 1
    @test records[3].case["compressor"]["1"]["c_ratio_max"] == master["compressor"]["1"]["c_ratio_max"]

    mktempdir() do directory
        path = joinpath(directory, "steady.zarr")
        runs = Dict("worker-1" => Dict("hardware" => Dict("cpu_model" => "fixture CPU")))
        @test write_steady_state_zarr(path, master, records; source_case_id="case-6", provenance=runs) == path
        @test all(isequal((r.case, r.result), before) for (r, before) in zip(records, snapshots))
        root = ZarrCore.zopen(path)
        scenarios = root["scenarios"]
        events = root["contingencies"]
        inputs = root["inputs"]
        targets = root["targets"]
        @test root.attrs["source_case_id"] == "case-6"
        @test root["provenance"].attrs["runs"] == runs
        @test scenarios["baseline_scenario"][:] == [0, 1, 0, 0, 0, 0]
        @test scenarios["application_outcome"][:] == ["baseline", "baseline", "applied", "applied", "applied", "application_failed"]
        @test scenarios["description"][5] == "Prepared case"
        @test events["event_offset"][:] == [0, 0, 0, 1, 2, 5, 7]
        @test events["event_order"][:] == [0, 0, 0, 1, 2, 0, 1]
        @test events["asset_id"][:] == [2, 1, 2, 1, 1, 1, 0]
        @test events["asset_id_text"][7] == "missing"
        @test events["application_status"][:] == [fill("applied", 6); "failed"]
        @test events["available_power_fraction"][4:5] == [0.5, 0.5]
        @test events["message"][7] == records[6].application_results[2].message

        @test inputs["pipe_status"][2, 3] == 0
        @test inputs["pipe_status"][2, 4] == 1
        low = master["compressor"]["1"]["c_ratio_min"]
        high = master["compressor"]["1"]["c_ratio_max"]
        @test inputs["compressor_c_ratio_max"][1, 5] ≈ low + (high - low) * 0.25
        @test all(isnan, inputs["compressor_c_ratio_max"][:, 6])
        @test !any(targets["junction_pressure_valid"][:, 6])
        @test inputs["junction_p_min"][:, 1] ≈ inputs["junction_p_min"][:, 2]
        @test targets["junction_pressure"][:, 1] ≈ targets["junction_pressure"][:, 2]
        @test targets["pipe_mass_flow"][:, 1] ≈ targets["pipe_mass_flow"][:, 2]
        @test targets["pipe_mass_flow"][1, 1] ≈ baseline_result["solution"]["pipe"]["1"]["f"] * master["base_flow"]
        @test ZarrCore.dimension_names(targets["pipe_mass_flow"]) == ("pipe", "scenario")

        @test_throws ArgumentError write_steady_state_zarr(path, master, records; source_case_id="case-6", provenance=runs)
        changed_graph = deepcopy(master)
        changed_graph["pipe"]["2"]["to_junction"] = changed_graph["pipe"]["2"]["fr_junction"]
        incompatible = [SteadyStateRecord(scenario_id="changed", case=changed_graph)]
        @test_throws ArgumentError write_steady_state_zarr(joinpath(directory, "changed.zarr"),
            master, incompatible; source_case_id="case-6")
        @test_throws ErrorException write_steady_state_zarr(joinpath(directory, "interrupted.zarr"),
            master, records[2:2]; source_case_id="case-6", provenance=Dict("broken" => InterruptedRunMetadata()))
        @test readdir(directory) == ["steady.zarr"]
    end
end

@testset "Target masks and stable asset IDs" begin
    large_id = Int64(9007199254740997)
    master = Dict{String,Any}(
        "si_units" => true,
        "junction" => Dict("1" => Dict("status" => 1, "p_min" => 200000.0), "2" => Dict("status" => 1)),
        "pipe" => Dict(string(id) => Dict("status" => 1, "fr_junction" => 1, "to_junction" => 2)
            for id in (large_id, 7, 2)),
    )
    outage = ContingencyScenario(name="Panne d’été", contingencies=[FailedComponentContingency(asset_type="pipe", asset_id="7")])
    case = deepcopy(master)
    application = apply_contingency!(case, outage)
    solution = Dict{String,Any}(
        "si_units" => true,
        "junction" => Dict("1" => Dict("p" => 250000.0)),
        "pipe" => Dict("2" => Dict("f" => 0.0), "7" => Dict("f" => 0.0, "status" => 0),
            string(large_id) => Dict("f" => -3.0)),
    )
    variant = Dict("solution" => solution, "termination_status" => LOCALLY_SOLVED, "primal_status" => FEASIBLE_POINT)
    failed_baseline = Dict("solution" => solution, "termination_status" => INFEASIBLE, "primal_status" => NO_SOLUTION)
    records = [
        SteadyStateRecord(scenario_id="base", case=master, result=failed_baseline),
        SteadyStateRecord(; scenario_id="paired", operating_point_id="base", case, result=variant,
            scenario=outage, application_results=application, baseline_id="base"),
        SteadyStateRecord(; scenario_id="standalone", case, result=variant, scenario=outage, application_results=application),
        SteadyStateRecord(scenario_id="requested", scenario=outage),
    ]
    mktempdir() do directory
        path = joinpath(directory, "fixed.zarr")
        write_steady_state_zarr(path, master, records; source_case_id="synthetic")
        root = ZarrCore.zopen(path)
        targets = root["targets"]
        @test targets["pipe"][:] == Int64[2, 7, large_id]
        @test size(targets["pipe_mass_flow"]) == (3, 4)
        @test targets["pipe_mass_flow"][:, 2] == [0.0, 0.0, -3.0]
        @test targets["pipe_mass_flow_valid"][:, 2] == [true, false, true]
        @test !any(targets["pipe_mass_flow_valid"][:, 1])
        @test !any(targets["pipe_mass_flow_valid"][:, 4])
        @test isnan(targets["junction_pressure"][2, 2])
        @test !haskey(targets, "compressor")
        @test root["scenarios"]["baseline_scenario"][:] == [0, 0, -1, -1]
        @test root["scenarios"]["application_outcome"][4] == "not_attempted"
        @test root["scenarios"]["name"][2] == "Panne d’été"
    end
end
