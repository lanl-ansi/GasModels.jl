# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

GasModels.jl is a Julia/JuMP package for steady-state and transient natural gas network optimization, built on top of InfrastructureModels.jl (`_IM`). It decouples **problem specifications** (gf, ogf, ne, ls, nels, transient ogf) from **physics formulations** (WP, DWP, CWP, CRDWP, LRDWP, LRWP).

## Commands

```bash
# Run the full test suite (test deps: Ipopt, HiGHS, Juniper, MathOptInterface)
julia --project -e 'using Pkg; Pkg.test()'

# Build docs (outputs to docs/build/; do not commit build output)
julia --project=docs docs/make.jl
```

Running a single test file: `test/runtests.jl` does not take test arguments. It sets up the shared solvers (`ipopt_solver`, `highs_solver`, `juniper_solver`, plus the aliases `nlp_solver`, `lp_solver`, `mip_solver`, `minlp_solver`, `misocp_solver`) and loads `common.jl`, then includes every file. To run just one file, comment out the other `include`s in the `@testset` block for the moment, or reproduce the solver setup in a REPL started in `test/` (with test dependencies available, e.g. via TestEnv.jl) and `include` the file you want. Test files use paths relative to `test/` (e.g. `"../test/data/matgas/case-6.m"`), so the working directory has to be `test/`, which is what `Pkg.test()` uses.

CI runs on Julia 1.10 and latest 1.x (Linux, macOS, Windows).

## Architecture

### Layered dispatch: problem → template → formulation

1. **Problem specs** (`src/prob/*.jl`): each defines `solve_<prob>(file_or_data, model_type, optimizer; kwargs...)`, which calls `run_model(..., build_<prob>; solution_processors=[...])` from `src/core/base.jl`. The `build_<prob>(gm)` function calls `variable_*`, `constraint_*` and `objective_*` functions. Steady-state builders loop over `gm.setting["config"]["networks"]` (default `[nw_id_default]`), so you can solve selected networks of a multinetwork.
2. **Constraint templates** (`src/core/constraint_template*.jl`): signature `constraint_foo(gm::AbstractGasModel, k; n=nw_id_default)`. They pull parameters out of `ref(gm, n, ...)` and call the formulation-specific method with explicit arguments. Templates must not touch JuMP variables.
3. **Formulation implementations** (`src/form/*.jl`, `src/core/constraint*.jl`): signature `constraint_foo(gm::AbstractXModel, n::Int, k, <params...>)`. These build the actual JuMP constraints, using `var(gm, n, :sym, k)` and registering them through `_add_constraint!`.
   - `src/core/constraint.jl` holds implementations shared across all `AbstractGasModel`s.
   - `src/core/constraint_mi.jl` / `constraint_template_mi.jl` cover `AbstractMIModels = Union{CRDWP, DWP, LRDWP}` (binary direction variables `y`).
   - Each formulation must define `variable_form_specific(gm, nw)`. A no-op is fine.

The type hierarchy lives in `src/core/types.jl`. Note that `AbstractCWPModel <: AbstractWPModel`, so CWP inherits WP methods unless it overrides them. Concrete model structs are declared with the `@gm_fields` macro.

### Data pipeline

- `parse_file` (`src/io/common.jl`) dispatches on extension: `.m` (MATGAS, `io/matgas.jl`), `.zip` (GasLib XML, `io/gaslib.jl`), `.json`. Unless `skip_correct=true`, it then runs `correct_network_data!`, which converts to SI units and then to **per-unit**. Solvers work on per-unit data, and solution processors such as `sol_psqr_to_p!` and the compressor/regulator ratio processors convert the results back.
- `ref_add_core!` (`src/core/base.jl`) builds the `ref` dict: filtered active components, `:bounded_compressors`, junction adjacency maps (`:pipes_fr`, `:pipes_to`, ...), parallel edges, degrees, and precomputed pipe resistances. Optional extensions are in `src/core/ref.jl` (`ref_add_ne!`, `ref_add_transient!`, `ref_disregard_compressor_energy!`, ...) and are passed through `ref_extensions=[...]`.
- Keys in `_gm_global_keys` (`src/GasModels.jl`) are network-wide parameters (bases, gas constants, unit flags) that `_IM` stores in `gm.ref[:it][:gm]`, not per network.
- Transient problems use `parse_files(static_file, transient_csv; total_time, time_step, spatial_discretization, additional_time)` (`io/transient.jl`). This produces a time-discretized multinetwork. Non-periodic time series get a periodic spline fit (Dierckx).

### Naming conventions (from `docs/src/developer.md`)

- `p` is **pressure squared** in the math docs; in code, `:p` is pressure and `:psqr` is pressure squared. `f` = mass flow, `fl` = consumption (load), `fg` = production.
- Suffix `_ne` = network expansion, `_ls` = variable production/consumption, `_on_off` = either-or binary choices (valves, direction).
- Everything not starting with `_` is exported automatically (`src/core/export.jl`). Prefix internal helpers with `_` rather than adding them to an exclude list.

### Logging

Use the package macros `@_info`, `@_warn`, `@_debug`, `@_error` (the last one also throws) instead of the Base logging macros. `GasModels.silence()` suppresses output, and tests call it.

## Solver expectations

Continuous formulations (WP, CWP, LRWP) work with Ipopt/HiGHS. Formulations with discrete direction or valve variables (DWP, CRDWP, LRDWP) need an MINLP/MIP solver; tests use Juniper (Ipopt + HiGHS). Note that any model with valves becomes mixed-integer.

## Releases

Record changes in `CHANGELOG.md` under the `## staged` heading. The version in `Project.toml` is authoritative; the `VERSION` file is not kept in sync.
