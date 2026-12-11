# CLAUDE.md

Guidance for Claude Code (claude.ai/code) in this repository.

## Project Overview

capkgs publishes what Hydra (ci.iog.io) built of Cardano and related tools
as content-addressed (CA) Nix closures. Consumers fetch them with
`builtins.fetchClosure` and need no trusted keys, no substituters, and no
evaluation of the source projects. [DESIGN.md](DESIGN.md) holds the types, the
pipeline and the test plan; keep it in sync with the code.

## Key Commands

```bash
nix develop ./dev      # nushell, nix, just, capkgs (direnv does this)
just check             # unit, workflow, Hydra DB and NixOS VM tests
nu tests/unit.nu       # unit tests only, fast
capkgs sync .          # mirror the published catalog into catalog/
```

## Layout

- `capkgs/` - nushell module (0.116, from nixos-26.11)
  - `projects.nu` validates `projects.json`
  - `hydra.nu` the one query of Hydra's database and its row shapes
  - `versions.nu` tag resolution (`git ls-remote`), versions, retention
  - `targets.nu` target expansion, collisions (pure)
  - `catalog.nu` entries, put/has/prune, the `catalog/` directory
  - `s3.nu` catalog files through the bucket's S3 API, scrubbing
  - `build.nu` realise, meta eval, make-content-addressed, verify
  - `naming.nu`, `json.nu`, `shape.nu` names, JSON files, shape checks
- `bin/capkgs` - CLI: `publish` (the service), `sync` (the workflow), `check`
- `tests/unit.nu` - unit tests; `tests/hydra-db.nu` + `hydra-fixture.sql` -
  the query against the fork's schema
- `flake.nix` + `nix/lib.nix` - the consumer flake: no inputs, only
  `legacyPackages` and `nixosModules`. A `packages` output would be forced by
  `nix run`'s `packages.<system>` search and pull in nixpkgs for consumers.
- `nix/module.nix` - `services.capkgs` for the Hydra host
- `dev/flake.nix` - package, checks, devShell; nixpkgs and the Hydra devx-ci
  deploys are locked inputs here
- `nix/package.nix` - the `capkgs` package (pins nushell and Nix)
- `nix/tests/` - VM test, fixture forge and fixture flake
- `projects.json` (hand-written), `catalog/` (written by `capkgs sync`)

## Rules

- Every config field is required; validation rejects missing and unknown
  fields. Don't add defaults.
- An entry enters the catalog only after `nix store verify` against the public
  store with no trusted keys succeeds.
- The Nix that runs `make-content-addressed` is `nixVersions.nix_<minimumNixVersion>`
  (`nix/lib.nix`), exposed as `capkgs.nix` and recorded per entry: CA paths of
  self-referencing outputs changed in that version, so it is also what
  consumers need. Change the version only in `minimumNixVersion`.
- nushell 0.116 wraps errors raised inside `each`/`items` closures and loses
  their message; code that raises uses `for` loops so messages survive.
- Hydra's schema is read in `hydra.nu` only; keep the `hydra` input of
  `dev/flake.nix` at the revision in devx-ci's flake.lock.
- Changes to behaviour need a unit test or a VM test assertion.

## Design Decisions

**Why sequential processing?** Simplicity and debuggability; a source's
catalog is uploaded after each target, so a crash loses at most one
conversion.

**Why no state besides the catalog?** Hydra holds versions, builds, failures
and logs. A capkgs-side failure is logged, fails the run, and is retried by
the next run; there is nothing to clear by hand.

**Why does the service not write to GitHub?** Publishing needs bucket
credentials, which stay on the Hydra host. The `Sync` workflow pulls the
verified catalog with nothing but `github.token`.
