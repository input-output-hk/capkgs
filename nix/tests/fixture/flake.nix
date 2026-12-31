# Both revisions build an executable that prints its own rewritten store path.
{
  outputs =
    { self }:
    let
      system = builtins.readFile ./system;
      version = builtins.readFile ./version;

      # Only Hydra trusts the forge's signed input-addressed dependency.
      busybox = builtins.fetchClosure {
        fromStore = "https://github.com/cache";
        fromPath = builtins.readFile ./busybox;
        inputAddressed = true;
      };
    in
    {
      hydraJobs.${system}.selfref = derivation {
        inherit system;
        name = "selfref-${version}";
        builder = "${busybox}/bin/sh";
        PATH = "${busybox}/bin";
        args = [
          "-c"
          ''
            mkdir -p $out/bin $out/share
            printf '%s' "$out" > $out/share/self
            printf '#!${busybox}/bin/sh\nread -r p < %s/share/self\necho "selfref ${version} $p"\n' "$out" > $out/bin/selfref
            chmod +x $out/bin/selfref
          ''
        ];
      };
    };
}
