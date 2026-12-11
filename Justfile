# List available just tasks
list:
    just -l

# Run every check of the dev flake: unit, workflow, Hydra DB and VM tests
check:
    nix flake check -L ./dev

# Mirror the published catalog into catalog/, verifying new paths
sync:
    capkgs sync .
