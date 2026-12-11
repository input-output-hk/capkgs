# Small S3 objects (catalog files) read and written through the bucket's S3
# API, path-style, with the credentials Nix reads for its uploads, or read
# through the public store.

# Where closures and objects go. `endpoint` is secret: it names the account.
export def upload-url []: record<bucket: string, endpoint: string, region: string> -> string {
  let u = $in
  $"s3://($u.bucket)?endpoint=($u.endpoint)&region=($u.region)&compression=zstd"
}

# Replace the upload URL and the S3 endpoint host in a message, so neither
# reaches logs.
@example "endpoint" {
  "PUT https://acct.r2.example/b failed" | scrub {bucket: b, endpoint: "https://acct.r2.example", region: auto}
} --result "PUT https://<endpoint>/b failed"
export def scrub [upload: record<bucket: string, endpoint: string, region: string>]: string -> string {
  $in
  | str replace --all ($upload | upload-url) "<upload>"
  | str replace --all ($upload.endpoint | url parse | get host) "<endpoint>"
}

# The `default` profile of an AWS shared credentials file, the profile Nix
# uses when the store URL names none.
@example "default" {
  "[other]\naws_access_key_id = o\n[default]\naws_access_key_id = k\naws_secret_access_key = s\n" | parse-credentials
} --result {id: k, secret: s}
export def parse-credentials []: string -> record<id: string, secret: string> {
  let lines = $in | lines | str trim | where {|l| $l != "" and not ($l starts-with "#") }
  let start = $lines | enumerate | where item == "[default]" | get -o 0.index
  if $start == null { error make {msg: "AWS credentials file has no [default] profile"} }
  let profile = $lines | skip ($start + 1) | take while {|l| not ($l starts-with "[") }
  | parse --regex '^(?<k>[^=]+?)\s*=\s*(?<v>.*)$' | each {|p| [$p.k $p.v] } | into record
  for k in [aws_access_key_id aws_secret_access_key] {
    if ($profile | get -o $k | default "") == "" {
      error make {msg: $"AWS credentials file's [default] profile has no ($k)"}
    }
  }
  {id: $profile.aws_access_key_id, secret: $profile.aws_secret_access_key}
}

def credentials []: nothing -> record<id: string, secret: string> {
  let file = $env.AWS_SHARED_CREDENTIALS_FILE?
  if $file == null { error make {msg: "AWS_SHARED_CREDENTIALS_FILE is not set"} }
  open --raw $file | parse-credentials
}

# curl with SigV4 signing; credentials go on stdin so they stay out of the
# process list.
def --wrapped signed [upload: record, key: string, ...args: string]: nothing -> record {
  let c = credentials
  let url = $"($upload.endpoint)/($upload.bucket)/($key)"
  (
    $"user = \"($c.id):($c.secret)\"\n"
    | ^curl --silent --show-error --config - --aws-sigv4 $"aws:amz:($upload.region):s3"
      --write-out "%{http_code}" ...$args $url
    | complete
  )
}

# The body of a GET run by `get`, which writes it to the file it is given:
# null on 404. `clean` is applied to error messages.
def body [what: string, clean: closure, get: closure]: nothing -> oneof<string, nothing> {
  let file = mktemp --tmpdir capkgs-get.XXXXXX
  let r = do $get $file
  let body = open --raw $file
  rm $file
  if $r.exit_code != 0 {
    error make {msg: $"GET ($what) failed: ($r.stderr | do $clean)"}
  }
  match $r.stdout {
    "200" => $body
    "404" => null
    _ => { error make {msg: $"GET ($what): HTTP ($r.stdout): ($body | do $clean)"} }
  }
}

# An object's content, or null when there is none.
export def read [upload: record<bucket: string, endpoint: string, region: string>, key: string]: nothing -> oneof<string, nothing> {
  body $key { scrub $upload } {|file| signed $upload $key --output $file }
}

# An object's content through the public store at `url`, or null when there
# is none.
export def read-public [url: string]: nothing -> oneof<string, nothing> {
  body $url {|| $in } {|file| ^curl --silent --show-error --location --write-out "%{http_code}" --output $file $url | complete }
}

# Store an object. Readers through the public store must see the newest
# version, so it is never cached.
export def write [upload: record<bucket: string, endpoint: string, region: string>, key: string, content_type: string]: string -> nothing {
  let body = $in
  let file = mktemp --tmpdir capkgs-put.XXXXXX
  $body | save --force $file
  let r = signed $upload $key --upload-file $file --header $"Content-Type: ($content_type)" --header "Cache-Control: no-store" --output /dev/stderr
  rm $file
  if $r.exit_code != 0 or $r.stdout != "200" {
    error make {msg: $"PUT ($key) failed: HTTP ($r.stdout): ($r.stderr | scrub $upload)"}
  }
}
