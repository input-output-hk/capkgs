# The consumer flake: no inputs, no nixpkgs. Tooling lives in ./dev.
{
  outputs = _: {
    legacyPackages = (import ./nix/lib.nix).legacyPackages {
      inherit ((builtins.fromJSON (builtins.readFile ./projects.json))) store;
      catalogDir = ./catalog;
    };

    # The publishing service for the Hydra host; built from the importing
    # system's nixpkgs, so it adds no inputs.
    nixosModules.default = ./nix/module.nix;
  };
}
