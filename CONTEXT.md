# capkgs

capkgs publishes packages that Hydra built as content-addressed closures, so
consumers get them without evaluating the projects they come from.

## Language

**Source**:
A GitHub repository `<owner>/<repo>` whose packages capkgs publishes.
_Avoid_: project, upstream

**Hydra project**:
The Hydra container of jobsets for one source, named by escaping `<owner>/<repo>`.

**Jobset**:
A Hydra unit evaluating one flake reference; its latest evaluation's builds are what capkgs converts.

**Bridge**:
The hydra-github-bridge service that creates jobsets from GitHub pushes and pull requests.
_Avoid_: GitHub integration, webhook

**Escaped name**:
A ref or repository name with `/` and `.` replaced by `-`, as the bridge names jobsets and projects.

**Version**:
A named rev of a source that capkgs publishes; either a **Tag version** or a **Pin**.
_Avoid_: release

**Tag version**:
A version discovered from a bridge jobset of a pushed tag.

**Pin**:
A version the deployment config fixes at a rev, built in a jobset capkgs owns.
_Avoid_: override, lock

**Entry**:
One published content-addressed closure: a package of a version, for one system.

**Catalog**:
All entries capkgs currently publishes.
**SourceCatalog** is the catalog for one source.

**Snapshot**:
The immutable consumer flake of one catalog state, named by its content hash.

**Flake URL**:
The mutable URL consumers put in their inputs; it always answers with the current snapshot and names it as immutable.
_Avoid_: latest URL, pointer

## Relationships

- A **Source** has one **Hydra project**
- A **Hydra project** has many **Jobsets**
- The **Bridge** names a **Jobset** by the **Escaped name** of the pushed ref
- A **Tag version** has one bridge **Jobset**; a **Pin** has one capkgs **Jobset**
- A **Version** has one **Entry** per package and system
- A **Catalog** state has one **Snapshot**; a consumer's lock records a **Snapshot**, and updating re-reads the **Flake URL**

## Flagged ambiguities

- "pin" in capkg means GC protection of a closure; here it means a configured version at a fixed rev. capkg is not used, so the term is ours.
