# Tooling, tests and the development shell, kept out of the consumer flake so
# that nothing a consumer evaluates (including `nix run`'s search through
# `packages.<system>`) can pull in nixpkgs.
{
  inputs.nixpkgs.url = "github:nixos/nixpkgs/nixos-26.11";
  # The Hydra devx-ci deploys (its flake.lock); capkgs reads its database.
  inputs.hydra.url = "github:dermetfan/hydra/747cfe9d810286510136aa8389be59baacd54ecd";

  outputs =
    { nixpkgs, hydra, ... }:
    let
      system = "x86_64-linux";
      pkgs = nixpkgs.legacyPackages.${system};
      inherit (pkgs) lib;

      capkgs = pkgs.callPackage ../nix/package.nix { };

      unit =
        pkgs.runCommand "capkgs-unit"
          {
            nativeBuildInputs = [ pkgs.nushell ];
            src = lib.fileset.toSource {
              root = ../.;
              fileset = lib.fileset.unions [
                ../capkgs
                ../tests/unit.nu
              ];
            };
          }
          ''
            export HOME=$TMPDIR
            cd $src
            nu tests/unit.nu
            touch $out
          '';

      workflow =
        pkgs.runCommand "capkgs-workflow"
          {
            nativeBuildInputs = [
              (pkgs.python3.withPackages (ps: [ ps.pyyaml ]))
              pkgs.git
              pkgs.bash
              pkgs.jq
            ];
            src = lib.fileset.toSource {
              root = ../.;
              fileset = ../.github/actions;
            };
          }
          ''
            export HOME=$TMPDIR
            python3 $src/.github/actions/checkout-merge/test.py
            touch $out
          '';

      # The Hydra query against the schema of the Hydra devx-ci deploys.
      hydra-db =
        pkgs.runCommand "capkgs-hydra-db"
          {
            nativeBuildInputs = [
              pkgs.nushell
              pkgs.postgresql
            ];
            src = lib.fileset.toSource {
              root = ../.;
              fileset = lib.fileset.unions [
                ../capkgs
                ../tests/hydra-db.nu
                ../tests/hydra-fixture.sql
              ];
            };
          }
          ''
            export HOME=$TMPDIR
            initdb -D $TMPDIR/db -A trust -U postgres > /dev/null
            pg_ctl -D $TMPDIR/db -o "-k $TMPDIR -c listen_addresses=" -w start > /dev/null
            createdb -h $TMPDIR -U postgres hydra
            for sql in ${hydra}/subprojects/hydra/sql/hydra.sql $src/tests/hydra-fixture.sql; do
              psql -q -h $TMPDIR -U postgres -d hydra -v ON_ERROR_STOP=1 -f $sql
            done
            cd $src
            nu tests/hydra-db.nu "host=$TMPDIR user=postgres dbname=hydra"
            pg_ctl -D $TMPDIR/db stop > /dev/null
            touch $out
          '';
    in
    {
      packages.${system} = {
        inherit capkgs;
        default = capkgs;
      };

      checks.${system} = {
        inherit unit workflow hydra-db;
        vm = import ../nix/tests/vm.nix {
          inherit pkgs capkgs;
          hydraModules = hydra.nixosModules;
          consumerFlake = {
            flake = ../flake.nix;
            lib = ../nix/lib.nix;
          };
        };
      };

      devShells.${system}.default = pkgs.mkShell {
        packages = [
          capkgs
          pkgs.nushell
          capkgs.nix
          pkgs.git
          pkgs.just
        ];

        shellHook = ''
          # Link .ai directory for Claude Code auto-discovery
          if [ -d .claude ] && [ ! -L .claude ]; then
            echo -e "\n\033[33mWARNING: .claude is a directory, not a symlink.\033[0m"
            echo "Migrate any local settings, remove it, and re-enter the devShell to let it be created as a symlink to .ai:"
            echo "  mv .claude/settings.local.json .ai/"
            echo "  rm -rf .claude"
          else
            mkdir -p .ai
            ln -sfn .ai .claude
          fi
        '';
      };
    };
}
