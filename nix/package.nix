{
  lib,
  rustPlatform,
  makeWrapper,
  nixVersions,
  rustfmt,
  clippy,
}:
let
  nix = nixVersions."nix_${lib.replaceStrings [ "." ] [ "_" ] (import ./lib.nix).minimumNixVersion}";
in
rustPlatform.buildRustPackage {
  pname = "capkgs";
  version = (lib.importTOML ../Cargo.toml).package.version;
  src = lib.fileset.toSource {
    root = ../.;
    fileset = lib.fileset.unions [
      ../Cargo.toml
      ../Cargo.lock
      ../src
      ../tests
      ./lib.nix
      ./consumer.nix
    ];
  };
  cargoLock.lockFile = ../Cargo.lock;
  nativeBuildInputs = [ makeWrapper ];
  nativeCheckInputs = [
    rustfmt
    clippy
    nix
  ];
  preCheck = ''
    cargo fmt --check
    cargo clippy --offline --release -- -D warnings
  '';
  postInstall = ''
    wrapProgram $out/bin/capkgs --prefix PATH : ${
      lib.makeBinPath [
        nix
      ]
    }
  '';
  passthru = { inherit nix; };
  meta.mainProgram = "capkgs";
}
