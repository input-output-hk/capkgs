# Consumer-side functions: turn catalog files into packages. No nixpkgs.
let
  inherit (builtins)
    attrNames
    compareVersions
    concatMap
    fromJSON
    listToAttrs
    mapAttrs
    match
    nixVersion
    readDir
    readFile
    substring
    ;

  # nix/package.nix runs this Nix version to produce the paths; see `package`.
  minimumNixVersion = "2.35";

  # Platforms Hydra builds for; a source without builds for one has no
  # packages there.
  systems = [
    "x86_64-linux"
    "aarch64-linux"
    "x86_64-darwin"
    "aarch64-darwin"
  ];

  filterAttrs =
    pred: set:
    listToAttrs (
      concatMap (
        name:
        if pred name set.${name} then
          [
            {
              inherit name;
              value = set.${name};
            }
          ]
        else
          [ ]
      ) (attrNames set)
    );

  catalogs =
    dir:
    mapAttrs (
      owner: _:
      listToAttrs (
        concatMap (
          file:
          let
            repo = match "(.*)\\.json" file;
          in
          if repo == null then
            [ ]
          else
            [
              {
                name = builtins.head repo;
                value = readCatalog (dir + "/${owner}/${file}");
              }
            ]
        ) (attrNames (filterAttrs (_: type: type == "regular") (readDir (dir + "/${owner}"))))
      )
    ) (filterAttrs (_: type: type == "directory") (readDir dir));

  # A package exposing a content-addressed closure. fetchClosure verifies the
  # path from its content, so no signature or trusted key is involved.
  # builtin:buildenv links the closure's top-level entries into $out; it is
  # built by Nix itself, so no builder package needs to be fetched.
  package =
    { store, entry }:
    let
      # Nix 2.17-2.34 hash self-references differently (NixOS/nix#15931) and
      # would reject these paths with an opaque "ca hash mismatch".
      path =
        if compareVersions nixVersion minimumNixVersion < 0 then
          throw "capkgs needs Nix >= ${minimumNixVersion} to verify ${entry.path}, this is Nix ${nixVersion}. After upgrading, retry with --no-eval-cache or delete ~/.cache/nix/eval-cache-v*"
        else if !(builtins ? fetchClosure) then
          throw "capkgs needs the fetch-closure experimental feature: add it to experimental-features"
        else
          builtins.fetchClosure {
            fromStore = store;
            fromPath = entry.path;
          };
    in
    derivation {
      name = substring 33 (-1) (baseNameOf entry.path);
      system = "builtin";
      builder = "builtin:buildenv";
      manifest = "/dev/null";
      derivations = "true 5 1 ${path}";
      preferLocalBuild = true;
      allowSubstitutes = false;
    }
    // {
      inherit (entry) pname version meta;
    };

  readCatalog =
    file:
    let
      catalog = fromJSON (readFile file);
    in
    if !(catalog ? format) then
      throw "capkgs: ${toString file}: missing catalog format"
    else if !builtins.isInt catalog.format || catalog.format != 1 then
      throw "capkgs: ${toString file}: unsupported catalog format ${builtins.toJSON catalog.format}"
    else if
      attrNames catalog != [
        "format"
        "systems"
      ]
      || !builtins.isAttrs catalog.systems
    then
      throw "capkgs: ${toString file}: expected format 1 with a systems map"
    else
      catalog.systems;
in
{
  inherit minimumNixVersion;

  # legacyPackages.<system>.<owner>.<repo>.<name>
  legacyPackages =
    { store, catalogDir }:
    let
      sources = catalogs catalogDir;
    in
    listToAttrs (
      map (system: {
        name = system;
        value = mapAttrs (
          _owner: repos:
          mapAttrs (
            _repo: bySystem:
            mapAttrs (_: entry: package { inherit store entry; }) (bySystem.${system}.entries or { })
          ) repos
        ) sources;
      }) systems
    );
}
