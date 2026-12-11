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

Group and field names work like dictionary keys. A raw Zarr array takes positional indices. To look up a value by asset ID, use xarray's `.sel()` or build a Julia `Dict` from the stored ID coordinate.

### Python

Install `xarray` and `zarr>=3`, then run this from the repository root with the store created above.

```sh
python examples/read_steady_state_zarr.py case-6-derate.zarr --scenario derate-1 --pipe 2
```

In a script or notebook started from the repository root, use the example's `read_scenario` helper to look up the scenario ID once. The input and target arrays then accept asset IDs directly.

```python
import zarr

from examples.read_steady_state_zarr import open_store, read_scenario

path = "case-6-derate.zarr"
store = open_store(path)
case = read_scenario(store, "derate-1")

# Root attributes and topology
root_attributes = dict(zarr.open_group(path, mode="r").attrs)
source_case_id = root_attributes["source_case_id"]
pipe_ids = store["topology"]["pipe"].values.tolist()
pipe_from_junction = store["topology"]["pipe_fr_junction"].sel(pipe=2).item()
pipe_to_junction = store["topology"]["pipe_to_junction"].sel(pipe=2).item()

# Scenario metadata and ordered contingency events
scenario = {key: value.item() for key, value in case["scenario"].data_vars.items()}
baseline_row = scenario["baseline_scenario"]
baseline_id = None
if baseline_row >= 0:
    baseline_id = store["scenarios"]["scenario_id"].sel(scenario=baseline_row).item()
events = case["events"].to_dataframe().reset_index().to_dict("records")

# Inputs and targets, selected by asset ID
pipe_status = case["inputs"]["pipe_status"].sel(pipe=2).item()
ratio_max = case["inputs"]["compressor_c_ratio_max"].sel(compressor=1).item()
receipt_injection = case["inputs"]["receipt_injection_nominal"].sel(receipt=1).item()
pressure = case["targets"]["junction_pressure"].sel(junction=1).item()
compressor_flow = case["targets"]["compressor_mass_flow"].sel(compressor=1).item()
flow = case["targets"]["pipe_mass_flow"].sel(pipe=2).item()
valid = case["targets"]["pipe_mass_flow_valid"].sel(pipe=2).item()

# Fetch all pipe flows for this scenario as a dictionary keyed by pipe ID
flow_by_pipe = case["targets"]["pipe_mass_flow"].to_series().to_dict()
assert flow_by_pipe[2] == flow

# Optional provenance for the scenario's run
run = store["provenance"].attrs["runs"].get(scenario["run_id"])
```

`scenario` contains all scenario metadata fields, including solver status and objective. `events` contains one dictionary per event, with its order, type, requested asset and application result. It is an empty list for a scenario without events. The raw offsets are available at `store["contingencies"]["event_offset"]`. `run` is `None` when the writer received no matching run metadata.

Use the same asset ID to select the corresponding validity mask. The three mask arrays are `junction_pressure_valid`, `pipe_mass_flow_valid`, and `compressor_mass_flow_valid`.

To list every saved array and its dimensions, including the fields present for your network, inspect the groups directly.

```python
for name, group in store.items():
    print(name, {key: array.dims for key, array in group.variables.items()}, list(group.attrs))
```

Use `--batch` to run the training example with a split by `split_group_id` and masked baseline deltas. The example opens xarray with `mask_and_scale=False` to preserve integer IDs and Boolean masks.

### Julia

The group and array lookup uses the same names as Python. `ZarrCore` indexes matrices as `[asset_position, scenario_position]`. Use the ID arrays to get a position for a scalar read or to build a dictionary for a whole scenario.

```julia
using ZarrCore, ZarrZlib

store = zopen("case-6-derate.zarr")

# Root attributes and topology
source_case_id = store.attrs["source_case_id"]
topology = store["topology"]
pipe_ids = topology["pipe"][:]
pipe_to_junction = Dict(zip(pipe_ids, topology["pipe_to_junction"][:]))[2]

# Scenario metadata and ordered contingency events
scenarios = store["scenarios"]
scenario_rows = Dict(id => i for (i, id) in enumerate(scenarios["scenario_id"][:]))
row = scenario_rows["derate-1"]
outcome = scenarios["application_outcome"][row]
objective = scenarios["objective"][row]
baseline_row = scenarios["baseline_scenario"][row]
baseline_id = baseline_row < 0 ? nothing : scenarios["scenario_id"][baseline_row + 1]

events = store["contingencies"]
offsets = events["event_offset"]
event_rows = (offsets[row] + 1):offsets[row + 1]
event_types = events["event_type"][event_rows]
event_assets = events["asset_id"][event_rows]
event_status = events["application_status"][event_rows]

# Inputs and targets, selected by asset ID
inputs = store["inputs"]
pipe_positions = Dict(id => i for (i, id) in enumerate(pipe_ids))
pipe_position = pipe_positions[2]
pipe_status = inputs["pipe_status"][pipe_position, row]
ratio_by_compressor = Dict(zip(inputs["compressor"][:], inputs["compressor_c_ratio_max"][:, row]))
ratio_max = ratio_by_compressor[1]

targets = store["targets"]
flow = targets["pipe_mass_flow"][pipe_position, row]
valid = targets["pipe_mass_flow_valid"][pipe_position, row]
flow_by_pipe = Dict(zip(targets["pipe"][:], targets["pipe_mass_flow"][:, row]))
@assert flow_by_pipe[2] == flow

# Optional provenance for the scenario's run
run = get(store["provenance"].attrs["runs"], scenarios["run_id"][row], nothing)
```

The stored baseline row and event offsets are zero-based. Add one to a linked baseline row for Julia indexing. For an event range, add one to the start offset and use the stop offset as the inclusive Julia endpoint, as shown above. Use that same range to read any event column. For inputs and targets, choose the matching coordinate array such as `junction`, `pipe`, or `compressor` to map IDs to positions.

Run the optional writer tests with the same Julia environment.

```sh
julia --project=/path/to/export-env test/steady_state_zarr.jl
```

```@docs
SteadyStateRecord
write_steady_state_zarr
```
