{
  lib,
  stdenvNoCC,
  makeWrapper,
  nushell,
  nixVersions,
  git,
  coreutils,
  curl,
  postgresql,
}:
let
  # The Nix version here determines the content-addressed paths produced,
  # so it is the one consumers need at least.
  nix = nixVersions."nix_${lib.replaceStrings [ "." ] [ "_" ] (import ./lib.nix).minimumNixVersion}";
in
stdenvNoCC.mkDerivation {
  pname = "capkgs";
  version = "3";

  src = lib.fileset.toSource {
    root = ../.;
    fileset = lib.fileset.unions [
      ../capkgs
      ../bin
    ];
  };

  nativeBuildInputs = [ makeWrapper ];

  installPhase = ''
    mkdir -p $out/libexec $out/bin
    cp -r capkgs bin $out/libexec/
    substituteInPlace $out/libexec/bin/capkgs \
      --replace-fail '#!/usr/bin/env nu' '#!${lib.getExe nushell}'
    chmod +x $out/libexec/bin/capkgs
    makeWrapper $out/libexec/bin/capkgs $out/bin/capkgs \
      --prefix PATH : ${
        lib.makeBinPath [
          nix
          git
          # `timeout` bounds each conversion step.
          coreutils
          # S3 requests for catalog files.
          curl
          # psql reads the Hydra database.
          postgresql
        ]
      }
  '';

  passthru = { inherit nix; };

  meta.mainProgram = "capkgs";
}
