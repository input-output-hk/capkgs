# Load and validate the hand-written configuration (projects.json). Every
# field is required; unknown fields are rejected so typos fail loudly.

use json.nu
use shape.nu *
use naming.nu hydra-name

const CONFIG_KEYS = [schema hydra store bucket region keep sources]
const SOURCE_KEYS = [versions jobs]

const URL = '^https?://[^/\s]+'
# Package names become attribute names and the start of entry names, so they
# need no sanitising.
const PACKAGE = '^[A-Za-z_][A-Za-z0-9_-]*$'

# The message prefix naming a config field by its path.
def at [path: string]: nothing -> string {
  $"invalid config: ($path)"
}

def validate-source [key: string]: any -> nothing {
  let s = $in
  let path = $"sources.($key)"
  string-matching $key $"^($SOURCE_KEY)$" (at "source key") "<owner>/<repo>"
  # The key is a path under catalog/.
  if ($key | split row "/" | any {|segment| $segment in ["." ".."] }) {
    fail (at "source key must not have . or .. segments") $key
  }
  exact-keys $s $SOURCE_KEYS (at $path)
  string-matching $s.versions '^\^.*\$$' (at $"($path).versions") "an anchored regex ^…$"
  try {
    "" =~ $s.versions | ignore
  } catch {|e|
    fail (at $"($path).versions must be a valid regex: ($e.msg)") $s.versions
  }
  record-of $s.jobs (at $"($path).jobs") --non-empty
  for j in ($s.jobs | transpose job package) {
    string-matching $j.package $PACKAGE (at $"($path).jobs.($j.job)") "a package name"
  }
}

# Validate a parsed configuration record, returning it unchanged.
@example "minimal" {
  {
    schema: 3, hydra: "https://ci.example", store: "https://cache.example",
    bucket: "b1", region: auto, keep: 10,
    sources: {"o/r": {versions: '^\d+-\d+$', jobs: {"x86_64-linux.a": a}}}
  } | validate | get keep
} --result 10
export def validate []: any -> record {
  let c = $in
  exact-keys $c $CONFIG_KEYS (at "config")
  if $c.schema != 3 { fail (at "schema must be 3") $c.schema }
  string-matching $c.hydra $URL (at "hydra") "an http(s) URL"
  string-matching $c.store $URL (at "store") "an http(s) URL"
  string-matching $c.bucket '^[a-z0-9][a-z0-9.-]+$' (at "bucket") "an S3 bucket name"
  string-matching $c.region '^[a-z0-9-]+$' (at "region") "an S3 region"
  of-type $c.keep int (at "keep")
  if $c.keep < 1 { fail (at "keep must be positive") $c.keep }
  record-of $c.sources (at "sources") --non-empty
  for key in ($c.sources | columns) {
    $c.sources | get $key | validate-source $key
  }
  let clashes = $c.sources | columns | group-by { hydra-name } | values | where ($it | length) > 1
  if ($clashes | is-not-empty) {
    fail (at "sources must name distinct Hydra projects") $clashes
  }
  $c
}

# Read and validate a configuration file.
export def load [path: path]: nothing -> record {
  json read $path | validate
}
