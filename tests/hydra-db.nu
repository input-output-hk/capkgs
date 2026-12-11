#!/usr/bin/env nu
# `hydra read` against Hydra's own schema loaded with tests/hydra-fixture.sql.

use std/assert
use ../capkgs *

def main [db: string]: nothing -> nothing {
  let sources = {
    "o/r": {versions: '^x$', jobs: {"x86_64-linux.a": a, "x86_64-linux.b": b}}
  }
  let rows = hydra read $db $sources
  # Latest evaluation per jobset of the configured project only; finished,
  # successful builds of configured jobs with their `out` output, including
  # a build another jobset made (105); none for a jobset without evaluations.
  assert equal $rows [
    {
      project: o-r
      jobset: 1-0-0
      eval: 10
      timestamp: 100
      flake: "git+https://github.com/o/r?rev=0123456789abcdef0123456789abcdef01234567&submodules=1"
      builds: [
        {id: 100, job: x86_64-linux.a, system: x86_64-linux, out: /nix/store/0123456789abcdfghijklmnpqrsvwxyz-a-1.0}
      ]
    }
    {
      project: o-r
      jobset: main
      eval: 12
      timestamp: 300
      flake: "git+https://github.com/o/r?rev=1123456789abcdef0123456789abcdef01234567&submodules=1"
      builds: [
        {id: 105, job: x86_64-linux.b, system: x86_64-linux, out: /nix/store/7123456789abcdfghijklmnpqrsvwxyz-b}
      ]
    }
  ]
  print "hydra read: ok"
}
