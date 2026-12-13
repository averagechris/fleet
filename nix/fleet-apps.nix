{lib}: let
  q = lib.escapeShellArg;
  app = drv: {
    type = "app";
    program = lib.getExe drv;
  };

  core = rec {
    # Core release building blocks. Presets wire language-specific version and
    # validation behavior while keeping the fleet command names stable.
    mkPrepareRelease = {
      pkgs,
      pname,
      changelog ? "CHANGELOG.md",
      setVersion,
      verify ? null,
      runtimeInputs ? [],
      ...
    }:
      pkgs.writeShellApplication {
        name = "prepare-release";
        runtimeInputs = (with pkgs; [python3]) ++ runtimeInputs;
        text = ''
          set -euo pipefail
          usage() { printf 'usage: prepare-release [--version X.Y.Z] [--allow-downgrade]\n' >&2; }
          version=""; allow_downgrade=0
          while [ "$#" -gt 0 ]; do
            case "$1" in
              --version) version="''${2:-}"; shift 2 ;;
              --allow-downgrade) allow_downgrade=1; shift ;;
              -h|--help) usage; exit 0 ;;
              *) usage; exit 2 ;;
            esac
          done
          export ALLOW_DOWNGRADE="$allow_downgrade"
          ${setVersion}
          VERSION="$version" CHANGELOG=${q changelog} python3 - <<'PY'
          from pathlib import Path
          import datetime, os, re
          version = os.environ["VERSION"]
          if not isinstance(version, str) or not re.fullmatch(r"v?\d+\.\d+\.\d+", version):
              raise SystemExit(f"invalid semver version: {version}")
          version = version.removeprefix("v")
          changelog = Path(os.environ["CHANGELOG"])
          content = changelog.read_text() if changelog.exists() else "# Changelog\n\n## Unreleased\n"
          if not content.startswith("# Changelog"): content = "# Changelog\n\n" + content
          if not re.search(r"(?m)^## Unreleased\s*$", content): content = content.rstrip() + "\n\n## Unreleased\n"
          tag = f"v{version}"
          if not re.search(rf"(?m)^## {re.escape(tag)}(?:\s+-\s+.*)?$", content):
              m = re.search(r"(?m)^## Unreleased\s*$", content); start = m.end()
              nxt = re.search(r"(?m)^## ", content[start:]); end = start + nxt.start() if nxt else len(content)
              body = content[start:end].strip() or "### Changed\n\n- Maintenance release."
              content = content[:start] + f"\n\n## {tag} - {datetime.date.today().isoformat()}\n\n{body}\n" + content[end:].lstrip("\n")
          changelog.write_text(content.rstrip() + "\n")
          PY
          ${lib.optionalString (verify != null) verify}
        '';
      };

    mkReleaseTag = {
      pkgs,
      pname,
      versionFile ? "Cargo.toml",
      versionExpr ? null,
      versionCommand ? null,
    }: let
      readVersion =
        if versionCommand != null
        then versionCommand
        else ''VERSION_FILE=${q versionFile} python3 -c 'import os,tomllib; data=tomllib.load(open(os.environ["VERSION_FILE"],"rb")); v=${versionExpr}; assert isinstance(v,str) and v; print(v)' '';
    in
      pkgs.writeShellApplication {
        name = "release-tag";
        runtimeInputs = with pkgs; [git jujutsu python3];
        text = ''
          set -euo pipefail
          revision="@"; while [[ $# -gt 0 ]]; do case "$1" in --revision) revision="$2"; shift 2;; -h|--help) printf 'usage: release-tag [--revision REV]\n'; exit 0;; *) printf 'unknown argument: %s\n' "$1" >&2; exit 1;; esac; done
          repo_root="$(git rev-parse --show-toplevel 2>/dev/null || jj root)"; cd "$repo_root"
          version="$(${readVersion})"
          [[ "$version" =~ ^v?[0-9]+\.[0-9]+\.[0-9]+$ ]] || { printf 'version must be semver\n' >&2; exit 1; }
          tag="v''${version#v}"
          # An empty jj working copy is never the release target; tag its
          # parent instead (same semantics as `jj ship`).
          if [[ -d .jj && "$revision" == "@" && "$(jj log -r @ --no-graph --color=never -T 'if(empty, "1", "0")')" == "1" ]]; then revision="@-"; fi
          if [[ -d .jj ]]; then commit="$(jj log -r "$revision" --no-graph --color=never -T 'commit_id')"; else commit="$(git rev-parse "$revision")"; fi

          remote_tag_ref="$(git ls-remote --tags origin "refs/tags/$tag" 2>/dev/null || true)"
          if [[ -n "$remote_tag_ref" ]]; then
            remote_tag_sha="''${remote_tag_ref%%$'\t'*}"
            remote_peeled_ref="$(git ls-remote origin "refs/tags/$tag^{}" 2>/dev/null || true)"
            if [[ -n "$remote_peeled_ref" ]]; then
              remote_commit="''${remote_peeled_ref%%$'\t'*}"
            else
              remote_commit="$remote_tag_sha"
            fi
            if [[ "$remote_commit" == "$commit" ]]; then
              printf 'tag %s already exists at %s, skipping tag creation\n' "$tag" "$commit" >&2
              exit 0
            fi
            printf 'remote tag %s exists at %s, but release target is %s\n' "$tag" "$remote_commit" "$commit" >&2
            exit 1
          fi

          git -c tag.gpgSign=false tag -fa "$tag" -m "${pname} $tag" "$commit"
          git push origin "refs/tags/$tag"
        '';
      };

    # Local releases publish refs atomically; Actions builds artifacts for manual publication.
    mkGithubRelease = {
      pkgs,
      pname,
      githubRepo ? "averagechris/${pname}",
      versionFile ? "Cargo.toml",
      versionExpr ? null,
      versionCommand ? null,
      ciApps ? [],
      runtimeInputs ? [],
      ...
    }: let
      readVersion =
        if versionCommand != null
        then versionCommand
        else ''VERSION_FILE=${q versionFile} python3 -c 'import os,tomllib; data=tomllib.load(open(os.environ["VERSION_FILE"],"rb")); print(${versionExpr})' '';
      validateScript =
        if ciApps == []
        then "true"
        else lib.concatMapStringsSep "\n" (name: "nix run .#${name}") ciApps;
    in
      pkgs.writeShellApplication {
        name = "release";
        runtimeInputs = (with pkgs; [git jujutsu nix python3]) ++ runtimeInputs;
        text = ''
          set -euo pipefail
          export TERM=dumb
          if [[ -n "''${FLEET_RELEASE_NIX:-}" ]]; then nix() { "$FLEET_RELEASE_NIX" "$@"; }; fi
          usage() {
            printf '%s\n' 'usage: release --version X.Y.Z [--check] [--allow-downgrade]'
            printf '%s\n' '  --check  nonmutating ref/version preflight only; does not run validation or build artifacts'
          }
          version=""; check_only=0; allow_downgrade=0
          while [[ $# -gt 0 ]]; do case "$1" in
            --version) version="''${2:-}"; shift 2;;
            --check) check_only=1; shift;;
            --allow-downgrade) allow_downgrade=1; shift;;
            --submit-linux-build) printf '%s\n' '--submit-linux-build is not valid for the GitHub release backend' >&2; exit 2;;
            -h|--help) usage; exit 0;; *) usage >&2; exit 2;; esac; done
          [[ "$version" =~ ^v?[0-9]+\.[0-9]+\.[0-9]+$ ]] || { printf 'invalid or missing semver version: %s\n' "$version" >&2; exit 2; }
          version="''${version#v}"; tag="v$version"
          repo_root="$(jj root 2>/dev/null)" || { printf '%s\n' 'release requires a jj repository' >&2; exit 1; }; cd "$repo_root"
          git_dir="$(jj git root 2>/dev/null)" || { printf '%s\n' 'release requires a jj Git-backed repository' >&2; exit 1; }
          # Validate Git's effective URLs: url.*.insteadOf and pushInsteadOf may
          # otherwise redirect a canonical-looking origin to another authority.
          mapfile -t origin_fetch_urls < <(git --git-dir="$git_dir" remote get-url --all origin)
          mapfile -t origin_push_urls < <(git --git-dir="$git_dir" remote get-url --push --all origin)
          EXPECTED_GITHUB_REPO=${q githubRepo} python3 - "''${origin_fetch_urls[@]}" -- "''${origin_push_urls[@]}" <<'PY'
          import os, re, sys
          expected = os.environ["EXPECTED_GITHUB_REPO"]
          try:
              separator = sys.argv.index("--")
          except ValueError:
              raise SystemExit("origin URL safety check failed")
          fetch, push = sys.argv[1:separator], sys.argv[separator + 1:]
          repository = re.escape(expected)
          canonical = re.compile(rf"(?:git@github\.com:|ssh://git@github\.com/|https://github\.com/){repository}(?:\.git)?")
          if not fetch or not push or any(canonical.fullmatch(url) is None for url in fetch + push):
              raise SystemExit(f"origin URL safety check failed: expected GitHub repository {expected}")
          PY
          [[ "$(jj log -r @ --no-graph --color=never -T 'if(empty, "1", "0")')" == 1 ]] || { printf '%s\n' 'working-copy commit @ is not empty; finish it before release' >&2; exit 1; }
          base="$(jj log -r '@-' --no-graph --color=never -T commit_id)"; local_main="$(jj log -r main --no-graph --color=never -T commit_id)"
          remote_main_line="$(git --git-dir="$git_dir" ls-remote --heads origin refs/heads/main)"; remote_main="''${remote_main_line%%$'\t'*}"
          [[ -n "$remote_main" && "$base" == "$local_main" ]] || { printf '%s\n' 'stale/diverged checkout' >&2; exit 1; }
          current="$(${readVersion})"
          ALLOW_DOWNGRADE="$allow_downgrade" CURRENT="$current" REQUESTED="$version" python3 - <<'PY'
          import os,re
          def v(n):
              x=os.environ[n].removeprefix('v')
              if not re.fullmatch(r'\d+\.\d+\.\d+',x): raise SystemExit(f'invalid {n.lower()} semver: {x}')
              return tuple(map(int,x.split('.')))
          if v('REQUESTED') < v('CURRENT') and os.environ['ALLOW_DOWNGRADE'] != '1': raise SystemExit('refusing version downgrade')
          PY
          tags="$(git --git-dir="$git_dir" ls-remote --tags origin "refs/tags/$tag" "refs/tags/$tag^{}")"
          tag_object="$(printf '%s\n' "$tags" | awk -v r="refs/tags/$tag" '$2==r {print $1}')"
          tag_commit="$(printf '%s\n' "$tags" | awk -v r="refs/tags/$tag^{}" '$2==r {print $1}')"
          resume=0
          if [[ -n "$tag_object" ]]; then
            [[ -n "$tag_commit" && "$tag_commit" == "$remote_main" && "$remote_main" == "$local_main" && "$local_main" == "$base" && "''${current#v}" == "$version" ]] || { printf 'existing tag %s is not an exact resumable release\n' "$tag" >&2; exit 1; }
            resume=1
          else
            [[ "$base" == "$remote_main" ]] || { printf '%s\n' 'stale/diverged checkout' >&2; exit 1; }
            git --git-dir="$git_dir" show-ref --verify --quiet "refs/tags/$tag" && { printf 'local tag exists without matching remote release: %s\n' "$tag" >&2; exit 1; } || true
          fi
          printf 'GitHub ref/version preflight (%s): %s at %s\n' "$([[ $resume == 1 ]] && printf resume || printf release)" "$tag" "$base"
          if [[ $check_only == 1 ]]; then
            printf '%s\n' '--check stops before validation and artifact work; a real release runs validation before atomic push, and CI rechecks on the tag'
          fi
          [[ $check_only == 0 || $resume == 1 ]] || exit 0
          [[ $resume == 0 ]] || { printf '%s\n' 'release refs already published; check GitHub Actions for artifacts to publish manually'; exit 0; }
           args=(--version "$version"); [[ $allow_downgrade == 1 ]] && args+=(--allow-downgrade)
           nix run .#prepare-release -- "''${args[@]}"
           prepared_commit="$(jj log -r @ --no-graph --color=never -T commit_id)"
           prepared_tree="$(git --git-dir="$git_dir" rev-parse "$prepared_commit^{tree}")"
           prepared_parents="$(jj log -r @ --no-graph --color=never -T 'parents.map(|p| p.commit_id()).join(" ")')"
           prepared_change="$(jj log -r @ --no-graph --color=never -T change_id)"
           (${validateScript}) < /dev/null
           version="$(${readVersion})"; [[ "v''${version#v}" == "$tag" ]] || { printf '%s\n' 'prepared version differs from requested tag' >&2; exit 1; }
           validated_commit="$(jj log -r @ --no-graph --color=never -T commit_id)"
           validated_tree="$(git --git-dir="$git_dir" rev-parse "$validated_commit^{tree}")"
           validated_parents="$(jj log -r @ --no-graph --color=never -T 'parents.map(|p| p.commit_id()).join(" ")')"
           validated_change="$(jj log -r @ --no-graph --color=never -T change_id)"
           [[ "$validated_commit" == "$prepared_commit" && "$validated_tree" == "$prepared_tree" && "$validated_parents" == "$prepared_parents" && "$validated_change" == "$prepared_change" ]] || { printf '%s\n' 'release validation changed the prepared release commit or tracked tree' >&2; exit 1; }
           jj describe -m "chore: release $tag"
           commit="$(jj log -r @ --no-graph --color=never -T commit_id)"
           described_tree="$(git --git-dir="$git_dir" rev-parse "$commit^{tree}")"
           described_parents="$(jj log -r @ --no-graph --color=never -T 'parents.map(|p| p.commit_id()).join(" ")')"
           described_change="$(jj log -r @ --no-graph --color=never -T change_id)"
           [[ "$described_tree" == "$prepared_tree" && "$described_parents" == "$prepared_parents" && "$described_change" == "$prepared_change" ]] || { printf '%s\n' 'release commit changed while applying its description' >&2; exit 1; }
           git --git-dir="$git_dir" -c tag.gpgSign=false tag -a "$tag" -m "${pname} $tag" "$commit"
          if ! git --git-dir="$git_dir" push --atomic --force-with-lease="refs/heads/main:$remote_main" origin "$commit:refs/heads/main" "refs/tags/$tag:refs/tags/$tag"; then
            git --git-dir="$git_dir" tag -d "$tag" >/dev/null 2>&1 || true; jj git import >/dev/null 2>&1 || true; exit 1
          fi
          jj git import; jj bookmark set main --revision "$commit"; jj new "$commit"
          printf '%s\n' 'release refs published; check GitHub Actions for artifacts to publish manually'
        '';
      };

    mkRelease = mkGithubRelease;

    mkReleaseTarball = {
      pkgs,
      pname,
      version,
      contents,
    }: system: let
      platform =
        if pkgs.stdenv.hostPlatform.isDarwin && pkgs.stdenv.hostPlatform.isAarch64
        then "aarch64-darwin"
        else if pkgs.stdenv.hostPlatform.isDarwin && pkgs.stdenv.hostPlatform.isx86_64
        then "x86_64-darwin"
        else if pkgs.stdenv.hostPlatform.isLinux && pkgs.stdenv.hostPlatform.isAarch64
        then "aarch64-linux"
        else if pkgs.stdenv.hostPlatform.isLinux && pkgs.stdenv.hostPlatform.isx86_64
        then "x86_64-linux"
        else null;
      artifactName = "${pname}-v${version}-${platform}.tar.gz";
    in
      if platform == null
      then null
      else
        pkgs.runCommand "${pname}-release-artifact-${version}-${platform}" {nativeBuildInputs = with pkgs; [coreutils gnutar gzip];} ''
          stage="$TMPDIR/stage/${lib.removeSuffix ".tar.gz" artifactName}"; mkdir -p "$out" "$stage"
          ${contents system}
          tar --sort=name --format=ustar --mtime='@1' --owner=0 --group=0 --numeric-owner -C "$TMPDIR/stage" -cf - "${lib.removeSuffix ".tar.gz" artifactName}" | gzip -n > "$out/${artifactName}"
          (cd "$out" && sha256sum "${artifactName}" > "${artifactName}.sha256")
        '';

    mkWebReleaseTarball = {
      pkgs,
      pname,
      version,
      webPackage,
      entrypoint ? "index.html",
    }: let
      artifactName = "${pname}-v${version}-web.tar.gz";
      stem = lib.removeSuffix ".tar.gz" artifactName;
    in
      pkgs.runCommand "${pname}-web-release-artifact-${version}" {nativeBuildInputs = with pkgs; [coreutils findutils gnutar gzip];} ''
        stage="$TMPDIR/stage/${stem}"
        mkdir -p "$out" "$stage"
        cp -R --no-preserve=mode,ownership,timestamps ${webPackage}/. "$stage/"
        [ -f "$stage/${entrypoint}" ] || { printf 'web bundle entrypoint missing: %s\n' ${q entrypoint} >&2; exit 1; }
        if [[ -n "$(find "$stage" -type l -print -quit)" ]]; then
          printf 'web bundle must not contain symlinks\n' >&2
          exit 1
        fi
        find "$stage" -type d -exec chmod 0755 {} +
        find "$stage" -type f -exec chmod 0644 {} +
        tar --sort=name --format=posix --pax-option=delete=atime,delete=ctime --mtime='@1' --owner=0 --group=0 --numeric-owner -C "$TMPDIR/stage" -cf - ${q stem} | gzip -n > "$out/${artifactName}"
        (cd "$out" && sha256sum "${artifactName}" > "${artifactName}.sha256")
      '';
  };

  presets.rust = {
    pkgs,
    self,
    pname,
    binaries ? [pname],
    githubRepo ? "averagechris/${pname}",
    versionMode ? "package",
    versionFile ? "Cargo.toml",
    lockPackages ? [pname],
    workspaceDepPins ? [],
    changelog ? "CHANGELOG.md",
    # Extra packages on PATH for the ci-* apps, e.g. interpreters that tests
    # spawn as subprocesses (CI images have no system python3 etc.).
    ciExtraInputs ? [],
    ciFmt ? null,
    ciClippy ? null,
    # Additional flake app names run after release preparation, after the
    # standard Rust fmt/clippy/test gates (for example, ["ci-docs"]).
    releaseValidationApps ? [],
    # Extra cheap static gates to compose into the ecosystem-agnostic
    # static-checks app (e.g. deny, machete, statix). These are derivations,
    # not flake app names, so running static-checks does not re-evaluate Nix.
    extraStaticChecks ? [],
    ...
  }: let
    cargoVersionExpr =
      if versionMode == "workspace"
      then ''data.get("workspace", {}).get("package", {}).get("version")''
      else ''data.get("package", {}).get("version")'';
    versionToml = builtins.fromTOML (builtins.readFile (self + "/${versionFile}"));
    version =
      if versionMode == "workspace"
      then versionToml.workspace.package.version
      else versionToml.package.version;
    rustToolchain = with pkgs; [cargo clippy rustc rustfmt stdenv.cc] ++ lib.optionals stdenv.isDarwin [libiconv];
    ciToolchain = rustToolchain ++ ciExtraInputs;
    darwinLinkEnv = lib.optionalString pkgs.stdenv.isDarwin ''
      export LIBRARY_PATH="${pkgs.libiconv}/lib''${LIBRARY_PATH:+:$LIBRARY_PATH}"
    '';
    setCargoVersion = ''
      VERSION="$version" VERSION_MODE=${q versionMode} VERSION_FILE=${q versionFile} LOCK_PACKAGES=${q (lib.concatStringsSep "," lockPackages)} WORKSPACE_DEP_PINS=${q (lib.concatStringsSep "," workspaceDepPins)} python3 - <<'PY'
      from pathlib import Path
      import os, re, sys, tomllib
      version = os.environ["VERSION"]
      version_file = Path(os.environ["VERSION_FILE"])
      mode = os.environ["VERSION_MODE"]
      def parse_semver(value):
          if not isinstance(value, str) or not re.fullmatch(r"v?\d+\.\d+\.\d+", value):
              raise SystemExit(f"invalid semver version: {value}")
          return tuple(int(part) for part in value.removeprefix("v").split("."))
      data = tomllib.loads(version_file.read_text())
      current = (data.get("workspace", {}).get("package", {}) if mode == "workspace" else data.get("package", {})).get("version")
      current_tuple = parse_semver(current)
      if not version:
          version = current
      requested_tuple = parse_semver(version)
      if requested_tuple < current_tuple and os.environ.get("ALLOW_DOWNGRADE") != "1":
          raise SystemExit(f"refusing version downgrade: requested {version.removeprefix('v')} is lower than current {current.removeprefix('v')} (pass --allow-downgrade to override)")
      if requested_tuple == current_tuple:
          print(f"prepare-release: requested version {version.removeprefix('v')} matches current version", file=sys.stderr)
      version = version.removeprefix("v")
      text = version_file.read_text()
      if mode == "workspace":
          text, count = re.subn(r'(?ms)(\[workspace\.package\].*?^version = ")[^"]+?("\s*)', rf'\g<1>{version}\2', text, count=1)
          if count != 1: raise SystemExit("could not update [workspace.package] version")
      else:
          text, count = re.subn(r'(?ms)(\[package\].*?^version = ")[^"]+?("\s*)', rf'\g<1>{version}\2', text, count=1)
          if count != 1: raise SystemExit("could not update [package] version")
      for dep in filter(None, os.environ["WORKSPACE_DEP_PINS"].split(",")):
          pat = rf'(?m)^({re.escape(dep)} = \{{[^\n]*?version = ")[^"]+?("[^\n]*?\}})$'
          text, count = re.subn(pat, rf'\g<1>{version}\2', text, count=1)
          if count != 1: raise SystemExit(f"could not update [workspace.dependencies] {dep} pin")
      version_file.write_text(text)
      lock = Path("Cargo.lock")
      if lock.exists():
          lock_text = lock.read_text()
          for name in filter(None, os.environ["LOCK_PACKAGES"].split(",")):
              lock_text, count = re.subn(rf'(\[\[package\]\]\nname = "{re.escape(name)}"\nversion = ")[^"]+(")', rf'\g<1>{version}\2', lock_text, count=1)
              if count != 1: raise SystemExit(f"could not update Cargo.lock package {name}")
          lock.write_text(lock_text)
      Path(".fleet-release-version").write_text(version)
      PY
      version="$(cat .fleet-release-version)"
      rm .fleet-release-version
    '';
    prepareRelease = core.mkPrepareRelease {
      inherit pkgs pname changelog;
      setVersion = setCargoVersion;
      verify = "cargo check --locked --workspace";
      runtimeInputs = rustToolchain;
    };
    releaseTag = core.mkReleaseTag {
      inherit pkgs pname versionFile;
      versionExpr = cargoVersionExpr;
    };
    release = core.mkRelease {
      inherit pkgs pname versionFile githubRepo;
      versionExpr = cargoVersionExpr;
      runtimeInputs = rustToolchain;
      ciApps = ["ci-fmt" "ci-clippy" "ci-test"] ++ releaseValidationApps;
    };
    defaultCiFmt = pkgs.writeShellApplication {
      name = "ci-fmt";
      runtimeInputs = ciToolchain;
      text = darwinLinkEnv + "\ncargo fmt --all -- --check\n";
    };
    defaultCiClippy = pkgs.writeShellApplication {
      name = "ci-clippy";
      runtimeInputs = ciToolchain;
      text = darwinLinkEnv + "\ncargo clippy --locked --workspace --all-targets -- -D warnings\n";
    };
    ciFmtDrv =
      if ciFmt == null
      then defaultCiFmt
      else ciFmt;
    ciClippyDrv =
      if ciClippy == null
      then defaultCiClippy
      else ciClippy;
    staticChecks = pkgs.writeShellApplication {
      name = "static-checks";
      text = lib.concatMapStringsSep "\n" (drv: "${lib.getExe drv}") ([ciFmtDrv ciClippyDrv] ++ extraStaticChecks);
    };
    ciTest = pkgs.writeShellApplication {
      name = "ci-test";
      runtimeInputs = ciToolchain;
      text = darwinLinkEnv + "\nTERM=dumb cargo test --workspace < /dev/null\n";
    };
    releaseArtifact = core.mkReleaseTarball {
      inherit pkgs pname version;
      contents = system: ''
        ${lib.concatMapStringsSep "\n" (b: ''cp -p ${self.packages.${system}.${b}}/bin/${b} "$stage/${b}"; chmod 0555 "$stage/${b}"'') binaries}
        for f in README.md CHANGELOG.md LICENSE LICENSE-APACHE LICENSE-MIT; do [ -e ${self}/$f ] && cp -p ${self}/$f "$stage/$f" || true; done
      '';
    };
  in {
    packages.release-artifact = releaseArtifact;
    apps = {
      prepare-release = app prepareRelease;
      release-tag = app releaseTag;
      release = app release;
      ci-fmt = app ciFmtDrv;
      ci-clippy = app ciClippyDrv;
      static-checks = app staticChecks;
      ci-test = app ciTest;
    };
    inherit releaseArtifact;
  };

  # Ecosystem-neutral browser-game preset. The caller owns its package manager,
  # build, and CI derivations; this preset owns JSON semver release mechanics.
  presets.webGame = {
    pkgs,
    self,
    pname,
    webPackage,
    githubRepo ? "averagechris/${pname}",
    versionFile ? "package.json",
    changelog ? "CHANGELOG.md",
    entrypoint ? "index.html",
    ciFmt ? null,
    ciTest ? null,
    ciCheck ? null,
    prepareVerify ? null,
    extraStaticChecks ? [],
    ...
  }: let
    packageJson = builtins.fromJSON (builtins.readFile (self + "/${versionFile}"));
    version = packageJson.version or (throw "${versionFile} must contain a version string");
    checkedVersion =
      if builtins.isString version && builtins.match "[0-9]+\\.[0-9]+\\.[0-9]+" version != null
      then version
      else throw "${versionFile} version must be X.Y.Z semver";
    versionCommand = ''VERSION_FILE=${q versionFile} python3 -c 'import json,os; value=json.load(open(os.environ["VERSION_FILE"])).get("version"); assert isinstance(value,str) and value; print(value)' '';
    setJsonVersion = ''
      VERSION="$version" VERSION_FILE=${q versionFile} python3 - <<'PY'
      from pathlib import Path
      import json, os, re, sys
      path = Path(os.environ["VERSION_FILE"])
      data = json.loads(path.read_text())
      current = data.get("version")
      requested = os.environ["VERSION"] or current
      def semver(value):
          if not isinstance(value, str) or not re.fullmatch(r"v?\d+\.\d+\.\d+", value):
              raise SystemExit(f"invalid semver version: {value}")
          return tuple(int(part) for part in value.removeprefix("v").split("."))
      current_tuple, requested_tuple = semver(current), semver(requested)
      if requested_tuple < current_tuple and os.environ.get("ALLOW_DOWNGRADE") != "1":
          raise SystemExit(f"refusing version downgrade: requested {requested.removeprefix('v')} is lower than current {current.removeprefix('v')} (pass --allow-downgrade to override)")
      if requested_tuple == current_tuple:
          print(f"prepare-release: requested version {requested.removeprefix('v')} matches current version", file=sys.stderr)
      data["version"] = requested.removeprefix("v")
      path.write_text(json.dumps(data, indent=2, ensure_ascii=False) + "\n")
      print(data["version"])
      PY
      version="$(${versionCommand})"
    '';
    releaseArtifact = core.mkWebReleaseTarball {
      inherit pkgs pname webPackage entrypoint;
      version = checkedVersion;
    };
    ciWeb = pkgs.writeShellApplication {
      name = "ci-web";
      runtimeInputs = with pkgs; [coreutils];
      text = ''
        set -euo pipefail
        [ -f "${webPackage}/${entrypoint}" ] || { printf 'web bundle entrypoint missing: %s\n' ${q entrypoint} >&2; exit 1; }
        artifacts=(${releaseArtifact}/*-web.tar.gz)
        [[ ''${#artifacts[@]} -eq 1 && -f "''${artifacts[0]}" && -f "''${artifacts[0]}.sha256" ]] || { printf 'expected exactly one web release artifact and checksum\n' >&2; exit 1; }
        (cd ${releaseArtifact} && sha256sum -c "$(basename "''${artifacts[0]}").sha256")
      '';
    };
    prepareRelease = core.mkPrepareRelease {
      inherit pkgs pname changelog;
      setVersion = setJsonVersion;
      verify = prepareVerify;
      runtimeInputs = lib.optionals (prepareVerify != null) [pkgs.nix];
    };
    releaseTag = core.mkReleaseTag {inherit pkgs pname versionFile versionCommand;};
    namedCi = lib.filterAttrs (_: drv: drv != null) {
      ci-fmt = ciFmt;
      ci-test = ciTest;
      ci-check = ciCheck;
    };
    release = core.mkRelease {
      inherit pkgs pname versionFile versionCommand githubRepo;
      ciApps = builtins.attrNames namedCi ++ ["ci-web"];
    };
    staticChecks = pkgs.writeShellApplication {
      name = "static-checks";
      text = let
        checks = lib.filter (drv: drv != null) [ciFmt ciCheck] ++ extraStaticChecks;
      in
        if checks == []
        then "true"
        else lib.concatMapStringsSep "\n" (drv: lib.getExe drv) checks;
    };
  in {
    packages.release-artifact = releaseArtifact;
    apps =
      lib.mapAttrs (_: drv: app drv) namedCi
      // {
        prepare-release = app prepareRelease;
        release-tag = app releaseTag;
        release = app release;
        ci-web = app ciWeb;
        static-checks = app staticChecks;
      };
    inherit releaseArtifact;
  };
in {
  fleet = {
    inherit core;
    presets =
      presets
      // {
        gander = presets.rust;
      };
  };
  mkFleetApps = presets.rust;
}
