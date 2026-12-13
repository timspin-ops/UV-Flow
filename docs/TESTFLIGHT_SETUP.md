# QuadWrap — TestFlight Deployment Setup (iPhone & iPad)

This repository includes two GitHub Actions workflows:
- **`.github/workflows/ci.yml`** — Runs `swift test` and verifies an unsigned Universal iOS build on every push/PR to `main`.
- **`.github/workflows/testflight.yml`** — Archives, signs, and uploads the Universal **iPhone + iPad** `.ipa` directly to **TestFlight** (triggered manually via **Actions → Deploy to TestFlight → Run workflow**, or by pushing a version tag like `v1.0.0`).

---

## One-Time Setup: Add 7 GitHub Repository Secrets

Go to your GitHub repo → **Settings → Secrets and variables → Actions → New repository secret** and add:

| Secret Name | Where to Get It |
|---|---|
| `APPLE_TEAM_ID` | Your 10-character Apple Developer Team ID (Apple Developer Portal → Membership). |
| `BUILD_CERTIFICATE_BASE64` | Base64-encoded **Apple Distribution** `.p12` certificate: `base64 -i Distribution.p12 \| pbcopy` (macOS) or `[Convert]::ToBase64String([IO.File]::ReadAllBytes("Distribution.p12"))` (Windows PowerShell). |
| `P12_PASSWORD` | The password you set when exporting `Distribution.p12`. |
| `PROVISIONING_PROFILE_BASE64` | Base64-encoded **App Store** `.mobileprovision` profile for your App ID (created in Apple Developer Portal → Profiles → App Store Connect). |
| `APP_STORE_CONNECT_API_KEY_ID` | Key ID from App Store Connect → Users and Access → Integrations → App Store Connect API (role: **App Manager** or **Developer**). |
| `APP_STORE_CONNECT_ISSUER_ID` | Issuer ID shown at the top of the App Store Connect API keys page. |
| `APP_STORE_CONNECT_API_PRIVATE_KEY_BASE64` | Base64-encoded `AuthKey_XXXXXX.p8` file downloaded when creating the API key. |

*(Optional)*:
- `APP_BUNDLE_ID` — If omitted, the workflow automatically reads your exact Bundle ID straight from `PROVISIONING_PROFILE_BASE64`.
- `KEYCHAIN_PASSWORD` — Optional custom password for the temporary CI signing keychain.

---

## Deploying a New Build to TestFlight

1. **Manual 1-Click Deploy:** Open GitHub → **Actions** → **Deploy to TestFlight (iPhone & iPad)** → **Run workflow** (optionally type a version like `1.0.1`).
2. **Tag Deploy:** Push a semantic tag:
   ```bash
   git tag v1.0.0
   git push origin v1.0.0
   ```
3. Build numbers (`CURRENT_PROJECT_VERSION`) auto-increment via `${{ github.run_number }}`, and `ITSAppUsesNonExemptEncryption` is set to `false` so builds appear in TestFlight without manual export-compliance delays.
