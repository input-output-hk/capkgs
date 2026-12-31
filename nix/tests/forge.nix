{
  runCommand,
  git,
  busybox,
  stdenv,
}:
runCommand "capkgs-fixture-forge"
  {
    nativeBuildInputs = [ git ];
  }
  ''
    set -euo pipefail
    export HOME=$TMPDIR
    export GIT_AUTHOR_DATE=2025-01-01T00:00:00Z GIT_COMMITTER_DATE=2025-01-01T00:00:00Z
    export GIT_AUTHOR_NAME=fixture GIT_AUTHOR_EMAIL=fixture@forge
    export GIT_COMMITTER_NAME=fixture GIT_COMMITTER_EMAIL=fixture@forge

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

    mkdir -p $out
    commit 1.0.1
    git tag -a v1.0.1 -m v1.0.1
    git rev-parse HEAD > $out/tag-rev
    commit main
    git clone -q --bare --no-local "$work" $out/IntersectMBO/fixture
    git -C $out/IntersectMBO/fixture update-server-info

    mkdir -p $out/api/repos/IntersectMBO/fixture/tarball $out/api/IntersectMBO/fixture/archive
    rev=$(git rev-parse main)
    echo "$rev" > $out/pin-rev
    git archive --prefix=source/ --format=tar.gz "$rev" > "$out/api/repos/IntersectMBO/fixture/tarball/$rev"
    cp "$out/api/repos/IntersectMBO/fixture/tarball/$rev" "$out/api/IntersectMBO/fixture/archive/$rev.tar.gz"
  ''
