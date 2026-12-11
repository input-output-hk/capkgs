# Content Addressed Packages

Release builds of Cardano and related tools, published as content-addressed
Nix closures.

## Purpose

Evaluating and building these projects is slow. Hydra builds each release
once; capkgs converts the result with `nix store make-content-addressed` and
uploads it. A content-addressed store path is named after its contents, so
Nix verifies a download by itself: consumers need no trusted signing key, no
substituter configuration, and no evaluation of the source project.

## Usage

Requires Nix `minimumNixVersion` (`nix/lib.nix`) or newer with the `flakes` and
`fetch-closure` experimental features. Nix 2.17–2.34 hash self-referencing
store paths differently and can't verify these closures; the flake says so
instead of failing with a hash mismatch.

    {
      inputs.capkgs.url = "github:input-output-hk/capkgs";
      outputs = { capkgs, ... }: {
        packages.x86_64-linux.cardano-node =
          capkgs.legacyPackages.x86_64-linux.IntersectMBO.cardano-node.cardano-node;
      };
    }

Packages live at `legacyPackages.<system>.<owner>.<repo>.<name>`:

- `<package>-<version>`, e.g. `cardano-node-10-5-1`: one specific version.
- `<package>`, e.g. `cardano-node`: the newest published version.

Pin the flake input to keep a version; the catalog keeps the newest `keep`
versions of each source (`projects.json`).

These names replace v1's `packages.<system>.<attr>-<owner>-<repo>-<version>-<rev>`
attributes. To upgrade, list the new names with
`nix eval --json github:input-output-hk/capkgs#legacyPackages.x86_64-linux.<owner>.<repo> --apply builtins.attrNames`.

## How it works

Hydra (ci.iog.io) evaluates and builds every source: one jobset per tag or
tracked branch. The capkgs service on the Hydra host reads Hydra's database,
converts each successful build of a configured job with
`nix store make-content-addressed`, verifies it from the public cache with no
trusted keys, and records it in the catalog in the bucket. The `Sync` workflow
mirrors that catalog into `catalog/` with nothing but `github.token`.

- `projects.json`: which repositories, which of their Hydra jobsets are
  versions, and which Hydra jobs are published under which package names.
- `catalog/<owner>/<repo>.json`: the verified mirror of the published entries.

Build failures and logs are in Hydra; capkgs keeps no other state. See
[DESIGN.md](DESIGN.md) for the types and the pipeline.

## Development

    nix develop ./dev
    just check     # unit, workflow, Hydra DB and VM tests
    just sync      # mirror the published catalog into catalog/

## GitHub Actions

`PR checks` validates the configuration and runs the tests. Fork PRs run with
a read-only token; configure GitHub's fork-workflow approval settings if
maintainer approval is required. For manual PR checks, dispatch this workflow
from reviewed `main` code with both `pr_number` and its full reviewed
`head_sha`. A changed PR head is rejected.

`Sync` runs hourly, on pushes to `main` and on dispatch. It needs no secrets:
it reads the public cache and commits with `github.token`. A catalog entry
whose path the cache doesn't serve fails the job and nothing is committed.
