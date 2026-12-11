# Versions: jobsets of a source's Hydra project matching its `versions`
# pattern, named after their tag when one is at the evaluated commit.

use naming.nu *
use hydra.nu flake-rev

# Tags of `git ls-remote --tags` output with the commit each one points at:
# an annotated tag's peeled `^{}` line wins over the tag object.
@example "peeled" {
  "a1\trefs/tags/v1\nc1\trefs/tags/v1^{}\nc2\trefs/tags/v2\n" | parse-tags
} --result [[tag rev]; [v1 c1] [v2 c2]]
export def parse-tags []: string -> list<record<tag: string, rev: string>> {
  let lines = $in | lines | where $it != ""
  let pattern = '^(?<rev>[0-9a-f]+)\trefs/tags/(?<ref>.+)$'
  for line in $lines {
    if not ($line =~ $pattern) { error make {msg: $"unexpected git ls-remote line: ($line)"} }
  }
  let refs = $lines | parse --regex $pattern
  let peeled = $refs | where ref ends-with "^{}" | each {|r| [($r.ref | str replace --regex '\^\{\}$' '') $r.rev] } | into record
  $refs | where ref not-ends-with "^{}" | each {|r| {tag: $r.ref, rev: ($peeled | get -o $r.ref | default $r.rev)} }
}

# Tags of a GitHub repository, read anonymously.
export def tags [source: string]: nothing -> list<record<tag: string, rev: string>> {
  let r = ^git ls-remote --tags $"https://github.com/($source)" | complete
  if $r.exit_code != 0 {
    error make {msg: $"git ls-remote of ($source) failed: exit ($r.exit_code): ($r.stderr)"}
  }
  $r.stdout | parse-tags
}

# Name of the version a jobset evaluated at `rev` stands for: the tag the
# bridge named the jobset after, else the jobset's own name (a branch).
@example "tag" { [[tag rev]; ["1.0" c1]] | version-name "1-0" c1 } --result "1.0"
@example "branch" { [[tag rev]; ["1.0" c1]] | version-name "main" c1 } --result "main"
export def version-name [jobset: string, rev: string]: list<record<tag: string, rev: string>> -> string {
  let named = $in | where {|t| $t.rev == $rev and ($t.tag | hydra-name) == $jobset } | get tag
  match ($named | length) {
    0 => $jobset
    1 => ($named | first)
    _ => { error make {msg: $"jobset ($jobset) at ($rev) matches several tags: ($named | str join ', ')"} }
  }
}

# The versions of one source among the Hydra rows of its project.
# `tags` is called only when the source has versions.
export def of-source [
  key: string
  source: record<versions: string>
  tags: closure  # nothing -> list<record<tag, rev>>
]: list<record> -> list<record> {
  let rows = $in | where {|r| $r.project == ($key | hydra-name) and $r.jobset =~ $source.versions }
  if ($rows | is-empty) { return [] }
  let known = do $tags
  # A loop, not `each`: nushell 0.116 loses messages raised inside closures.
  mut versions = []
  for r in $rows {
    let rev = $r.flake | flake-rev
    $versions ++= [{
      source: $key
      name: ($known | version-name $r.jobset $rev)
      jobset: $r.jobset
      rev: $rev
      timestamp: $r.timestamp
      flake: $r.flake
      builds: $r.builds
    }]
  }
  $versions
}

# The `keep` newest versions; names break ties so the order is total.
export def retained [keep: int]: list<record<timestamp: int, name: string>> -> list<record> {
  $in | sort-by timestamp name | reverse | first $keep
}
