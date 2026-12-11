# Static content of the fixture forge, laid out like github.com:
#   <phase>/fixture/tools/              the fixture source, bare repo, dumb HTTP
#   capkgs/<variant>/                   this repository with one projects.json
#   revs.json                           commit of every tag and branch per phase
# phase1 and phase2 are two points in the fixture's history.
{
  lib,
  runCommand,
  writeText,
  git,
  jq,
  busybox,
  stdenv,
  # name -> projects.json content
  configs,
}:
runCommand "capkgs-fixture-forge"
  {
    nativeBuildInputs = [
      git
      jq
    ];
  }
  ''
    set -euo pipefail
    export HOME=$TMPDIR
    export GIT_AUTHOR_NAME=fixture GIT_AUTHOR_EMAIL=fixture@forge
    export GIT_COMMITTER_NAME=fixture GIT_COMMITTER_EMAIL=fixture@forge

    bare() { # work dest
      git clone -q --bare --no-local "$1" "$2"
      git -C "$2" update-server-info
    }

    work=$TMPDIR/work
    git init -q -b main "$work"
    cd "$work"
    cp ${./fixture/flake.nix} flake.nix
    printf %s ${busybox} > busybox
    printf %s ${stdenv.hostPlatform.system} > system

    commit() { # version
      printf %s "$1" > version
      git add -A
      git commit -q -m "$1"
    }

    commit 1.0.0 && git tag -a v1.0.0 -m v1.0.0
    commit 1.0.1 && git tag -a v1.0.1 -m v1.0.1
    # Two tags on one commit; v1.0.3 is lightweight.
    commit 1.0.2 && git tag -a v1.0.2 -m v1.0.2 && git tag v1.0.3
    commit main-1
    bare "$work" $out/phase1/fixture/tools

    commit 1.0.4 && git tag -a v1.0.4 -m v1.0.4
    commit main-2
    bare "$work" $out/phase2/fixture/tools

    {
      for p in phase1 phase2; do
        for t in v1.0.0 v1.0.1 v1.0.2 v1.0.3 v1.0.4 main; do
          if rev=$(git -C "$out/$p/fixture/tools" rev-parse -q --verify "$t^{commit}"); then
            jq -nc --arg p "$p" --arg t "$t" --arg r "$rev" '{phase: $p, version: $t, rev: $r}'
          fi
        done
      done
    } | jq -s . > $out/revs.json

    ${lib.concatMapAttrsStringSep "\n" (name: config: ''
      repo=$TMPDIR/capkgs-${name}
      git init -q -b main "$repo"
      cp ${writeText "projects.json" (builtins.toJSON config)} "$repo/projects.json"
      git -C "$repo" add -A
      git -C "$repo" commit -q -m ${name}
      bare "$repo" $out/capkgs/${name}
    '') configs}
  ''
