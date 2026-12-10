# GasModels.jl steady-state contingency datasets in Zarr

## Goal

Implement an opt-in Julia workflow that generates supervised learning data from steady-state GasModels solves. Each training example pairs a contingency scenario with a no-contingency solve at the **same operating point**. A Python ML practitioner should be able to tell what was changed, reconstruct the model inputs, and train on absolute pressures and flows or on their changes from the baseline.

The first version covers single-network steady-state `solve_ogf` runs, including pipe and compressor outages and compressor power derates. It writes local Zarr v3 stores that Python can open with xarray. Keep the exporter optional for GasModels users and follow the checkout's conventions for optional tools. Leave transient, multinetwork, and expansion formulations for later work.

## Generate paired scenarios

1. Start with a parsed case for a specific operating point. Keep its stable asset IDs and assign a caller-supplied `operating_point_id`. An operating point includes the network, nominations, bounds, prices, and other solve inputs before applying the contingency.
2. Solve the unmodified case once. For each variant, deep-copy the same input, call GasModels' contingency API, and capture the ordered application results and the effective edits before solving. Reuse a baseline only when the pre-contingency inputs, formulation, objective, optimizer settings, and solution-processing policy match. Keep a stable `baseline_scenario` reference in every row. The baseline row points to itself.
3. Keep components on the original graph when their status changes. Capture the exact post-application inputs passed to the solver. Detect unexpected changes to graph IDs or endpoints, and reject mixing distinct graphs in a single store.
4. If any event fails to apply, abandon the mutated copy, retain the full request and application outcomes, and record `application_failed`. Leave the scenario's effective pre-solve inputs and targets missing because no solve was attempted. An applied scenario with no primal solution is a separate outcome and keeps its effective inputs. This lets the ML user distinguish data-generation errors from solver results.

Use a script or callable function that can run a small batch end to end. Keep the Zarr writer callable separately so existing workers can provide prepared records, including their input snapshots, results, and provenance. The writer must leave caller-owned dictionaries intact.

## Zarr schema v1

Use a store per fixed graph. Keep stable integer GasModels asset IDs as `Int64`, independent of Julia dictionary order or Python array indices. Order component axes by numeric ID. Treat component type plus ID as the asset key. Each group has its own xarray-compatible dimension metadata and any coordinates it needs to be opened independently. Repeat one-dimensional component coordinates where necessary.

| Group | Required contents |
|---|---|
| Root attributes | `schema_name`, integer `schema_version = 1`, graph identifier, creation time in UTC |
| `topology` | `junction`, `pipe`, `compressor`, `receipt`, `delivery`, and `transfer` ID coordinates when present. Store pipe and compressor endpoint IDs and the attached junction ID for receipts, deliveries, and transfers. Include endpoints or attachments for any other graph component types present so connectivity can be reconstructed. |
| `scenarios` | `scenario` coordinate with zero-based row indices. One row per baseline or attempted variant. Store unique `scenario_id`, `operating_point_id`, `split_group_id`, `baseline_scenario` (local row index), `is_baseline`, `run_id`, scenario name, and application outcome. Include solver termination status, primal status, objective, solve time in seconds, and `usable_for_regression`. |
| `contingencies` | Ordered event records with `event_offset` of length `n_scenarios + 1` and columns on the `event` axis. For scenario row `i`, its events occupy `event_offset[i]:event_offset[i+1]` using Python's half-open slicing. Baselines have empty ranges. |
| `inputs` | Arrays on `(scenario, component)` for junction pressure bounds, nominal receipt injections, nominal delivery and transfer withdrawals, component operating status, and effective compressor ratio bounds. Include available injection/withdrawal bounds, dispatchability, bid/offer prices, and pipe/compressor physical parameters used by the formulation. A field that varies by scenario belongs on the scenario axis. Shared physical features such as pipe length and diameter may be stored once in `topology` when invariant. |
| `targets` | `junction_pressure(scenario, junction)` in Pa and `pipe_mass_flow(scenario, pipe)`, `compressor_mass_flow(scenario, compressor)` in kg/s. Each has a same-shaped `<quantity>_valid` mask. Use `Float64`, preserve signed flow in the stored from-to orientation, and include `units` attributes. |
| `provenance` | One metadata record per contributing solve run or worker environment, referenced by `run_id`. Store hardware, dependency fingerprint when available, Julia and GasModels versions, and solver configuration. |

If a component type is absent from the topology, omit its coordinate and dependent arrays. For fields on present axes, preserve missing numeric values as `NaN` and document the encoding for nullable categorical fields. Use the actual case data and steady-state formulation to decide which optional input features are relevant. Include a stable source-case identifier or content hash so the original case and its remaining formulation inputs can be retrieved. Use numeric arrays for the training fields and an interoperable UTF-8 encoding for text columns. Show how to open every group used by the Python example.

### Contingency event columns

Each event records `event_order` (zero-based within its scenario), `event_type`, `asset_type`, `asset_id`, `available_power_fraction` (NaN when inapplicable), `application_status` (applied, failed, or not attempted), and the GasModels diagnostic message when available. For a component outage, record the effective change to `status`. For a power derate, record the effective change to `c_ratio_max`. Use `changed_field`, `value_before`, and `value_after` for the current one-field event types. Capture the actual values before and after application so successive events against the same asset are auditable. Preserve the native scenario description when supplied.

GasModels' power outage API changes the compressor ratio limit. Read the resulting `c_ratio_max` from the mutated case and expose it in `inputs`, along with the event's requested power fraction. A no-op derate or outage on an already disabled asset has an event row even when the before and after values match.

### Targets, validity, and deltas

- Confirm the solution fields and per-unit conversions on the implementation checkout. The expected mappings are `junction.p`, `pipe.f`, and `compressor.f`. Use the solution's unit metadata, reuse GasModels conversion logic where it covers the exported fields, and normalize inputs and targets to their declared units on copies. Verify flow bases against a known SI result. Fail clearly on finite values whose units cannot be established.
- Preserve finite values returned by solution processors for inspection, along with the component status. Mark inactive assets invalid for the default regression view even when a processor returns a zero flow or midpoint pressure. Keep an active, usable, reported zero as a valid value. Use `NaN` for missing or nonfinite outputs. If the checkout supplies explicit backfill provenance, preserve it and exclude flagged placeholders from regression. Default `usable_for_regression` to a primal status of `FEASIBLE_POINT` and a termination status of `OPTIMAL` or `LOCALLY_SOLVED`. Preserve the original statuses so downstream users can apply a different policy. Failed application and rows failing the default solver policy have all target masks false.
- Derive `delta = variant - paired_baseline` at read time where both masks are true. Keep variant absolute values usable independently when their baseline fails. The default delta view excludes unavailable values and inactive assets. The contingency inputs still identify which component was disabled, and valid changes elsewhere in the graph remain targets.
- In the Python example, build graph inputs from topology, pre-solve inputs, and effective contingency state. Include baseline outputs only in a model variant that assumes a baseline solve will be available at inference. Show how to split by `split_group_id` before fitting scalers or sampling batches. Default this ID to the operating point ID and allow callers to group related operating points. Keep each baseline and all its variants in one split. Demonstrate filtering and masked deltas without using variant solver outputs as features.

## Run provenance

- **Hardware.** Locate the hardware collector on the `metadata` Git branch in the implementation checkout or its configured remotes. Reuse its existing fields and collection logic. Persist its structured output under the associated run record and record the source branch commit when available. Capture on the process that executes the solves so a separate export machine cannot overwrite the solver hardware. If the branch is unavailable, report that dependency and finish the remaining work. Verify hardware integration against the branch before calling it complete.
- **Julia dependencies.** When available, store `dependency_hash_algorithm = "sha256"`, `dependency_hash_schema = 1`, and `dependency_hash`. Capture `Pkg.dependencies()` in the active **solve** environment. Canonicalize into UTF-8 JSON with package rows sorted by UUID, fixed field order, and sorted dependency edges. Include UUID, name, version, tree hash, tracking mode, and Git revision when available. Use explicit nulls for unavailable values and omit machine-local source paths from the fingerprint. Hash the canonical bytes, and retain the canonical dependency snapshot once per fingerprint so it can be inspected or rehashed. If collection fails, record an explicit unavailable status and reason.
- **Source and settings.** Record Julia version, GasModels version, GasModels Git commit and dirty state when available, formulation, optimizer/version, selected linear solver when known, and effective solver settings supplied by the caller. A path-tracked dependency can retain the same Pkg metadata after source edits. For such dependencies, record source commit and dirty state when available, including GasModels if it is the active checkout.

## Storage and delivery

Use Zarr v3 native dimension names. In Zarr.jl, create a `(component, scenario)` array for a Python-facing `(scenario, component)` dataset and pass dimension names in Julia order. Start with chunks of up to 32 scenarios by all components of one type, using a lossless codec supported in both languages. Write batches in one writer. Build each store in a temporary sibling directory on the same filesystem and publish it only after successful completion. Require a new destination path for each store.

Deliver the Julia batch generator and writer, a short setup and schema guide, and a reproducible Python xarray example. The example should read a scenario batch, join events to cases, and return baseline and variant targets, validity masks, and masked deltas by component ID.

## Acceptance criteria

1. On an existing small repository fixture, generate a baseline and demonstrate a pipe outage, a compressor derate, and a multi-event scenario through the public steady-state solve path. Use deterministic fixture data for negative cases where a specific solver failure would be unreliable.
2. Verify that each variant starts from an independent baseline copy. Check requested event order, asset IDs, application outcomes, and effective pre/post values, including two events on the same asset and a failed application after a successful event.
3. Read the generated store in Julia and Python. Check named axes and values by ID on a nonsquare fixture with a large `Int64` asset ID, a reverse flow, an active zero flow, a missing result, and a status-zero backfill. Verify steady-state SI and per-unit inputs produce equivalent stored targets and that baseline deltas match an independent calculation.
4. Verify that no-primal results and invalid baselines do not generate valid delta labels. Demonstrate that the split keeps paired rows together and that an absent component type opens cleanly in xarray.
5. Demonstrate that reordering dependency records does not alter the fingerprint and changing a version, tree hash, or dependency edge does. Verify that stored hardware matches the `metadata` collector output for the worker. Verify that an interrupted or invalid write cannot publish a partial store.

## References

- [GasModels contingency types and application API](https://lanl-ansi.github.io/GasModels.jl/latest/contingency/)
- [GasModels result format](https://lanl-ansi.github.io/GasModels.jl/latest/result-data/)
- [Julia Pkg API](https://pkgdocs.julialang.org/v1/api/#Pkg.dependencies)
- [Zarr.jl API reference](https://juliaio.github.io/Zarr.jl/stable/reference)
- [xarray Zarr encoding](https://docs.xarray.dev/en/stable/internals/zarr-encoding-spec.html)
