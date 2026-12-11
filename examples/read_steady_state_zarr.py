"""Inspect a GasModels steady-state Zarr scenario by ID or read a batch with xarray."""

import argparse

import numpy as np
import xarray as xr


def open_store(path):
    groups = ("topology", "scenarios", "contingencies", "inputs", "targets", "provenance")
    options = dict(consolidated=False, mask_and_scale=False, chunks=None)
    with xr.open_zarr(path, **options) as root:
        if (root.attrs.get("schema_name"), root.attrs.get("schema_version")) != (
            "gasmodels_steady_state",
            1,
        ):
            raise ValueError("Expected a GasModels steady-state Zarr schema v1 store")
    return {group: xr.open_zarr(path, group=group, **options) for group in groups}


def read_scenario(store, scenario_id):
    """Read one named scenario, with input and target arrays indexed by asset ID."""
    scenarios = store["scenarios"]
    row = scenarios["scenario_id"].to_index().get_loc(scenario_id)
    contingencies = store["contingencies"]
    start, stop = contingencies["event_offset"][row : row + 2].values
    return {
        "scenario": scenarios.isel(scenario=row),
        "inputs": store["inputs"].isel(scenario=row),
        "targets": store["targets"].isel(scenario=row),
        "events": contingencies.drop_vars("event_offset").isel(event=slice(start, stop)),
    }


def split_rows(scenarios, validation_fraction=0.2, seed=0):
    """Split entire operating-point groups before fitting scalers or sampling batches."""
    groups = np.unique(scenarios.split_group_id.values)
    shuffled = np.random.default_rng(seed).permutation(groups)
    count = min(len(groups) - 1, max(1, round(len(groups) * validation_fraction)))
    validation = scenarios.split_group_id.isin(shuffled[:count])
    return scenarios.scenario.values[~validation.values], scenarios.scenario.values[validation.values]


def read_batch(store, rows):
    """Return effective inputs, ordered events and masked target pairs for scenario rows."""
    selected = store["scenarios"].sel(scenario=rows)
    targets = store["targets"]
    variant = targets.sel(scenario=rows)
    baseline_row = selected.baseline_scenario.values
    paired = selected.baseline_scenario >= 0
    baseline = targets.sel(scenario=np.maximum(baseline_row, 0)).assign_coords(
        scenario=selected.scenario.values
    )

    delta = xr.Dataset()
    for quantity in ("junction_pressure", "pipe_mass_flow", "compressor_mass_flow"):
        if quantity not in targets:
            continue
        mask = quantity + "_valid"
        baseline[mask] = baseline[mask] & paired
        baseline[quantity] = baseline[quantity].where(paired)
        valid = variant[mask] & baseline[mask] & ~selected.is_baseline
        delta[quantity] = (variant[quantity] - baseline[quantity]).where(valid)
        delta[quantity].attrs = variant[quantity].attrs.copy()
        delta[mask] = valid

    contingencies = store["contingencies"]
    offsets = contingencies.event_offset.values
    events = {
        int(row): contingencies.isel(event=slice(offsets[row], offsets[row + 1]))
        for row in selected.scenario.values
    }
    return {
        "topology": store["topology"],
        "scenarios": selected,
        "events": events,
        "inputs": store["inputs"].sel(scenario=rows),
        "variant": variant,
        "baseline": baseline,
        "delta": delta,
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("store")
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--scenario", help="Scenario ID (defaults to the first scenario)")
    mode.add_argument("--batch", action="store_true", help="Show a training batch with baseline deltas")
    parser.add_argument("--pipe", type=int, help="Show the mass flow and validity for this pipe ID")
    args = parser.parse_args()
    if args.batch and args.pipe is not None:
        parser.error("--pipe selects a pipe in a single scenario")

    store = open_store(args.store)
    try:
        if args.batch:
            train, validation = split_rows(store["scenarios"])
            batch = read_batch(store, train[:8])
            usable = batch["scenarios"]["usable_for_regression"]
            print(f"{len(train)} train rows, {len(validation)} validation rows")
            print(f"{usable.sum().item()} usable rows in the first training batch")
            print(batch["delta"])
            return

        scenario_id = args.scenario or store["scenarios"]["scenario_id"][0].item()
        try:
            case = read_scenario(store, scenario_id)
        except KeyError:
            parser.error(f"Unknown scenario ID {scenario_id!r}")
        outcome = case["scenario"]["application_outcome"].item()
        print(f"Scenario {scenario_id!r} ({outcome})")
        targets = case["targets"]
        if args.pipe is None:
            print("Target arrays", ", ".join(targets.data_vars))
        else:
            try:
                flow = targets["pipe_mass_flow"].sel(pipe=args.pipe)
                valid = targets["pipe_mass_flow_valid"].sel(pipe=args.pipe).item()
            except KeyError:
                parser.error(f"No pipe mass flow array entry for asset ID {args.pipe}")
            print(f"Pipe {args.pipe} mass flow is {flow.item():g} {flow.attrs['units']} (valid={valid})")
    finally:
        for dataset in store.values():
            dataset.close()


if __name__ == "__main__":
    main()
