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

  # { <owner> = { <repo> = <path of catalog/<owner>/<repo>.json>; }; }
  catalogFiles =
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
                value = dir + "/${owner}/${file}";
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
          throw "capkgs needs Nix >= ${minimumNixVersion} to verify ${entry.path}, this is Nix ${nixVersion}"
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
      inherit (entry) pname version;
      # `nix run` reads meta.mainProgram, not haskell.nix's exeName; an
      # upstream mainProgram wins.
      meta = (if entry ? exeName then { mainProgram = entry.exeName; } else { }) // entry.meta;
    }
    // (if entry ? exeName then { inherit (entry) exeName; } else { });

  # Packages of one source and system: every entry by name, plus each alias
  # pointing at the entry the catalog's `latest` names (its newest version).
  sourcePackages =
    {
      store,
      file,
      system,
    }:
    let
      content =
        (fromJSON (readFile file)).${system} or {
          entries = { };
          latest = { };
        };
      entries = mapAttrs (_: entry: package { inherit store entry; }) content.entries;
    in
    entries // mapAttrs (_: name: entries.${name}) content.latest;
in
{
  inherit minimumNixVersion;

  # legacyPackages.<system>.<owner>.<repo>.<name>
  legacyPackages =
    { store, catalogDir }:
    let
      files = catalogFiles catalogDir;
    in
    listToAttrs (
      map (system: {
        name = system;
        value = mapAttrs (
          _owner: repos:
          mapAttrs (
            _repo: file:
            sourcePackages {
              inherit file system store;
            }
          ) repos
        ) files;
      }) systems
    );
}
