# Releasing TaskTick

[`VERSION`](../VERSION) is the project's version source. The App, website,
Docker image, DMG filenames, and new release tags use the same
`major.minor.patch` version. Historical tags stay available.

Use the version script from the repository root.

```bash
./scripts/version.py get
./scripts/version.py check
./scripts/version.py bump-patch
# Use bump-minor or bump-major to reset the lower components.
# After editing VERSION directly, run ./scripts/version.py sync.
```

Commit `VERSION` and both files synchronized by the script. A push to `main`
that changes `VERSION` triggers the macOS release workflow, which creates the
tag. Re-running the workflow on the tagged commit republishes that release.

The release workflow supports two modes:

- With Apple credentials, releases use a **Developer ID Application**
  certificate and are notarized and stapled by Apple.
- Without Apple credentials, the workflow falls back to ad-hoc signing and
  still publishes both DMGs. Gatekeeper may require users to explicitly approve
  these builds on first launch.

To build both DMGs locally, import the certificate and either store notarization
credentials in a keychain profile:

```bash
xcrun notarytool store-credentials TaskTick-notary
DEVELOPER_ID_APPLICATION="Developer ID Application: …" \
APPLE_NOTARY_KEYCHAIN_PROFILE="TaskTick-notary" \
./scripts/build.py --macos-release
```

or provide `APPLE_ID`, `APPLE_TEAM_ID`, and `APPLE_APP_PASSWORD`. The GitHub
release workflow expects these repository secrets:

- `DEVELOPER_ID_CERTIFICATE_BASE64`
- `DEVELOPER_ID_CERTIFICATE_PASSWORD`
- `APPLE_ID`
- `APPLE_TEAM_ID`
- `APPLE_APP_PASSWORD`

If the secrets are incomplete, GitHub Actions selects ad-hoc mode automatically.
For a local ad-hoc build, use `./scripts/build.py --macos-release --ad-hoc`. The local build writes DMGs to `.release/`; publishing is handled by the release workflow.
