# Reading Hydra's database. The schema is Hydra's, not ours: the query lives
# here only, and every row is shape-checked so a schema change aborts the run
# naming the column instead of publishing something wrong.

use shape.nu *
use naming.nu hydra-name

# For every jobset of the given projects, its latest evaluation and that
# evaluation's finished, successful builds of the given jobs with their `out`
# output. `:'projects'` is {<project>: [<job>]}. Jobsets are filtered by
# version pattern in nushell, so the patterns keep one regex dialect.
const QUERY = "
SET TRANSACTION READ ONLY;
WITH wanted AS (
  SELECT key AS project, ARRAY(SELECT jsonb_array_elements_text(value)) AS jobs
  FROM jsonb_each(:'projects'::jsonb)
),
latest AS (
  SELECT DISTINCT ON (e.jobset_id)
    j.project, j.name AS jobset, w.jobs, e.id, e.timestamp, e.flake
  FROM wanted w
  JOIN jobsets j ON j.project = w.project
  JOIN jobsetevals e ON e.jobset_id = j.id
  ORDER BY e.jobset_id, e.id DESC
)
SELECT coalesce(json_agg(json_build_object(
  'project', l.project,
  'jobset', l.jobset,
  'eval', l.id,
  'timestamp', l.timestamp,
  'flake', l.flake,
  'builds', (
    SELECT coalesce(json_agg(json_build_object(
      'id', b.id, 'job', b.job, 'system', b.system, 'out', o.path
    ) ORDER BY b.id), '[]'::json)
    FROM jobsetevalmembers m
    JOIN builds b ON b.id = m.build
    JOIN buildoutputs o ON o.build = b.id AND o.name = 'out'
    WHERE m.eval = l.id AND b.job = ANY(l.jobs) AND b.finished = 1 AND b.buildstatus = 0
  )
) ORDER BY l.project, l.jobset), '[]'::json)
FROM latest l;
"

const ROW_KEYS = [project jobset eval timestamp flake builds]
const BUILD_KEYS = [id job system out]

# The query's parameter: each configured source's Hydra project and jobs.
@example "projects" {
  {"o/r.s": {versions: '^x$', jobs: {"x86_64-linux.a": a}}} | projects-param
} --result {o-r-s: ["x86_64-linux.a"]}
export def projects-param []: record -> record {
  $in | items {|key, source| [($key | hydra-name) ($source.jobs | columns)] } | into record
}

def validate-build [what: string]: any -> nothing {
  let b = $in
  exact-keys $b $BUILD_KEYS $what
  of-type $b.id int $"($what).id"
  of-type $b.job string $"($what).job"
  string-matching $b.system '^[a-z0-9_]+-[a-z0-9]+$' $"($what).system" "a Nix system"
  store-path $b.out $"($what).out"
}

# Check the shape of the query's result, returning it.
export def validate-rows []: any -> list<record> {
  let rows = $in
  list-of $rows "Hydra rows"
  for row in ($rows | enumerate) {
    let what = $"Hydra row ($row.index)"
    let r = $row.item
    exact-keys $r $ROW_KEYS $what
    of-type $r.project string $"($what).project"
    of-type $r.jobset string $"($what).jobset"
    of-type $r.eval int $"($what).eval"
    of-type $r.timestamp int $"($what).timestamp"
    of-type $r.flake string $"($what).flake"
    list-of $r.builds $"($what).builds"
    for b in ($r.builds | enumerate) {
      $b.item | validate-build $"($what).builds.($b.index)"
    }
  }
  $rows
}

# Run the query against the database `db` (a libpq connection string).
export def read [db: string, sources: record]: nothing -> list<record> {
  let projects = $sources | projects-param | to json --raw
  let r = (
    $QUERY | ^psql --no-psqlrc --quiet --tuples-only --no-align --single-transaction
      --set ON_ERROR_STOP=1 --set $"projects=($projects)" --dbname $db
    | complete
  )
  if $r.exit_code != 0 {
    error make {msg: $"reading the Hydra database failed: exit ($r.exit_code): ($r.stderr)"}
  }
  let rows = try { $r.stdout | from json } catch {|e|
    error make {msg: $"the Hydra query printed no JSON: ($e.msg): ($r.stdout)"}
  }
  $rows | validate-rows
}

# Commit of an evaluation's immutable flake reference.
@example "git" {
  "git+https://github.com/o/r?rev=0123456789abcdef0123456789abcdef01234567&submodules=1" | flake-rev
} --result "0123456789abcdef0123456789abcdef01234567"
@example "github" {
  "github:o/r/0123456789abcdef0123456789abcdef01234567?narHash=x" | flake-rev
} --result "0123456789abcdef0123456789abcdef01234567"
export def flake-rev []: string -> string {
  let flake = $in
  let rev = if ($flake starts-with "github:") {
    $flake | parse --regex '^github:[^/]+/[^/]+/(?<rev>[^?/]+)' | get -o 0.rev
  } else {
    try { $flake | url parse | get params | where key == rev | get -o 0.value } catch { null }
  }
  if $rev == null or not ($rev =~ $"^($COMMIT_HASH)$") {
    error make {msg: $"evaluation flake reference without a commit: ($flake)"}
  }
  $rev
}
