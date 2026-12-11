# Target expansion and selection (pure).

use naming.nu entry-name

# The Targets of retained versions of one source: one per successful build
# of a configured job.
export def of-versions [jobs: record]: list<record> -> list<record> {
  $in | each --flatten {|v|
    $v.builds | each {|b|
      let package = $jobs | get $b.job
      {
        source: $v.source
        version: $v.name
        rev: $v.rev
        system: $b.system
        job: $b.job
        build: $b.id
        out: $b.out
        flake: $v.flake
        name: ($package | entry-name $v.name)
        alias: $package
      }
    }
  }
}

# Names must be unique per source and system, and no alias may equal a name.
export def check-collisions []: list<record> -> nothing {
  for g in ($in | group-by --to-table source system) {
    let dupes = $g.items | group-by name | items {|name, ts| {name: $name, count: ($ts | length)} } | where count > 1
    if ($dupes | is-not-empty) {
      error make {msg: $"($g.source) ($g.system): duplicate names ($dupes.name | str join ', ')"}
    }
    let clashes = $g.items.alias | uniq | where $it in $g.items.name
    if ($clashes | is-not-empty) {
      error make {msg: $"($g.source) ($g.system): aliases equal to entry names ($clashes | str join ', ')"}
    }
  }
}
