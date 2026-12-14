# GitHub Actions (CI)

Checked on 2026-12-14 with `gh api`.

| Piece | Version | Source |
|---|---|---|
| `actions/checkout` | v7.0.1 (2026-07-20), used as `@v7` | `gh api repos/actions/checkout/releases/latest`; inputs read from its `action.yml` at v7.0.1 |
| `actions/upload-artifact` | v7.0.2 (2026-10-07), used as `@v7` | `gh api repos/actions/upload-artifact/releases/latest`; inputs read from its `action.yml` at v7.0.2 |
| `actions/setup-dotnet` | v6.1.0 (2026-11-03), used as `@v6` | `gh api repos/actions/setup-dotnet/releases/latest`; README at v6.1.0 (`dotnet-version: "10.0.x"`) |
| Runner `windows-2025` | Windows Server 2025 with Visual Studio 2026, x64; also what `windows-latest` points to | [actions/runner-images README](https://github.com/actions/runner-images) |
| Runner `macos-26` | image 20261207.0551.1, Apple silicon, Xcode 26.6 (17F113) by default | [actions/runner-images README](https://github.com/actions/runner-images) and [macos-26-arm64-Readme.md](https://github.com/actions/runner-images/blob/main/images/macos/macos-26-arm64-Readme.md) |

## Notes from the release notes (v5 → v7)

- Both actions run on Node 24 since v5/v6 and need Actions Runner 2.327.1 or later. GitHub-hosted runners qualify.
- `actions/checkout` v6 persists credentials to a separate file; v7 refuses to check out fork PRs under `pull_request_target` and `workflow_run`. We use neither trigger.
- `actions/upload-artifact` v7 adds `archive: false` to upload a single file as is. The workflow uses it for `PWASim-macos-arm64.zip`, which `ditto` has already zipped with the bundle's symlinks and attributes, so the download isn't a zip inside a zip. With `archive: false` the artifact is named after the file, and `name` is ignored.
- Inputs used: `path`, `name`, `archive`, `if-no-files-found`.
- `actions/setup-dotnet` (v4 → v6): v5 moved to Node 24 and dropped installer support for end-of-life .NET versions; v6 moved the action to ESM; v6.1 added `check-latest`, `skip-lts-prepass` and a fallback install folder. The only input used is `dotnet-version`, which is unchanged.

## Runner vs. the local toolchain

Locally PWASim is built with Xcode 27.1 on macOS 27; the runner has Xcode 26.6 on macOS 26. The package targets macOS 14 and uses no API newer than that without an availability check, so the older SDK is enough. The runner's build is arm64 only.

Releases use the `gh` CLI that comes with the runner image, not a third-party release action. Both workflows upload to the tag's release and create it only if the other hasn't yet.

The Windows workflow (`.github/workflows/windows.yml`) runs on every branch push, so the Windows build can be checked before it reaches `main`. Python comes with the runner image, so the workflow needs no `setup-python`.
