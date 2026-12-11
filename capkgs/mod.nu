# capkgs: publish what Hydra built as content-addressed closures.

export use projects.nu
export use naming.nu
export use hydra.nu
export use versions.nu
export use targets.nu
export use catalog.nu
export use s3.nu
export use build.nu
export use json.nu
export use shape.nu

# Files under the repository root, all required.
export def paths [root: path]: nothing -> record {
  {
    config: ($root | path join projects.json)
    catalog: ($root | path join catalog)
  }
}

# Read the config and the git mirror of the catalog through their validators.
export def check [root: path]: nothing -> nothing {
  let p = paths $root
  projects load $p.config | ignore
  catalog read-dir $p.catalog | ignore
}
