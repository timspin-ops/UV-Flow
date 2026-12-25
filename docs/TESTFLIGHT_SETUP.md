# QuadWrap — TestFlight Setup (iPhone & iPad)

This repository uses **one unified workflow** (`.github/workflows/ios.yml` — **Build iOS & TestFlight**) with your existing App Store Connect API Key secrets:

- `APPLE_TEAM_ID`
- `ASC_KEY_ID`
- `ASC_ISSUER_ID`
- `ASC_KEY_P8_BASE64`

Default Bundle ID: `com.quadwrap.ipad` (Universal iPhone & iPad).

## Deploy to TestFlight
1. Open **Actions → Build iOS & TestFlight → Run workflow** (keep `Upload to TestFlight` checked).
2. Or push a version tag: `git tag v1.0.0 && git push origin v1.0.0`.
