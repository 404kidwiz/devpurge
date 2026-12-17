# Releasing DevPurge for Mac

1. Enroll in the Apple Developer Program and create a **Developer ID Application**
   certificate (Xcode → Settings → Accounts → Manage Certificates).
2. Store notarization credentials once (use an app-specific password):
   `xcrun notarytool store-credentials devpurge-notary --apple-id YOU@example.com --team-id TEAMID`
3. Keep `checkoutURL` unset and the site purchase controls disabled while sales
   are closed. Existing activation uses the public store and product identifiers.
   The next candidate is 3.3.3, build 4. Keep 3.3.2 restricted to scans and
   reports. Never publish the local ad hoc disk image.
4. Run:
   ```bash
   DEVELOPER_ID_APP="Developer ID Application: Jamal Morris (TEAMID)" \
   NOTARY_PROFILE=devpurge-notary scripts/release_mac.sh
   ```
5. The release script checks the version, build number and development marker before
   signing. It verifies the stapled DMG, then generates and checks the SHA-256
   manifest. Test the final downloaded DMG on a separate Apple Silicon Mac with
   Gatekeeper enabled. Use a disposable project for scan, review, Trash and
   Finder restoration. Compare the restored bytes and confirm unselected files
   remain unchanged. Never use personal caches for acceptance.
6. Keep payment acceptance separate. Verify store approval and the authorized
   checkout, activation and deactivation flow before advertising or opening sales.
7. Publish the same verified DMG and `dist/SHA256SUMS.txt` to the public downloads
   repository. Verify the downloaded digest, the legacy `/releases` route and
   the app’s public release link. Update all four download URLs, checksum link,
   compatibility, notarization and version-specific guidance in `site/index.html`.
   Run the version and landing checks against the intended release before going live.
   ```bash
   gh release create v<version> --repo 404kidwiz/devpurge-releases \
     --title "DevPurge <version>" dist/DevPurge-<version>.dmg dist/SHA256SUMS.txt
   ```
