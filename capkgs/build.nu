# Converting one target: realise Hydra's output, read its metadata,
# content-address it into the bucket and verify it against the public store.

use catalog.nu
use s3.nu

const EXPERIMENTAL = "nix-command flakes fetch-closure"

# Metadata read from the package. Raw `derivation`s have no pname or meta:
# pname then comes from the name, and meta is empty. `outputsToInstall`
# names outputs the published package doesn't have (it only has `out`).
const APPLY = "d: {
  pname = d.pname or (builtins.parseDrvName d.name).name;
  meta = builtins.removeAttrs (d.meta or {}) [\"position\" \"outputsToInstall\"];
  exeName = d.exeName or null;
}"

const STDERR_LINES = 40

# Wall-clock limits per step keep one target from holding up the run; a step
# ignoring SIGTERM is killed KILL_GRACE later.
const KILL_GRACE = 60sec
export const LIMITS = {realise: 60min, meta: 30min, ca: 60min, verify: 30min}

# `timeout --verbose` announces each signal it sends; that line, not an exit
# code, tells an expired limit apart (a KILL reaches timeout itself too).
const TIMED_OUT = "timeout: sending signal"

def seconds []: duration -> string {
  $in / 1sec | into int | into string
}

# Run a command for one step under that step's wall-clock limit.
def --wrapped run-step [step: string, ...cmd: string]: nothing -> record {
  let limit = $LIMITS | get $step | seconds
  ^timeout --verbose $"--kill-after=($KILL_GRACE | seconds)" $limit ...$cmd | complete
}

const NIX_ARGS = [--extra-experimental-features $EXPERIMENTAL]

# The arguments of `nix` that verify store paths, with their closures, against
# the public `store` trusting no key and no other substituter: a content-
# addressed path checks out by its name alone.
export def verify-args [store: string]: nothing -> list<string> {
  [...$NIX_ARGS store verify --recursive --store $store --option trusted-public-keys "" --option substituters ""]
}

def failed [step: string, reason: string]: nothing -> record {
  {failure: {step: $step, reason: $reason}}
}

# The failure of a step run by `run-step`.
@example "expired" {
  {exit_code: 124, stderr: "timeout: sending signal TERM to command 'nix'"} | step-failed ca | get failure.reason
} --result "timed out after 1hr"
export def step-failed [step: string]: record<exit_code: int, stderr: string> -> record {
  let r = $in
  let reason = if ($r.stderr | lines | any {|l| $l starts-with $TIMED_OUT }) {
    $"timed out after ($LIMITS | get $step)"
  } else {
    $"exit ($r.exit_code): ($r.stderr | lines | last $STDERR_LINES | str join "\n")"
  }
  failed $step $reason
}

# Nix version that produces content-addressed paths.
export def nix-version []: nothing -> string {
  let r = ^nix --version | complete
  if $r.exit_code != 0 { error make {msg: $"nix --version failed: ($r.stderr)"} }
  let v = $r.stdout | str trim | parse "nix (Nix) {v}" | get -o 0.v
  if $v == null { error make {msg: $"unexpected nix --version output: ($r.stdout)"} }
  $v
}

# The installable of a target's Hydra job in its evaluation's flake.
@example "job" {
  {flake: "git+https://h/o/r?rev=abc", job: "x86_64-linux.a"} | installable
} --result "git+https://h/o/r?rev=abc#hydraJobs.x86_64-linux.a"
export def installable []: record<flake: string, job: string> -> string {
  $"($in.flake)#hydraJobs.($in.job)"
}

# Convert one target. Returns {entry: Entry} or {failure: {step reason}}.
export def convert [
  t: record<out: string, flake: string, job: string, rev: string, version: string, build: int>
  ctx: record<
    upload: record<bucket: string, endpoint: string, region: string>,
    store: string,  # public URL serving the bucket
    nix: string
  >
]: nothing -> record {
  # Outputs of remote builders may only be in the binary cache.
  let realise = run-step realise nix-store --realise $t.out
  if $realise.exit_code != 0 { return ($realise | step-failed realise) }
  let kind = $t.out | path type
  if $kind != "dir" { return (failed realise $"($t.out) is a ($kind), not a directory") }

  let meta = run-step meta nix ...$NIX_ARGS eval --json ($t | installable) --apply $APPLY
  if $meta.exit_code != 0 { return ($meta | step-failed meta) }
  let info = $meta.stdout | from json

  let ca = run-step ca nix ...$NIX_ARGS store make-content-addressed --json --to ($ctx.upload | s3 upload-url) $t.out
  if $ca.exit_code != 0 {
    return ($ca | update stderr { s3 scrub $ctx.upload } | step-failed ca)
  }
  let path = $ca.stdout | from json | get rewrites | get -o $t.out
  if $path == null {
    return (failed ca $"make-content-addressed printed no rewrite for ($t.out): ($ca.stdout | str trim)")
  }

  let verify = run-step verify nix ...(verify-args $ctx.store) $path
  if $verify.exit_code != 0 { return ($verify | step-failed verify) }

  {entry: (catalog entry $t $path $info $ctx.nix)}
}
