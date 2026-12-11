# Shape checks shared by the validators of the config, the catalog and
# Hydra's rows. Each raises an error starting with `what`, the name of the
# checked value.

# Pieces of identifiers, unanchored so larger patterns can be built from them.
export const SOURCE_KEY = '[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+'
export const COMMIT_HASH = '[0-9a-f]{40}'
export const STORE_PATH = '/nix/store/[0-9a-z]{32}-[^/]+'

export def is-record []: any -> bool {
  ($in | describe) starts-with "record"
}

# A list's type is `list<…>` or, for a list of records, `table<…>`.
export def is-list []: any -> bool {
  let type = $in | describe
  ($type starts-with "list") or ($type starts-with "table")
}

export def fail [what: string, got: any] {
  error make {msg: $"($what), got: ($got | to nuon)"}
}

export def record-of [value: any, what: string, --non-empty] {
  let rule = if $non_empty { "a non-empty record" } else { "a record" }
  if not ($value | is-record) or ($non_empty and ($value | is-empty)) {
    fail $"($what) must be ($rule)" $value
  }
}

export def list-of [value: any, what: string] {
  if not ($value | is-list) { fail $"($what) must be a list" $value }
}

# A record with exactly `keys`, plus any of `optional`.
export def exact-keys [rec: any, keys: list<string>, what: string, --optional: list<string> = []] {
  record-of $rec $what
  let have = $rec | columns
  let missing = $keys | difference $have
  let extra = $have | difference ($keys | append $optional)
  if ($missing | is-not-empty) {
    fail $"($what) is missing ($missing | str join ', ')" $rec
  }
  if ($extra | is-not-empty) {
    fail $"($what) has unknown keys ($extra | str join ', ')" $rec
  }
}

export def of-type [value: any, type: string, what: string] {
  if ($value | describe) != $type { fail $"($what) must be a ($type)" $value }
}

# A string matching `pattern`; `rule` says what the pattern stands for.
export def string-matching [value: any, pattern: string, what: string, rule: string] {
  if ($value | describe) != "string" or not ($value =~ $pattern) {
    fail $"($what) must be ($rule)" $value
  }
}

export def commit-hash [value: any, what: string] {
  string-matching $value $"^($COMMIT_HASH)$" $what "a commit hash"
}

export def store-path [value: any, what: string] {
  string-matching $value $"^($STORE_PATH)$" $what "a store path"
}
