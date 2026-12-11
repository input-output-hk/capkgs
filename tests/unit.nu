#!/usr/bin/env nu
# Unit tests for the pure parts of capkgs. Exits non-zero on any failure.

use std/assert
use ../capkgs *

const CAPKGS = path self ../capkgs
const MODULES = [projects naming hydra versions targets catalog s3 build json shape]

def valid-config []: nothing -> record {
  {
    schema: 3
    hydra: "https://ci.example"
    store: "https://store.example"
    bucket: "bucket"
    region: "auto"
    keep: 2
    sources: {
      "o/r": {
        versions: '^\d+-\d+-\d+$'
        jobs: {"x86_64-linux.a": a, "x86_64-linux.b": b}
      }
    }
  }
}

# The message of the error `body` raises; fails when it raises none.
def error-of [body: closure]: nothing -> string {
  let msg = try { do $body; null } catch {|e| $e.msg }
  if $msg == null { error make {msg: "expected an error, got none"} }
  $msg
}

def config-error [mutate: closure]: nothing -> string {
  error-of { do $mutate (valid-config) | projects validate }
}

def with-source [field: string, value: any]: record -> record {
  let c = $in
  $c | update sources {"o/r": ($c.sources | get "o/r" | upsert $field $value)}
}

const REV = "0123456789abcdef0123456789abcdef01234567"
const REV2 = "1123456789abcdef0123456789abcdef01234567"
const OUT = "/nix/store/0123456789abcdfghijklmnpqrsvwxyz-a-1.0"
const CA = "/nix/store/1123456789abcdfghijklmnpqrsvwxyz-a-1.0"

def flake [rev: string]: nothing -> string {
  $"git+https://github.com/o/r?rev=($rev)&submodules=1"
}

def build [id: int, job: string]: nothing -> record {
  {id: $id, job: $job, system: x86_64-linux, out: $OUT}
}

def row [jobset: string, rev: string, timestamp: int, builds: list]: nothing -> record {
  {project: o-r, jobset: $jobset, eval: 1, timestamp: $timestamp, flake: (flake $rev), builds: $builds}
}

def version [name: string, timestamp: int, builds: list = []]: nothing -> record {
  {source: "o/r", name: $name, jobset: $name, rev: $REV, timestamp: $timestamp, flake: (flake $REV), builds: $builds}
}

def target [package: string, version: string, rev: string = $REV]: nothing -> record {
  [(version $version 1 [(build 7 $"x86_64-linux.($package)")] | update rev $rev)]
  | targets of-versions {$"x86_64-linux.($package)": $package}
  | first
}

def entry [t: record]: nothing -> record {
  catalog entry $t $CA {pname: a, meta: {}, exeName: null} "9.9.9"
}

def tests []: nothing -> list<record> { [
  {
    name: "config: valid config passes"
    body: {|| assert equal (valid-config | projects validate) (valid-config) }
  }
  {
    name: "config: missing and unknown fields"
    body: {||
      assert str contains (config-error {|c| $c | reject keep }) "missing keep"
      assert str contains (config-error {|c| $c | insert extra 1 }) "unknown keys extra"
      assert str contains (config-error {|c| $c | with-source extra 1 }) "sources.o/r has unknown keys extra"
    }
  }
  {
    name: "config: the v2 layout is refused"
    body: {|| assert str contains (config-error {|c| $c | update schema 2 }) "schema must be 3" }
  }
  {
    name: "config: keep bounds"
    body: {||
      assert str contains (config-error {|c| $c | update keep 0 }) "keep must be"
      valid-config | update keep 1000 | projects validate | ignore
    }
  }
  {
    name: "config: source key shape and segments"
    body: {||
      let msg = config-error {|c| $c | update sources {bad: ($c.sources | get "o/r")} }
      assert str contains $msg "<owner>/<repo>"
      for key in ["../evil" "o/.." "./r"] {
        let msg = config-error {|c| $c | update sources {$key: ($c.sources | get "o/r")} }
        assert str contains $msg "must not have . or .. segments"
      }
      let c = valid-config
      $c | update sources {"o/.r..x": ($c.sources | get "o/r")} | projects validate | ignore
    }
  }
  {
    name: "config: sources naming one Hydra project fail"
    body: {||
      let msg = config-error {|c| $c | update sources {"o/r.s": ($c.sources | get "o/r"), "o/r-s": ($c.sources | get "o/r")} }
      assert str contains $msg "sources must name distinct Hydra projects"
    }
  }
  {
    name: "config: fields of the wrong type are named"
    body: {||
      assert str contains (config-error {|c| $c | update hydra 5 }) "hydra must be an http(s) URL, got: 5"
      assert str contains (config-error {|c| $c | update store [] }) "store must be an http(s) URL"
      assert str contains (config-error {|c| $c | update bucket null }) "bucket must be an S3 bucket name"
      assert str contains (config-error {|c| $c | with-source jobs [] }) "sources.o/r.jobs must be a non-empty record"
      assert str contains (config-error {|c| $c | with-source jobs {} }) "sources.o/r.jobs must be a non-empty record"
    }
  }
  {
    name: "config: version patterns are anchored and compile"
    body: {||
      assert str contains (config-error {|c| $c | with-source versions 'main' }) "versions must be an anchored regex"
      assert str contains (config-error {|c| $c | with-source versions '^($' }) "versions must be a valid regex"
    }
  }
  {
    name: "config: package names are attribute names"
    body: {||
      for bad in ["a.b" "1a" "" "a:exe:a"] {
        let msg = config-error {|c| $c | with-source jobs {"x86_64-linux.a": $bad} }
        assert str contains $msg "sources.o/r.jobs.x86_64-linux.a must be a package name"
      }
    }
  }
  {
    name: "naming: Hydra names and entry names"
    body: {||
      assert equal ("o.x/r.y" | naming hydra-name) "o-x-r-y"
      assert equal ("a" | naming entry-name "v1.0+b") "a-v1-0-b"
    }
  }
  {
    name: "hydra: rows are shape-checked, naming the column"
    body: {||
      let ok = [(row v1-0-0 $REV 1 [(build 1 x86_64-linux.a)])]
      assert equal ($ok | hydra validate-rows) $ok
      assert str contains (error-of { {} | hydra validate-rows }) "Hydra rows must be a list"
      assert str contains (error-of { [($ok.0 | reject flake)] | hydra validate-rows }) "Hydra row 0 is missing flake"
      assert str contains (error-of { [($ok.0 | update flake null)] | hydra validate-rows }) "Hydra row 0.flake must be a string"
      assert str contains (error-of { [($ok.0 | update timestamp "1")] | hydra validate-rows }) "Hydra row 0.timestamp must be a int"
      let extra = error-of { [($ok.0 | update builds [($ok.0.builds.0 | insert drv x)])] | hydra validate-rows }
      assert str contains $extra "Hydra row 0.builds.0 has unknown keys drv"
    }
  }
  {
    name: "hydra: output paths must be full store paths"
    body: {||
      for out in [($OUT | str replace "/nix/store/" "") $"($OUT)/bin/a" "/gnu/store/0123456789abcdfghijklmnpqrsvwxyz-a"] {
        let msg = error-of { [(row x $REV 1 [(build 1 j | update out $out)])] | hydra validate-rows }
        assert str contains $msg "Hydra row 0.builds.0.out must be a store path"
      }
    }
  }
  {
    name: "hydra: evaluation flake references name their commit"
    body: {||
      assert equal (flake $REV | hydra flake-rev) $REV
      assert str contains (error-of { "git+https://github.com/o/r?ref=main" | hydra flake-rev }) "without a commit"
      assert str contains (error-of { "github:o/r/main" | hydra flake-rev }) "without a commit"
      assert str contains (error-of { "path:/x" | hydra flake-rev }) "without a commit"
    }
  }
  {
    name: "versions: tags are peeled, garbage fails"
    body: {||
      let tags = $"a1\trefs/tags/v1\n($REV)\trefs/tags/v1^{}\n($REV2)\trefs/tags/v2\n" | versions parse-tags
      assert equal $tags [[tag rev]; [v1 $REV] [v2 $REV2]]
      assert str contains (error-of { "nonsense" | versions parse-tags }) "unexpected git ls-remote line"
    }
  }
  {
    name: "versions: jobsets are named after their tag at the evaluated commit"
    body: {||
      let tags = [[tag rev]; ["1.0.0" $REV] ["1.0.1" $REV] ["2.0" $REV2] ["2-0" $REV2]]
      # two tags on one rev resolve to their own names
      assert equal ($tags | versions version-name "1-0-0" $REV) "1.0.0"
      assert equal ($tags | versions version-name "1-0-1" $REV) "1.0.1"
      # a tag that moved away from the evaluated commit, and a branch
      assert equal ($tags | versions version-name "1-0-0" $REV2) "1-0-0"
      assert equal ($tags | versions version-name "main" $REV) "main"
      assert str contains (error-of { $tags | versions version-name "2-0" $REV2 }) "matches several tags: 2.0, 2-0"
    }
  }
  {
    name: "versions: rows of the source's project matching its pattern"
    body: {||
      let rows = [
        (row "1-0-0" $REV 100 [])
        (row "main" $REV2 300 [])
        (row "1-0-1" $REV2 200 [])
        (row "1-0-0" $REV 100 [] | update project other)
      ]
      let source = {versions: '^\d+-\d+-\d+$', jobs: {}}
      let vs = $rows | versions of-source "o/r" $source { [[tag rev]; ["1.0.0" $REV]] }
      assert equal ($vs | select name jobset rev timestamp) [
        [name jobset rev timestamp];
        ["1.0.0" "1-0-0" $REV 100]
        ["1-0-1" "1-0-1" $REV2 200]
      ]
      # no tags are read for a source without versions
      assert equal ($rows | versions of-source "o/r" ($source | update versions '^x$') { error make {msg: "read"} }) []
    }
  }
  {
    name: "versions: retention keeps the newest, names break ties"
    body: {||
      let vs = [
        (version a 1)
        (version c 3)
        (version b 3)
      ]
      assert equal ($vs | versions retained 2 | get name) [c b]
    }
  }
  {
    name: "targets: one per successful build of a configured job"
    body: {||
      let v = version "1.0" 1 [(build 7 x86_64-linux.a) (build 8 aarch64-linux.a | update system aarch64-linux)]
      let ts = [$v] | targets of-versions {"x86_64-linux.a": a, "aarch64-linux.a": a}
      assert equal ($ts | select system name alias build job) [
        [system name alias build job];
        [x86_64-linux a-1-0 a 7 x86_64-linux.a]
        [aarch64-linux a-1-0 a 8 aarch64-linux.a]
      ]
      assert equal $ts.0.flake (flake $REV)
      assert equal $ts.0.out $OUT
    }
  }
  {
    name: "targets: collisions fail"
    body: {||
      let dupe = error-of { [(target a "1.0") (target a "1-0")] | targets check-collisions }
      assert str contains $dupe "o/r x86_64-linux: duplicate names a-1-0"
      let clash = error-of { [(target a v) (target a-v w)] | targets check-collisions }
      assert str contains $clash "o/r x86_64-linux: aliases equal to entry names a-v"
    }
  }
  {
    name: "catalog: put, has and prune"
    body: {||
      let t1 = target a v1
      let t2 = target a v2
      let cat = {} | catalog put $t1 (entry $t1) | catalog put $t2 (entry $t2)
      assert ($cat | catalog has $t1)
      assert not ($cat | catalog has ($t1 | update rev $REV2))
      assert not ($cat | catalog has (target a v3))
      let jobs = {"x86_64-linux.a": a}
      # v1 fell out of retention
      assert equal ($cat | catalog prune [(version v2 2)] $jobs) {
        x86_64-linux: {entries: {a-v2: (entry $t2)}, latest: {a: a-v2}}
      }
      # an entry whose version moved stays until its conversion replaces it
      let moved = $cat | catalog prune [(version v2 2 | update rev $REV2)] $jobs
      assert equal ($moved | get x86_64-linux.entries | columns) [a-v2]
      # a job no longer configured, or mapped to another package, is dropped
      assert equal ($cat | catalog prune [(version v2 2)] {"x86_64-linux.a": z}) {}
      assert equal ($cat | catalog prune [(version v2 2)] {"x86_64-linux.b": a}) {}
    }
  }
  {
    name: "catalog: latest is the newest version, names break ties"
    body: {||
      let ts = [(target a v2) (target a v3) (target a v1) (target a v0)]
      let cat = $ts | reduce --fold {} {|t, c| $c | catalog put $t (entry $t) }
      let versions = [
        (version v1 1)
        (version v3 3)
        (version v2 2)
        (version v0 3)
      ]
      let pruned = $cat | catalog prune $versions {"x86_64-linux.a": a} | get x86_64-linux
      assert equal ($pruned.entries | columns | sort) [a-v0 a-v1 a-v2 a-v3]
      assert equal $pruned.latest {a: a-v3}
    }
  }
  {
    name: "catalog: entries are shape-checked"
    body: {||
      let e = entry (target a v)
      let ok = {x: {entries: {a: ($e | insert exeName e)}, latest: {a: a}}}
      assert equal ($ok | catalog validate-source f) $ok
      assert str contains (error-of { {x: {latest: {}}} | catalog validate-source f }) "f x is missing entries"
      assert str contains (error-of { {x: {entries: {}, latest: {a: gone}}} | catalog validate-source f }) "f x.latest.a must name an entry"
      assert str contains (error-of { {x: {entries: {a: ($e | reject build)}, latest: {}}} | catalog validate-source f }) "f x entry a is missing build"
      assert str contains (error-of { {x: {entries: {a: ($e | update build "7")}, latest: {}}} | catalog validate-source f }) "f x entry a.build must be a int"
      assert str contains (error-of { {x: {entries: {a: ($e | insert attr 1)}, latest: {}}} | catalog validate-source f }) "f x entry a has unknown keys attr"
    }
  }
  {
    name: "catalog: directory round-trip, stale files removed, relative root"
    body: {||
      let dir = mktemp --directory
      let e = entry (target a v)
      let cat = {
        "o/r": {x: {entries: {a: $e}, latest: {}}}
        "p/q": {x: {entries: {}, latest: {}}}
      }
      $cat | catalog write-dir $dir
      assert equal (catalog read-dir $dir) $cat
      {"o/r": ($cat | get "o/r")} | catalog write-dir $dir
      assert equal (catalog read-dir $dir) {"o/r": ($cat | get "o/r")}
      assert not ($dir | path join p | path exists)
      cd $dir
      {"o/r": ($cat | get "o/r")} | catalog write-dir .
      assert equal (catalog read-dir .) {"o/r": ($cat | get "o/r")}
      cd /
      rm --recursive $dir
    }
  }
  {
    name: "catalog: invalid JSON names the file"
    body: {||
      let dir = mktemp --directory
      mkdir ($dir | path join o)
      "{" | save ($dir | path join o r.json)
      assert str contains (error-of { catalog read-dir $dir }) "r.json is not valid JSON"
      rm --recursive $dir
    }
  }
  {
    name: "s3: credentials need the default profile with both keys"
    body: {||
      assert str contains (error-of { "[x]\naws_access_key_id = k\n" | s3 parse-credentials }) "no [default] profile"
      let msg = error-of { "[default]\naws_access_key_id = k\n[x]\naws_secret_access_key = s\n" | s3 parse-credentials }
      assert str contains $msg "has no aws_secret_access_key"
    }
  }
  {
    name: "s3: upload URL and endpoint host are scrubbed"
    body: {||
      let upload = {bucket: b, endpoint: "https://acct.r2.example:3900", region: auto}
      assert equal ($upload | s3 upload-url) "s3://b?endpoint=https://acct.r2.example:3900&region=auto&compression=zstd"
      let text = $"copying to '($upload | s3 upload-url)': cannot connect to acct.r2.example port 3900"
      assert equal ($text | s3 scrub $upload) "copying to '<upload>': cannot connect to <endpoint> port 3900"
    }
  }
  {
    name: "build: an expired limit is a failure of that step"
    body: {||
      let term = "x\ntimeout: sending signal TERM to command 'nix'"
      assert equal ({exit_code: 124, stderr: $term} | build step-failed meta) {failure: {step: meta, reason: "timed out after 30min"}}
      # A command killed by something else is not a timeout.
      assert equal ({exit_code: -9, stderr: ""} | build step-failed ca) {failure: {step: ca, reason: "exit -9: "}}
      assert equal ({exit_code: 1, stderr: "a\nb"} | build step-failed verify) {failure: {step: verify, reason: "exit 1: a\nb"}}
    }
  }
  {
    name: "build: entries record the Hydra job and build"
    body: {||
      let t = target a v
      assert equal (entry $t) {path: $CA, rev: $REV, version: v, job: x86_64-linux.a, build: 7, pname: a, meta: {}, nix: "9.9.9"}
      assert equal (catalog entry $t $CA {pname: a, meta: {}, exeName: e} "9.9.9" | get exeName) e
    }
  }
  {
    name: "every @example gives its --result"
    body: {||
      let examples = scope commands
      | where {|c| ($c.name | split row " " | first) in $MODULES }
      | each {|c| $c.examples | each {|e| {command: $c.name, example: $e.example, result: $e.result} } }
      | flatten
      assert (($examples | length) > 15)
      for e in $examples {
        let module = $CAPKGS | path join $"($e.command | split row " " | first).nu"
        let got = ^$nu.current-exe -c $"use ($module) *; ($e.example) | to nuon" | complete
        assert equal $got.exit_code 0 $"($e.command): ($got.stderr)"
        assert equal ($got.stdout | str trim) ($e.result | to nuon) $e.command
      }
    }
  }
] }

def main []: nothing -> nothing {
  let results = tests | each {|t|
    try {
      do $t.body
      print $"ok   ($t.name)"
      {name: $t.name, ok: true}
    } catch {|e|
      print $"FAIL ($t.name)\n     ($e.msg)"
      {name: $t.name, ok: false}
    }
  }
  let failed = $results | where not ok
  print $"($results | length) tests, ($failed | length) failed"
  if ($failed | is-not-empty) { exit 1 }
}
