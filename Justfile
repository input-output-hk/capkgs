check:
    nix flake check -L

test:
    cargo test

deny:
    cargo deny --locked check

coverage:
    mkdir -p target
    nix build --out-link target/coverage .#coverage
    cat target/coverage/summary.txt

vm:
    nix build -L --no-link .#checks.x86_64-linux.vm
