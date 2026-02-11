# ARCH11: Configurable Public Roots for Taint Analysis

## Goal

Allow users to override or extend the set of public root registers via a
JSON sidecar file, instead of hard-wiring the GHC calling convention.

## Scope

- JSON config file for public roots (register list).
- CLI flag to load the config (aligned with existing taint config flow).
- No new dependencies beyond aeson/text/containers.

## Config Model

Example:

{
  "public_roots": ["SP", "X29", "X19", "X20", "X21", "X28", "X18", "XZR", "WZR"]
}

Semantics:

- If provided, the public root list fully replaces the default set.
- Unknown registers remain `Unknown` unless seeded by other policies.
- Invalid register names are a configuration error.

## Integration Points

- Extend CLI to accept `--public-roots <path>` (or similar).
- Parse config at startup; pass into analysis environment.
- Initialize `TaintState` using configured public roots when present.
- Inter-proc summaries continue to assume caller-saved unknown unless
  overridden by config.

## Reporting

- Emit a clear error on invalid register names.
- Optional warning if config is empty (all roots unknown).

## Risks

- Overly permissive roots can hide issues; docs should caution users.
- Different ABIs may require different defaults; allow opt-in override.
