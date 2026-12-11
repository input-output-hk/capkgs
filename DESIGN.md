# capkgs v3 design

Status: design agreed 2026-12-11; implemented. It replaces v2 (discovery
via the GitHub API, local builds, publishing from GitHub Actions).

## Goal

Publish a catalog of release builds as content-addressed (CA) closures that
anyone on Nix ≥ `minimumNixVersion` (`nix/lib.nix`) can fetch with
`builtins.fetchClosure` and **no trusted keys** and no local rewrite.

## Overview

Hydra (ci.iog.io) already evaluates and builds every release: the GitHub
bridge creates one jobset per pushed tag, and Hydra keeps the results and
logs. capkgs does not evaluate or build anything Hydra hasn't built. It
converts what Hydra built to CA, publishes it, and curates the catalog.

```
GitHub ──hook──▶ bridge ──▶ Hydra jobsets ──▶ Hydra DB + cache.iog.io (input-addressed)
                                                   │
                       capkgs service (Hydra host) ◀┘  read-only DB role
                         │  make-content-addressed, verify
                         ▼
                 bucket: CA closures + capkgs/catalog/*.json  (served by cache.iog.io)
                         │  public HTTP
                         ▼
          capkgs sync (GitHub Actions, github.token only) ──▶ catalog/ in git
                                                                 │
                                       consumers: github:input-output-hk/capkgs#…
```

Roles and credentials:

| Part | Runs on | Credentials |
|---|---|---|
| capkgs service | Hydra host, systemd timer | bucket write (the host's existing R2 file), read-only Hydra DB role, `nix-access-tokens` for flake inputs fetched during meta eval |
| capkgs sync | GitHub Actions | `github.token` with `contents: write` |
| consumer flake | anywhere | none |

GitHub is only read by the service: an anonymous `git fetch` of this
repository for `projects.json`, and anonymous `git ls-remote` of sources.

## Sources and versions

A source is a GitHub repository `<owner>/<repo>` with a Hydra project named
by the bridge's rule: `/` and `.` become `-` (`IntersectMBO/cardano-node` →
`IntersectMBO-cardano-node`). Repositories the bridge doesn't cover get a
project and jobsets created by hand under the same name, e.g. one jobset
tracking the default branch, polled at an interval.

A **version** is a jobset of that project whose name matches the source's
`versions` pattern. Its state is the jobset's latest evaluation:

- `rev`: from the evaluation's immutable `flake` reference (`?rev=`).
- `timestamp`: the evaluation's Unix time. Tag jobsets are only evaluated on
  push, so this is when the tag arrived.
- `name`: the bridge names a tag's jobset with `.` replaced by `-`. The
  version name is the tag `t` from `git ls-remote --tags` of the source with
  `escape(t) == jobset name` and peeled rev == `rev`. With no such tag the
  jobset tracks a branch and the version name is the jobset name; its entry
  moves to each new rev.

Retention: the `keep` newest versions per source by `timestamp`, ties broken by
name. A version that drops out of retention loses its catalog entries.

## Targets

A **target** is one successful build (`finished = 1`, `buildStatus = 0`)
of a configured job in a retained version's latest evaluation. Hydra's own
failures, aborts and unfinished builds are not targets: they are visible in
Hydra with their logs, and capkgs records nothing about them. A job that
later succeeds in a new evaluation becomes a target then.

A target is pending unless the catalog has its entry at the same rev.

## Pipeline (one run of the service)

```
git fetch this repo ─▶ projects.json
Hydra DB, one query ─▶ jobsets, latest evals, successful builds of configured jobs
per source:
  git ls-remote, if it has versions ─▶ version names
  retention ─▶ versions; their builds ─▶ targets
  bucket (S3 API) ─▶ catalog (authoritative copy); prune to the versions; upload if changed
  for each pending target:
    realise   nix-store --realise <out> (substitutes from the host's caches); out is a directory
    meta      nix eval <eval flake>#hydraJobs.<job> --apply <pname, meta, exeName>
    ca        nix store make-content-addressed --to s3://<bucket>?… <out>
    verify    nix store verify --recursive --store <store>
                --option trusted-public-keys '' --option substituters '' <ca path>
    entry     put it, prune, upload capkgs/catalog/<owner>/<repo>.json
```

An entry is written only after verify succeeds. The catalog file of a source
is uploaded after each target, so a crash loses at most one conversion.

A target failing at any step is logged with the step and reason, and the run
continues with the next target. A source failing as a whole (its tags, its
catalog in the bucket, a name collision) is logged the same way and the run
continues with the next source. The run exits non-zero naming every failed
target, which the host alerts on. Nothing about the failure is stored: the
next run tries again. A failure here is capkgs' or the store's, never the
package's, since Hydra already built it.

The meta eval reuses what Hydra fetched and built (sources and IFD outputs
are in the store), so it costs CPU but no fetches or builds. Nix's eval
cache is per user and not shared with Hydra's evaluator.

The Nix that runs `make-content-addressed` is pinned by the `capkgs` package
(`nixVersions.nix_<minimumNixVersion>` from `nix/lib.nix`, exposed as
`capkgs.nix`) and recorded per entry. Nix 2.17–2.34 hash self-references
without their positions (NixOS/nix#15931), so they compute different CA paths
for self-referencing outputs and reject ours. Consumers need Nix ≥
`minimumNixVersion`; `nix/lib.nix` throws a message saying so on older
versions.

## Hydra DB access

The service reads Hydra's Postgres through a read-only role over the local
socket, with one query per run in one transaction (`capkgs/hydra.nu`):
jobsets of the configured projects matching their `versions` pattern, each
one's latest evaluation, and that evaluation's finished, successful builds
of configured jobs with their `out` output.

The schema is Hydra's, not ours. The query lives in one module; every row is
shape-checked and a mismatch aborts the run naming the column. Output paths
must be full `/nix/store/<hash>-<name>` paths, as the fork devx-ci deploys
writes them (`crates/db`, `store_dir.display`); its Perl strips the store
directory only when inflating columns. Jobsets are filtered by the `versions`
pattern after the query, so patterns have one regex dialect. The `hydra-db`
check runs the query against the fork's `hydra.sql` (the revision in
devx-ci's flake.lock), and the VM test runs the fork's Hydra.

## Sync (GitHub Actions)

The service reads and writes catalog files through the bucket's S3 API with
the host's credentials (curl with SigV4), so it never sees a cached copy;
a missing file is an empty catalog.

`capkgs sync <root>` downloads `capkgs/catalog/<owner>/<repo>.json` for each
configured source from `store` (a missing file drops the source from git), shape-checks it, verifies every new or
changed entry's path against `store` with no trusted keys, writes
`catalog/`, and the workflow commits it with `github.token`. A path that
fails verification fails the job and nothing is committed. The service
uploads catalog files with `Cache-Control: no-store`, so the edge never
serves sync a stale catalog.

## Types

### Config (`projects.json`, hand-written)

```
Config
  schema  : 3                      -- refuse the v2 layout instead of misreading it
  hydra   : URL                    -- Hydra instance; links in entries point here
  store   : URL                    -- public cache serving the bucket: outputs are substituted
                                   -- from it and CA closures are verified against it
  bucket  : BucketName             -- where CA closures and catalog files are uploaded
  region  : S3Region               -- region of that bucket ("auto" on R2); the endpoint and
                                   -- credentials come from the host, not the config
  keep    : PositiveInt            -- versions retained per source
  sources : Map SourceKey Source   -- SourceKey = "<owner>/<repo>": the catalog file, the
                                   -- consumer attribute path, and (escaped) the Hydra project

Source
  versions : Regex                 -- anchored; jobset names that are versions,
                                   -- e.g. ^\d+-\d+-\d+$ for tags, ^main$ for a branch
  jobs     : NonEmpty (Map JobName PackageName)
                                   -- Hydra job → published package name; the system
                                   -- comes from the build. PackageName matches
                                   -- ^[A-Za-z_][A-Za-z0-9_-]*$: an attribute name as is
```

Unknown or missing fields and fields of the wrong type are rejected, naming
the field. A source key has no `.` or `..` segment, since it names a file
under `catalog/`, and no two keys escape to one Hydra project. Patterns must
compile and be anchored.

### Target (in memory)

```
Target
  source, version, rev, system, job, build
  out   : StorePath   -- input-addressed output Hydra built
  flake : FlakeRef    -- the evaluation's immutable flake reference
  name  : <package>-<version>, sanitised ([^A-Za-z0-9_-] → -)
  alias : <package>
```

Names must be unique per source and system, and no alias may equal a name;
violations abort the run.

### Catalog (`catalog/<owner>/<repo>.json`, machine-written)

```
SourceCatalog = Map System { entries : Map Name Entry, latest : Map Alias Name }

Entry
  path    : CAStorePath          -- the only fetchClosure input
  rev     : GitRev40
  version : String
  job     : JobName              -- with rev, rebuilds the Hydra job
  build   : HydraBuildId         -- Hydra's record of the build: logs, provenance of path
  pname   : String               -- derivation pname, else parsed from its name
  meta    : Meta                 -- derivation meta minus `position` and `outputsToInstall`
                                 -- (the package only has `out`); empty if absent
  exeName : Optional String      -- present only when the derivation sets it
  nix     : String               -- Nix version that produced `path`
```

Pruning keeps the entries of retained versions whose name is the one the
config gives their job now, so entries of versions out of retention and of
jobs no longer configured are removed. It works on versions, not targets:
the entry of a moving branch stays at its old rev while the new rev builds,
fails in Hydra or fails conversion, until a conversion at the new rev
replaces it. `latest` points each alias at the entry of its newest version.
Outputs must be directories.

The bucket copy is authoritative; `catalog/` in git is its verified mirror.
There is no other persistent state: no versions, failures or exclusions file.

## Consumer flake

```
legacyPackages.<system>.<owner>.<repo>.<name>    -- one entry
legacyPackages.<system>.<owner>.<repo>.<alias>   -- newest entry
```

`<system>` ranges over the four platforms Hydra builds for (a constant in
`nix/lib.nix`); a source without builds for one is empty there.

The consumer flake has no inputs and no outputs besides `legacyPackages` and
`nixosModules`: `nix run capkgs#legacyPackages…` first searches
`packages.<system>`, so any tooling output there would be evaluated for
consumers. `nixosModules.default` builds the service from the importing
system's `pkgs`, so it adds no inputs. Tooling, tests and the dev shell live
in the `dev/` flake. Each repo's file is parsed only when that repo is
accessed. Every package is a `builtin:buildenv` derivation over
`fetchClosure { fromStore = config.store; fromPath = entry.path; }`: Nix
builds it itself, so consumers fetch nothing but the closure, and nixpkgs is
never evaluated. An `exeName` becomes `meta.mainProgram` unless the entry's
meta sets one, so `nix run` starts it. Without the `fetch-closure`
experimental feature `nix/lib.nix` throws a message naming it.

## Deployment (devx-ci, public tenant)

`nixosModules.default` provides `services.capkgs` (`nix/module.nix`): a
systemd `DynamicUser` named `capkgs`, which is not a trusted Nix user, a
state directory holding the fetched repository, a timer (`startAt`), the
bucket credentials through `LoadCredential` (root-only files work), the S3
endpoint, the Hydra DB connection string, and systemd sandboxing. Every
option but `enable` and `package` is required. devx-ci adds the read-only
Postgres role `capkgs` and a `hydra-users capkgs capkgs` line in the ident
map the fork's `pg_hba` uses for the `hydra` database, memory
and CPU limits, and an alert on unit failure.

## Tests

### Unit (`tests/unit.nu`, `checks.x86_64-linux.unit`)

Config validation (missing, unknown and mistyped fields, anchored and
compiling patterns, package names, `..` source keys, keys escaping to one
project), Hydra names, row shapes and full store paths, flake revs, tag
peeling and resolution (escaped names, two tags on one rev, moved tags,
branches, ambiguous tags), retention, target expansion, collisions,
catalog put/has/prune (retention, moved branches, remapped jobs),
`latest` ordering, entry shape, catalog directory round-trip, credentials
parsing, scrubbing, step failures, and every `@example` against its
`--result`.

### Hydra DB (`tests/hydra-db.nu`, `checks.x86_64-linux.hydra-db`)

Postgres loaded with the fork's `hydra.sql` and `tests/hydra-fixture.sql`:
`hydra read` returns the latest evaluation per jobset of the configured
project only, with exactly its finished, successful builds of configured
jobs and their `out` output, including a build another jobset made.

### Integration (`nix/tests/vm.nix`, `checks.x86_64-linux.vm`, offline)

| Node | Role |
|---|---|
| `forge` | nginx + TLS (test CA) as `github.com`: the fixture repository and this repository's `projects.json` variants over git dumb HTTP; harmonia as the cache Hydra trusts |
| `hydra` | the fork's Hydra modules with a local builder; jobsets created through Hydra's API under the bridge's names; `services.capkgs` |
| `store` | garage 2 S3 with website access: the bucket and the public CA store |
| `builder` | runs `capkgs sync` with no credentials |
| `client234`, `clientMinimum` | Nix 2.34 / `capkgs.nix`, no trusted keys, no substituters |

Fixture jobs: `plain` (closure includes busybox), `selfref` (output contains
its own path), `withexe` (binary named by `exeName`, not pname), `broken`
(fails in Hydra), `singlefile` (builds, output is a file). Tags `v1.0.0`,
`v1.0.1`, and `v1.0.2` and `v1.0.3` on one commit, branch `main`; phase 2
adds `v1.0.4` and moves `main`. `keep = 3`.

- A store not serving the bucket fails every target at verify and writes no
  catalog; an unreachable S3 endpoint fails the source without naming it.
- A row of the wrong shape (an output path without the store directory)
  aborts the run naming the column before any conversion.
- Phase 1 publishes `plain`, `selfref` and `withexe` of the three newest
  versions, never sees `broken`, and fails `singlefile` naming it; the tags
  on one commit resolve to their own dotted names; entries name their Hydra
  job and build.
- A second run converts only the failing target and leaves the catalog
  unchanged.
- Sync mirrors exactly the verified catalog into git; a catalog entry whose
  path the store doesn't serve fails sync and changes nothing.
- Phase 2: the new tag enters, `v1.0.2` drops out, `v1.0.3` stays as it was,
  `main`'s entries move to the new rev.
- `clientMinimum` runs aliases and versions from the synced catalog; the
  self-referencing package prints its CA path; `nix run` starts the
  `exeName` binary; every path of the closure is content-addressed and
  carries no forge signature; a system without builds is empty; without
  `fetch-closure` the error names the feature. `client234` is refused with
  the "needs Nix >= <minimumNixVersion>" message.
