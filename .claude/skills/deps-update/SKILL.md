---
name: deps-update
description: Update Upgrade's dependencies on a schedule and open one pull request with the security findings and the verdict per package. Use for a scheduled dependency update or when asked to bump dependencies.
---

# Dependency update

Read the `upgrade` skill first; its commit and gate rules hold here. The output is one pull request from a `deps/<yyyy-mm-dd>` branch. Never push to `main`.

## What pins what

| ecosystem | files | registry |
|---|---|---|
| Pub | `pubspec.yaml` and `pubspec.lock` at the root, in `widgetbook/` and in `packages/*/` | `https://pub.dev/api/packages/<name>` |
| crates.io | `engine/`, `chat/`, `quic/`: `Cargo.toml` and `Cargo.lock` | `https://crates.io/api/v1/crates/<name>` |
| Maven | plugin versions in `android/settings.gradle.kts`, the wrapper in `android/gradle/wrapper` | `https://search.maven.org`, `https://services.gradle.org/versions/all` |
| Nix | `flake.lock` (nixpkgs on nixos-unstable) | `nix flake update nixpkgs` |

`dart_mosh`, `dartssh2`, `flterm` and `pointycastle` are pinned in `tool/pub-patches.sh` and carry patch series under `packages/<name>/patches`. Never move them here: list them as held, patched.

Resolve locks with the toolchain the flake pins, never a newer one: `nix shell --inputs-from . nixpkgs#flutter -c flutter pub upgrade <name>`, `nix shell --inputs-from . nixpkgs#cargo -c cargo update --manifest-path <crate>/Cargo.toml -p <name> --precise <version>`. The widgetbook lock follows the app's: resolve it again after the root changes.

## What to take

- A patch or minor release: always the newest.
- A major (the first nonzero component moves, so `0.4` to `0.5` is a major) or a pre-release (`-dev`, `-beta`, `-rc`, a git ref): only when all three hold:
  1. it was published at least 3 days ago, by the registry's own timestamp;
  2. it has no open advisory in OSV (`curl -s https://api.osv.dev/v1/query -d '{"version":"<v>","package":{"name":"<name>","ecosystem":"<Pub|crates.io|Maven>"}}'`) nor in the `audit` recipe;
  3. the checks below pass with it.
  Otherwise keep the newest minor or patch of the current major.
- A nixpkgs bump counts as a minor; the checks decide it.

## Checks

Dispatch the recipes to a builder, never run them here: `audit` before and after, then `check` and `test`, `engine-gate`, `chat-gate` or `quic-gate` for every crate whose lock moved, and `pub-verify` whenever `pubspec.lock` moved. A package that breaks a check is reverted to the newest version that passes, and the run goes on with the rest.

## The pull request

One commit, `chore(deps): <what moved>`, its body listing the packages and versions. The PR body holds one table, a row per package considered:

| package | ecosystem | from | to | kind | published | advisories | verdict |
|---|---|---|---|---|---|---|---|

`advisories` names every OSV id open against the current and the target version, or `none`. `verdict` is `taken` or `held: <reason>` (too new, an advisory, a failing check and which, patched). Below the table, the `audit` output before and after, and the recipes that ran with their result. With nothing to take, open no PR; the run ends with the table as its note.
