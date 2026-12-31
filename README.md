# capkgs

Use packages that Hydra built without evaluating the projects they come
from. Hydra builds them, capkgs rewrites each output as a content-addressed
closure, and consumers fetch it with `builtins.fetchClosure`: no upstream
inputs, no nixpkgs, no trusted keys, no substituter configuration.
[CONTEXT.md](CONTEXT.md) defines the terms.

Unlike adding cache.iog.io as a substituter, consumers skip evaluating
the upstream flakes and trust no key. Unlike FlakeHub resolved paths or
`appendContext` pins, the expression names the cache and the path proves
its content. Lix 2.95 removed `fetchClosure`, so Lix is not supported.

## Use a package

Use Nix 2.35 or later with
`experimental-features = nix-command flakes fetch-closure`. Nix caches
the version error, so after upgrading from an older Nix, run
`rm -rf ~/.cache/nix/eval-cache-v*` if evaluation reports a cached failure.

```nix
{
  inputs.capkgs.url = "https://ci.iog.io/capkgs/flake.tar.gz";
  outputs = { capkgs, ... }: {
    packages.x86_64-linux.default =
      capkgs.legacyPackages.x86_64-linux.IntersectMBO.cardano-node.cardano-node-12-0-1;
  };
}
```

The lock records an immutable snapshot; `nix flake update capkgs` moves
to the newest one. Names are `<package>-<version>`, sanitised to
`[A-Za-z0-9_-]`. List them without fetching any closure:

```sh
nix eval --json https://ci.iog.io/capkgs/flake.tar.gz#legacyPackages.x86_64-linux \
  --apply 'builtins.mapAttrs (_: builtins.mapAttrs (_: builtins.attrNames))'
```

## Deploy on the Hydra host

capkgs reads the database of a stock Hydra. Tag
versions come from jobsets that the GitHub bridge in
[hydra-tools](https://github.com/input-output-hk/hydra-tools) creates.
Import `nixosModules.default`. Every option except `enable` and `package`
is required.

```nix
{
  services.capkgs = {
    enable = true;
    hydraUrl = "https://ci.iog.io";
    hydraPasswordFile = "/run/secrets/capkgs-hydra";
    database = "postgresql://capkgs@localhost/hydra?host=/run/postgresql";
    store = "https://cache.iog.io";
    bucket = "cache";
    region = "auto";
    s3Endpoint = "https://account.r2.cloudflarestorage.com";
    credentialsFile = "/run/secrets/capkgs-aws";
    listen = "127.0.0.1:8800";
    sources."IntersectMBO/cardano-node" = {
      tags = { pattern = "^[0-9]+\\.[0-9]+\\.[0-9]+$"; keep = 2; };
      pins."11.2.4" = "206291115de9cc2c6661827e60748468062f421b";
      programs = {};
      jobs."x86_64-linux.cardano-node" = "cardano-node";
    };
  };
  services.nginx.virtualHosts."ci.iog.io".locations."= /capkgs/flake.tar.gz".proxyPass =
    "http://127.0.0.1:8800/flake.tar.gz";
}
```

`jobs` maps Hydra jobs to package names. `tags = null` publishes pins
only. `programs` overrides the executable; `{}` detects it.

The host needs a Hydra user `capkgs` owning project `capkgs`, and a
read-only Postgres role `capkgs` mapped by `hydra-users capkgs capkgs`.
Keep the service out of Nix's trusted users. `credentialsFile` holds R2/S3
access keys in AWS shared-credentials format (`[default]` profile), with
read and write on the bucket that the public store serves.
Never delete a snapshot or a closure one references.

Watch `capkgs_source_failed` and `capkgs_failed_targets` on
`127.0.0.1:8800/metrics`, and `journalctl -u capkgs-jobsets -u capkgs`
for failed steps with Hydra build links.

## Development

`nix develop`, then `nix flake check -L` on x86_64 Linux with KVM.
