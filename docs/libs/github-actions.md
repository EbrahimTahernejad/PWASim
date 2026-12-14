# GitHub Actions (CI)

Checked on 2026-12-14 with `gh api`.

| Piece | Version | Source |
|---|---|---|
| `actions/checkout` | v7.0.1 (2026-07-20), used as `@v7` | `gh api repos/actions/checkout/releases/latest`; inputs read from its `action.yml` at v7.0.1 |
| `actions/upload-artifact` | v7.0.2 (2026-10-07), used as `@v7` | `gh api repos/actions/upload-artifact/releases/latest`; inputs read from its `action.yml` at v7.0.2 |
| Runner `macos-26` | image 20261207.0551.1, Apple silicon, Xcode 26.6 (17F113) by default | [actions/runner-images README](https://github.com/actions/runner-images) and [macos-26-arm64-Readme.md](https://github.com/actions/runner-images/blob/main/images/macos/macos-26-arm64-Readme.md) |

## Notes from the release notes (v5 → v7)

- Both actions run on Node 24 since v5/v6 and need Actions Runner 2.327.1 or later. GitHub-hosted runners qualify.
- `actions/checkout` v6 persists credentials to a separate file; v7 refuses to check out fork PRs under `pull_request_target` and `workflow_run`. We use neither trigger.
- `actions/upload-artifact` v7 adds `archive: false` to upload a single file as is. The workflow uses it for `PWASim-macos-arm64.zip`, which `ditto` has already zipped with the bundle's symlinks and attributes, so the download isn't a zip inside a zip. With `archive: false` the artifact is named after the file, and `name` is ignored.
- Inputs used: `path`, `name`, `archive`, `if-no-files-found`.

## Runner vs. the local toolchain

Locally PWASim is built with Xcode 27.1 on macOS 27; the runner has Xcode 26.6 on macOS 26. The package targets macOS 14 and uses no API newer than that without an availability check, so the older SDK is enough. The runner's build is arm64 only.

Releases use the `gh` CLI that comes with the runner image, not a third-party release action.
