# The catalog: one file per source, each
# {<system>: {entries: {<name>: Entry}, latest: {<alias>: <name>}}}.

use json.nu
use shape.nu *
use naming.nu entry-name

const ENTRY_KEYS = [path rev version job build pname meta nix]

# The entry of a target published at the content-addressed `path`. `info` is
# what the meta eval read from the package; `exeName` is kept only when set.
export def entry [
  t: record<rev: string, version: string, job: string, build: int>
  path: string
  info: record<pname: string, meta: record, exeName: oneof<string, nothing>>
  nix: string  # version of the Nix that produced `path`
]: nothing -> record {
  let e = {
    path: $path
    rev: $t.rev
    version: $t.version
    job: $t.job
    build: $t.build
    pname: $info.pname
    meta: $info.meta
    nix: $nix
  }
  if $info.exeName == null { $e } else { $e | insert exeName $info.exeName }
}

def validate-entry [what: string]: any -> nothing {
  let e = $in
  exact-keys $e $ENTRY_KEYS $what --optional [exeName]
  store-path $e.path $"($what).path"
  commit-hash $e.rev $"($what).rev"
  for k in [version job pname nix] { of-type ($e | get $k) string $"($what).($k)" }
  of-type $e.build int $"($what).build"
  record-of $e.meta $"($what).meta"
  if "exeName" in $e { of-type $e.exeName string $"($what).exeName" }
}

# Check the shape of one source's catalog, returning it.
export def validate-source [what: string]: any -> record {
  let content = $in
  record-of $content $what
  for s in ($content | transpose system catalog) {
    let at = $"($what) ($s.system)"
    exact-keys $s.catalog [entries latest] $at
    record-of $s.catalog.entries $"($at).entries"
    record-of $s.catalog.latest $"($at).latest"
    for e in ($s.catalog.entries | transpose name entry) {
      $e.entry | validate-entry $"($at) entry ($e.name)"
    }
    for l in ($s.catalog.latest | transpose alias name) {
      if $l.name not-in $s.catalog.entries {
        fail $"($at).latest.($l.alias) must name an entry" $l.name
      }
    }
  }
  $content
}

# Bucket key of a source's catalog; the public store serves it at the same path.
@example "key" { "o/r" | bucket-key } --result "capkgs/catalog/o/r.json"
export def bucket-key []: string -> string {
  $"capkgs/catalog/($in).json"
}

# Whether this source catalog holds the target's exact build (same rev).
export def has [t: record<system: string, name: string, rev: string>]: record -> bool {
  let e = $in | get -o $t.system | get -o entries | get -o $t.name
  $e != null and $e.rev == $t.rev
}

# Record a target's entry in its source's catalog.
export def put [t: record<system: string, name: string>, entry: record]: record -> record {
  let catalog = $in
  let system = $catalog | get -o $t.system | default {entries: {}, latest: {}}
  $catalog | upsert $t.system ($system | upsert entries ($system.entries | upsert $t.name $entry))
}

# Keep the entries of retained versions under the name the config gives them
# now, and point every alias at its newest entry. An entry stays when its
# version moved to a new rev, until a conversion at that rev replaces it.
export def prune [
  versions: list<record<name: string, timestamp: int>>  # retained versions of the source
  jobs: record  # the source's job → package mapping
]: record -> record {
  let timestamps = $versions | each {|v| [$v.name $v.timestamp] } | into record
  $in | items {|system, catalog|
    let kept = $catalog.entries | transpose name entry | where {|e|
      let package = $jobs | get -o $e.entry.job
      $e.entry.version in $timestamps and $package != null and $e.name == ($package | entry-name $e.entry.version)
    } | each {|e|
      $e | insert alias ($jobs | get $e.entry.job) | insert timestamp ($timestamps | get $e.entry.version)
    }
    let latest = $kept | group-by alias | items {|alias, of_alias|
      [$alias ($of_alias | sort-by timestamp {|e| $e.entry.version } | last | get name)]
    } | into record
    {system: $system, entries: ($kept | each {|e| [$e.name $e.entry] } | into record), latest: $latest}
  } | where {|c| $c.entries | is-not-empty } | each {|c| [$c.system ($c | reject system)] } | into record
}

# Store paths of every entry in one source's catalog.
@example "paths" {
  {x: {entries: {a: {path: p1}, b: {path: p2}}, latest: {}}, y: {entries: {}, latest: {}}} | entry-paths
} --result [p1 p2]
export def entry-paths []: record -> list<string> {
  $in | values | each {|s| $s.entries | values | get path } | flatten
}

# The "<owner>/<repo>" key of a catalog file path.
def key-of []: string -> string {
  let file = $in
  $"($file | path dirname | path basename)/($file | path parse | get stem)"
}

def source-files [dir: path]: nothing -> list<string> {
  ls $dir | where type == dir | each {|owner|
    ls $owner.name | where type == file and name ends-with ".json" | get name
  } | flatten
}

# Read every source file under `dir`, keyed by "<owner>/<repo>".
export def read-dir [dir: path]: nothing -> record {
  if ($dir | path type) != "dir" {
    error make {msg: $"catalog directory ($dir) does not exist"}
  }
  mut catalog = {}
  for file in (source-files $dir) {
    $catalog = $catalog | insert ($file | key-of) (json read $file | validate-source $file)
  }
  $catalog
}

# Write one file per source and delete files of sources not present.
# Files are matched by key, not path, so a relative `dir` works.
export def write-dir [dir: path]: record -> nothing {
  let catalog = $in
  for s in ($catalog | transpose key content) {
    $s.content | json write ($dir | path join $"($s.key).json")
  }
  for file in (source-files $dir) {
    if ($file | key-of) not-in $catalog { rm $file }
  }
  for owner in (ls $dir | where type == dir) {
    if (ls $owner.name | is-empty) { rm $owner.name }
  }
}
