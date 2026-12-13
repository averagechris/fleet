# example-cli

This static template is valid for `nix flake init -t ...#rust-cli`, but it
cannot rename files or merge with an existing directory. Prefer the smart
scaffold command when starting real projects:

```sh
nix run --accept-flake-config github:averagechris/fleet#new-project -- --description "A Rust CLI"
```

After using the raw template, replace `example-cli` in `Cargo.toml`,
`flake.nix`, `.averagechris-project.toml`, and `src/main.rs`, then run:

```sh
cargo generate-lockfile
nix --accept-flake-config flake lock
```

Before releasing, configure a tag workflow calling Fleet's reusable
`.github/workflows/release.yml`. `nix run .#release -- --version X.Y.Z --check` only checks refs and versions.
With approval, omit `--check` to validate and atomically push main and the
annotated tag. Verify the Actions artifacts and publish the release manually.
