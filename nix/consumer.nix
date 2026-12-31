{
  outputs = _: {
    legacyPackages = (import ./lib.nix).legacyPackages {
      inherit ((builtins.fromJSON (builtins.readFile ./config.json))) store;
      catalogDir = ./catalog;
    };
  };
}
