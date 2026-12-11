# Reading and atomically writing the JSON files capkgs keeps.

# Parse a required JSON file, naming the file in every error.
export def read [path: path]: nothing -> any {
  if ($path | path type) != "file" {
    error make {msg: $"required file ($path) does not exist"}
  }
  try {
    open --raw $path | from json
  } catch {|e|
    error make {msg: $"($path) is not valid JSON: ($e.msg)"}
  }
}

# Replace a file in one rename, so a crash never leaves it half-written.
export def write [path: path]: any -> nothing {
  mkdir ($path | path dirname)
  $in | to json --indent 2 | save --force $"($path).tmp"
  mv --force $"($path).tmp" $path
}
