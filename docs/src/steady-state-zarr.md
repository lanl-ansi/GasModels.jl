# Saving steady-state cases to Zarr

`write_steady_state_zarr` saves prepared single-network cases and optional solve results. Use your existing workflow to read the master case, apply a contingency, and run a solver. The writer uses the master case to define the graph and references the externally stored file by its `source_case_id`.

## Setup

From a GasModels checkout, install the optional writer libraries in the environment where you run your script. Add `Ipopt` to run the solve in the example.

```sh
julia --project=/path/to/export-env -e 'using Pkg; Pkg.develop(path=pwd()); Pkg.add(["ZarrCore", "ZarrZlib", "Ipopt"])'
```

## Save a case

```julia
using GasModels, ZarrCore, ZarrZlib, Ipopt

file = GasModels.CASE6PATH
master = parse_file(file)
case = deepcopy(master)
scenario = ContingencyScenario(
    name="Compressor derate",
    contingencies=[PowerOutageContingency(
        asset_type="compressor", asset_id="1", available_power_fraction=0.5,
    )],
)
application = apply_contingency!(case, scenario)
optimizer = optimizer_with_attributes(Ipopt.Optimizer, "print_level" => 0)
result = all_applied(application) ? solve_ogf(case, CWPGasModel, optimizer) : nothing

variant = SteadyStateRecord(
    scenario_id="derate-1", operating_point_id="point-1", case=case,
    scenario=scenario, application_results=application, result=result,
)
write_steady_state_zarr("case-6-derate.zarr", master, [variant];
    source_case_id="test/data/matgas/case-6.m")
```

Use a durable source identifier, such as a versioned path or content hash, for your own master file. Pass the effective pre-solve case as `case` and omit `result` to export an applied case without solving it. If application fails, omit the solve result. The writer records all ordered outcomes and leaves the effective inputs missing for that row.

To pair a variant with a baseline solve, include a record without a `scenario` and set the variant's `baseline_id` to that record's `scenario_id`. Use the same `operating_point_id` and `split_group_id` on both records. The caller is responsible for pairing solves with matching pre-contingency inputs and solver configuration. `split_group_id` defaults to the operating point ID. Use a shared group to keep related operating points together.

## Store layout

![Six Zarr groups and a pipe mass flow array split into three chunks along the scenario axis.](assets/steady-state-zarr-layout.svg)

| Group | Contents |
| --- | --- |
| Root attributes | Schema version, master case identifier, graph hash, UTC creation time |
| `topology` | Sorted `Int64` asset IDs, edge endpoints and attached junction IDs |
| `scenarios` | Scenario and operating point IDs, baseline links, split and run IDs, native scenario descriptions, application and solver outcomes, objective, solve time, regression usability |
| `contingencies` | Ordered native requests and application outcomes, including requested power fractions. A row's events occupy `event_offset[i]:event_offset[i + 1]` in Python. |
| `inputs` | Per-scenario component statuses, operating bounds, nominations, prices and selected pipe and compressor parameters. Effective compressor limits are in `compressor_c_ratio_min` and `compressor_c_ratio_max`. |
| `targets` | Junction pressure in Pa and signed from-to pipe and compressor mass flows in kg/s, with same-shaped validity masks |
| `provenance` | Optional worker-supplied metadata in the `runs` attribute, keyed by `run_id` |

The input columns are a projection of the effective GasModels case. Keep the external master file and any additional operating point inputs needed to reproduce a solve. The native application API supplies event outcomes and messages. The store exposes the final effective status and ratio bounds in `inputs`.

Scenario coordinates and baseline links are zero-based local row numbers. Baselines link to themselves. `-1` indicates an unpaired variant. Missing numeric values are `NaN` and missing text is an empty string. An event with an unparsable asset ID stores `0` in `asset_id` and preserves the requested key in `asset_id_text`. Absent component types have no coordinates or dependent arrays.

The writer accepts SI and per-unit data and uses the GasModels unit converters on projected copies. Status and dispatchability retain their numeric GasModels values. Prices retain the source currency and are converted to the SI flow basis. A target is valid when it is finite, the asset is active, and the solver reports `FEASIBLE_POINT` with `OPTIMAL` or `LOCALLY_SOLVED`. Reported inactive values are retained for inspection. Delta labels require valid targets in both the variant and its paired baseline.

The writer publishes a complete store from a temporary sibling directory. Each batch needs a new destination path on the local filesystem.

## Array shapes and chunking

Each input or target field has its own array. xarray sees matrices in `(scenario, asset)` order. Each chunk spans up to 32 scenarios and every asset of that type. Each target's validity mask uses the same chunk shape as the target. Topology vectors and the flat event columns use one chunk per nonempty array.

For the 70-scenario, four-pipe example in the diagram, the table shows how many chunks two reads touch under different layouts.

| Chunk shape `(scenario, pipe)` | First 32 scenarios, all pipes | One pipe, all 70 scenarios |
| --- | ---: | ---: |
| `(32, 4)` as written | 1 chunk | 3 chunks, each 4 pipes wide |
| `(32, 2)` with the pipe axis split | 2 chunks | 3 chunks, each 2 pipes wide |
| `(1, 4)` with one scenario per chunk | 32 chunks | 70 chunks, each 4 pipes wide |

The current layout favors reading batches of complete networks. Splitting the asset axis reduces how much data a single-asset read needs to decompress.

## Read a scenario by ID

The [Jupyter notebook](https://github.com/lanl-ansi/GasModels.jl/blob/master/examples/read_steady_state_zarr.ipynb) shows how to select a scenario by name and read values from each group. Run the export above from the repository root to create `case-6-derate.zarr`. Then start Jupyter in `examples/` in a Python environment with `xarray` and `zarr>=3`.

```sh
cd examples
jupyter notebook read_steady_state_zarr.ipynb
```

### Julia

Use `[asset_position, scenario_position]` to read a matrix slice with `ZarrCore`. This example builds a dictionary keyed by pipe ID for one scenario.

```julia
using ZarrCore, ZarrZlib

store = zopen("case-6-derate.zarr")
row = findfirst(==("derate-1"), store["scenarios"]["scenario_id"][:])
targets = store["targets"]
flow_by_pipe = Dict(zip(targets["pipe"][:], targets["pipe_mass_flow"][:, row]))
flow_by_pipe[2]
```

Run the optional writer tests with the same Julia environment.

```sh
julia --project=/path/to/export-env test/steady_state_zarr.jl
```

```@docs
SteadyStateRecord
write_steady_state_zarr
```
