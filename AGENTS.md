# capkgs development

Hydra owns builds. The Rust publisher converts successful outputs and
publishes verified closures, catalogs and immutable consumer snapshots.
CONTEXT.md defines the terms.

capkgs reads a stock Hydra's schema and NOTIFY channels; flake.nix pins
the revision the checks run. Tag versions are jobsets that the GitHub
bridge in input-output-hk/hydra-tools creates, recognised by the
description `<ref> tag`, never by jobset name. Move the hydra input with
the deployed Hydra and run the hydra-db and vm checks: Hydra's evaluator
was rewritten in Rust in 2026 and changed how evaluations record members.

## Commands

Use `nix develop`, then `cargo fmt --check`, `cargo clippy -- -D warnings`
and `cargo test`. Run `nix flake check -L` before delivery. To isolate
the VM run `nix build -L --no-link .#checks.x86_64-linux.vm`.

## Rules

Keep fields required and reject unknown input. Keep SQL confined to the
Hydra module. Preserve source isolation and the read-only database role.
Never publish an entry before recursive public-store verification.
nix/consumer.nix and nix/lib.nix ship inside every snapshot: keep them
independent of nixpkgs and the upstream flakes. Never put
credentials or generated catalogs in Git. Exercise changes to locking on
the fresh VM client.

Never rewrite or delete a snapshot: new mtimes change `lastModified` and
break consumer locks. Any bucket GC must keep every closure a snapshot
references. A catalog shape change needs a new format number, a strict
decoder and a migration that checkpoints in the new format; locked
snapshots keep their own lib.nix reader. Publish versioned names only:
an unversioned alias would have to pick between highest version and
GitHub release status.
