{
  inputs.nixpkgs.url = "github:nixos/nixpkgs/nixos-26.11";
  # Hydra whose schema and modules back the checks.
  inputs.hydra.url = "github:NixOS/hydra/747cfe9d810286510136aa8389be59baacd54ecd";

  outputs =
    { nixpkgs, hydra, ... }:
    let
      system = "x86_64-linux";
      pkgs = nixpkgs.legacyPackages.${system};
      capkgs = pkgs.callPackage ./nix/package.nix { };
      inherit (pkgs.rustc.llvmPackages) llvm;
      withHydraDb = command: ''
        initdb -D $TMPDIR/db -A trust -U postgres >/dev/null
        pg_ctl -D $TMPDIR/db -o "-k $TMPDIR -c listen_addresses=" -w start >/dev/null
        createdb -h $TMPDIR -U postgres hydra
        for sql in ${hydra}/subprojects/hydra/sql/hydra.sql tests/hydra-fixture.sql; do
          psql -q -h $TMPDIR -U postgres -d hydra -v ON_ERROR_STOP=1 -f $sql
        done
        DATABASE_URL="postgresql://capkgs@localhost/hydra?host=$TMPDIR" ${command}
        pg_ctl -D $TMPDIR/db stop
      '';
      coverage = capkgs.overrideAttrs {
        pname = "capkgs-coverage";
        dontBuild = true;
        nativeCheckInputs = [
          pkgs.postgresql
          pkgs.cargo-llvm-cov
          capkgs.nix
        ];
        LLVM_COV = "${llvm}/bin/llvm-cov";
        LLVM_PROFDATA = "${llvm}/bin/llvm-profdata";
        checkPhase = withHydraDb "cargo llvm-cov --offline --remap-path-prefix --no-report -- --include-ignored";
        installPhase = ''
          mkdir -p "$out"
          cargo llvm-cov report --ignore-filename-regex 'src/tests\.rs$' | tee "$out/summary.txt"
          cargo llvm-cov report --ignore-filename-regex 'src/tests\.rs$' --lcov --output-path "$out/lcov.info"
        '';
      };
    in
    {
      packages.${system} = {
        inherit capkgs coverage;
        default = capkgs;
      };
      nixosModules.default = ./nix/module.nix;
      checks.${system} = {
        unit = capkgs;
        hydra-db = coverage;
        vm = import ./nix/tests/vm.nix {
          inherit pkgs capkgs;
          hydraModules = hydra.nixosModules;
        };
      };
      devShells.${system}.default = pkgs.mkShell {
        inputsFrom = [ capkgs ];
        packages = with pkgs; [
          cargo-deny
          just
          nixfmt
        ];
      };
    };
}
