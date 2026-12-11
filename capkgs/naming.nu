# Pure functions deriving names.

# Make a string usable as an unquoted Nix attribute name.
@example "dots and colons" { "a:exe:b-1.2" | sanitise } --result "a-exe-b-1-2"
export def sanitise []: string -> string {
  $in | str replace --all --regex "[^A-Za-z0-9_-]" "-"
}

# Hydra's name for a project or jobset, as hydra-github-bridge escapes it.
@example "source" { "IntersectMBO/cardano-node" | hydra-name } --result "IntersectMBO-cardano-node"
@example "tag" { "10.1.4" | hydra-name } --result "10-1-4"
export def hydra-name []: string -> string {
  $in | str replace --all --regex '[/.]' "-"
}

# Catalog name of one build: <package>-<version>.
@example "tag" { "cardano-node" | entry-name "10.1.4" } --result "cardano-node-10-1-4"
export def entry-name [version: string]: string -> string {
  $"($in)-($version)" | sanitise
}
