# Fixture source for the VM test, committed into a generated git repo once
# per version. `version`, `system` and `busybox` are files written per commit.
{
  outputs =
    { self }:
    let
      system = builtins.readFile ./system;
      version = builtins.readFile ./version;

      # Input-addressed and signed by the forge's cache, which Hydra trusts
      # as ci.iog.io trusts cache.iog.io.
      busybox = builtins.fetchClosure {
        fromStore = "https://github.com/cache";
        fromPath = builtins.readFile ./busybox;
        inputAddressed = true;
      };

      sh =
        {
          pname,
          outputs ? [ "out" ],
        }:
        script:
        derivation {
          inherit pname system outputs;
          name = "${pname}-${version}";
          builder = "${busybox}/bin/sh";
          args = [
            "-c"
            script
          ];
          PATH = "${busybox}/bin";
        };

      # An executable `bin` whose closure includes busybox.
      exe =
        pname: bin:
        ''
          mkdir -p $out/bin
          printf '#!${busybox}/bin/sh\necho ${pname} ${version}\n' > $out/bin/${bin}
          chmod +x $out/bin/${bin}
        '';
    in
    {
      hydraJobs.${system} = {
        plain = sh { pname = "plain"; } (exe "plain" "plain");

        # Its output contains its own store path.
        selfref = sh { pname = "selfref"; } ''
          mkdir -p $out/bin $out/share
          printf '%s' "$out" > $out/share/self
          printf '#!${busybox}/bin/sh\nread -r p < %s/share/self\necho "selfref ${version} $p"\n' "$out" > $out/bin/selfref
          chmod +x $out/bin/selfref
        '';

        # haskell.nix style: the binary is named by exeName, not pname, and
        # meta names a `man` output the published package won't have.
        withexe =
          sh
            {
              pname = "withexe";
              outputs = [
                "out"
                "man"
              ];
            }
            ''
              ${exe "withexe" "with-exe"}
              mkdir -p $man/share/man/man1
              echo withexe > $man/share/man/man1/with-exe.1
            ''
          // {
            exeName = "with-exe";
            meta.outputsToInstall = [
              "out"
              "man"
            ];
          };

        # Fails in Hydra, so it is never a target.
        broken = sh { pname = "broken"; } "echo failing on purpose >&2; exit 1";

        # Builds in Hydra, but a single-file output can't be linked into a
        # package: capkgs fails this target.
        singlefile = sh { pname = "singlefile"; } "echo single > $out";
      };
    };
}
