# Chapter 28: Code Signing

*"A binary your teammates can actually run."*

---

## 28.1 The Problem

You build an ARO application, compile it to a native binary, send it to a colleague, and they get a macOS dialog saying the file is damaged or from an unidentified developer. Nothing is wrong with the binary. macOS is working exactly as designed.

This is Gatekeeper—Apple's mechanism for controlling what software can run on a Mac. Gatekeeper checks whether a binary has been signed with a trusted identity. If it has not, macOS blocks it by default. The user can override this, but the process is obscure and varies across macOS versions. Asking teammates to navigate security settings every time you share a binary is not a workable distribution strategy.

The solution is code signing. A signed binary carries a cryptographic certificate that tells macOS who produced it and that the binary has not been modified since it was signed. Gatekeeper trusts signed binaries from recognized identities and allows them to run without user intervention.

---

## 28.2 Types of Signing

macOS code signing operates at different trust levels, each suited to different distribution scenarios.

**Ad-hoc signing** is the simplest form. You sign the binary with a placeholder identity (`-`) rather than a real certificate. Ad-hoc signing tells macOS that the binary has not been tampered with since it was created, but it does not identify a developer. This removes the "damaged" error on machines where the binary was built or explicitly trusted, but does not satisfy Gatekeeper on other machines. Ad-hoc signing is useful for development and for binaries shared within a trusted team where you can explicitly trust the binary once.

**Developer ID signing** uses a certificate issued by Apple through the Apple Developer Program. This certificate identifies you or your organization as a registered developer. Gatekeeper trusts Developer ID signatures without any user interaction. Binaries signed with a Developer ID can be distributed to anyone running macOS and will run without Gatekeeper prompting. This is the appropriate level for binaries distributed to external users.

**Notarization** goes further than signing. Apple's notarization service scans your binary for malware and returns a ticket that Gatekeeper can verify. Starting with macOS Catalina, notarized binaries are required for distribution outside the Mac App Store on recent macOS versions. Notarization requires Developer ID signing with the hardened runtime enabled.

---

<div style="text-align: center; margin: 2em 0;">
<svg xmlns="http://www.w3.org/2000/svg" width="560" height="145" font-family="sans-serif">
  <!-- Label: increasing trust -->
  <text x="280" y="14" text-anchor="middle" font-size="9" fill="#6b7280">increasing trust →</text>
  <line x1="40" y1="18" x2="520" y2="18" stroke="#9ca3af" stroke-width="1" marker-end="url(#arrow)"/>
  <defs>
    <marker id="arrow" markerWidth="8" markerHeight="8" refX="6" refY="3" orient="auto">
      <path d="M0,0 L0,6 L8,3 z" fill="#9ca3af"/>
    </marker>
  </defs>

  <!-- 1: Unsigned (red) -->
  <rect x="10" y="30" width="120" height="80" rx="4" fill="#fee2e2" stroke="#ef4444" stroke-width="2"/>
  <text x="70" y="55" text-anchor="middle" font-size="11" fill="#991b1b" font-weight="bold">Unsigned</text>
  <text x="70" y="75" text-anchor="middle" font-size="9" fill="#991b1b">Blocked by</text>
  <text x="70" y="88" text-anchor="middle" font-size="9" fill="#991b1b">Gatekeeper</text>

  <!-- Arrow → -->
  <line x1="130" y1="70" x2="148" y2="70" stroke="#9ca3af" stroke-width="1.5"/>
  <polygon points="148,70 140,65 140,75" fill="#9ca3af"/>

  <!-- 2: Ad-hoc (amber) -->
  <rect x="148" y="30" width="120" height="80" rx="4" fill="#fef3c7" stroke="#f59e0b" stroke-width="2"/>
  <text x="208" y="52" text-anchor="middle" font-size="11" fill="#92400e" font-weight="bold">Ad-hoc</text>
  <text x="208" y="67" text-anchor="middle" font-size="9" fill="#92400e">identity: -</text>
  <text x="208" y="84" text-anchor="middle" font-size="9" fill="#92400e">Runs if explicitly</text>
  <text x="208" y="97" text-anchor="middle" font-size="9" fill="#92400e">allowed</text>

  <!-- Arrow → -->
  <line x1="268" y1="70" x2="286" y2="70" stroke="#9ca3af" stroke-width="1.5"/>
  <polygon points="286,70 278,65 278,75" fill="#9ca3af"/>

  <!-- 3: Developer ID (green) -->
  <rect x="286" y="30" width="120" height="80" rx="4" fill="#d1fae5" stroke="#22c55e" stroke-width="2"/>
  <text x="346" y="52" text-anchor="middle" font-size="11" fill="#166534" font-weight="bold">Developer ID</text>
  <text x="346" y="70" text-anchor="middle" font-size="9" fill="#166534">Apple certificate</text>
  <text x="346" y="87" text-anchor="middle" font-size="9" fill="#166534">Runs anywhere</text>

  <!-- Arrow → -->
  <line x1="406" y1="70" x2="424" y2="70" stroke="#9ca3af" stroke-width="1.5"/>
  <polygon points="424,70 416,65 416,75" fill="#9ca3af"/>

  <!-- 4: Developer ID + Notarized (dark) -->
  <rect x="424" y="30" width="126" height="80" rx="4" fill="#1f2937" stroke="#1f2937" stroke-width="2"/>
  <text x="487" y="50" text-anchor="middle" font-size="10" fill="#ffffff" font-weight="bold">Developer ID</text>
  <text x="487" y="64" text-anchor="middle" font-size="10" fill="#ffffff">+ Notarized</text>
  <text x="487" y="82" text-anchor="middle" font-size="9" fill="#d1fae5">Full App Store</text>
  <text x="487" y="95" text-anchor="middle" font-size="9" fill="#d1fae5">trust</text>
</svg>
</div>

## 28.3 The --sign Flag

The `aro build` command accepts a `--sign` option that specifies a signing identity. After linking the binary, the compiler runs `codesign` with the identity you provide.

For ad-hoc signing, use the special identity `-`:

```
aro build ./MyApp --sign '-'
```

For Developer ID signing, use your identity string. You can find your available identities by running `security find-identity -v -p codesigning` in your terminal. The identity string looks like:

```
aro build ./MyApp --sign 'Apple Development: Your Name (TEAMID)'
```

Or with a Developer ID certificate for distribution:

```
aro build ./MyApp --sign 'Developer ID Application: Your Name (TEAMID)'
```

The signing step happens after compilation and linking, and after symbol stripping if `--strip` or `--release` was specified. The binary is signed in place—no separate signed copy is created.

---

## 28.4 Hardened Runtime

The hardened runtime is a macOS security feature that restricts what a running process can do. It disables certain capabilities—like loading unsigned code or inheriting dangerous environment variables—unless the binary explicitly declares it needs them through entitlements.

Apple requires the hardened runtime for notarization, so **`--sign` turns it on for you**:

```
aro build ./MyApp --sign 'Developer ID Application: Your Name (TEAMID)'
```

A Developer ID signature exists to be notarized, and a signature that cannot be
notarized is one nobody can use — so signing without the hardened runtime is not
a combination worth having to remember. `--hardened-runtime` still exists for the
ad-hoc case (`--sign -`), where it changes nothing anyway.

Most ARO applications work correctly with the hardened runtime enabled. If your application loads plugins (Swift, C, or Rust dynamic libraries), you may need to add a `com.apple.security.cs.disable-library-validation` entitlement to allow loading unsigned plugin libraries. This is handled separately from `aro build` using standard Xcode or `codesign` tooling.

For development and team-internal distribution, you do not need the hardened runtime. Include it only when preparing a build for notarization.

---

## 28.5 Combining with Release Builds

Signing is independent of optimization. You can combine `--sign` with any other build flags. For a production-ready binary:

```
aro build ./MyApp --release --sign 'Developer ID Application: Your Name (TEAMID)'
```

This produces a release-optimized, stripped, signed binary in one step. The `--release` flag handles optimization and stripping; `--sign` handles the security certificate.

For a notarized release build, in one command:

```
aro build ./MyApp --release \
  --sign 'Developer ID Application: Your Name (TEAMID)' \
  --notarize my-notary-profile
```

---

## 28.6 Notarization

Notarization happens after signing. It uploads your binary to Apple's servers, which scan it for malware and return a notarization ticket.

`aro build` can do it for you. Store your credentials once, in the keychain:

```
xcrun notarytool store-credentials my-notary-profile \
  --apple-id your@email.com --team-id YOURTEAMID --password '<app-specific>'
```

Then:

```
aro build ./MyApp --sign 'Developer ID Application: Your Name (TEAMID)' \
                  --notarize my-notary-profile
```

That zips the signed binary, submits it with `--wait`, and reports the verdict.
ARO never sees your Apple ID or password — only the profile name.

### You cannot staple a bare binary

A notarization ticket has to live somewhere, and a Mach-O executable has nowhere
to put one. `xcrun stapler staple MyApp` on a bare binary fails with *"The
executable does not have the correct code signature"* or *"could not validate"* —
stapling works on a `.app` bundle, a `.dmg` or a `.pkg`.

So **the artefact you distribute is the archive**, which is why `--notarize`
leaves `MyApp.zip` beside the binary. For a binary that is downloaded rather than
stapled, Gatekeeper asks Apple about it the first time it runs — which needs a
network, and is why stapling is worth doing when you have a bundle to staple to.

Doing it by hand, if you would rather:

```
xcrun notarytool submit MyApp.zip \
  --apple-id your@email.com \
  --team-id YOURTEAMID \
  --password '@keychain:AC_PASSWORD' \
  --wait
```

Note the argument is `MyApp.zip`, not `MyApp`: `notarytool` takes an archive.

If you wrap the binary in a `.dmg` or a `.pkg`, staple the ticket to *that*:

```
xcrun stapler staple MyApp.dmg
```

A stapled container carries its ticket in the file, so Gatekeeper can verify it
with no network request — which matters where machines are offline or have
restricted internet access.

---

## 28.7 Verifying a Signature

After signing, you can verify that the binary is correctly signed using the `codesign` tool:

```
codesign --verify --verbose MyApp
```

To see detailed information about the signature, including the identity and timestamp:

```
codesign -dv --verbose=4 MyApp
```

To check what Gatekeeper would do with the binary:

```
spctl --assess --verbose MyApp
```

A Developer ID signed and notarized binary passes the `spctl` assessment. An ad-hoc signed binary does not—`spctl` requires a Developer ID for Gatekeeper assessment. But ad-hoc signing still removes the "damaged" error on machines where the binary originated.

---

## 28.8 Platform Scope

The `--sign` and `--hardened-runtime` flags are macOS-only. Code signing as described here is a macOS-specific requirement; Linux and Windows have different distribution and trust mechanisms.

On Linux, distributing binaries typically does not require code signing. Package managers handle trust through repository signing at the distribution level, not the binary level. If you distribute Linux binaries outside a package manager, consider providing checksum files so recipients can verify integrity.

On Windows, Authenticode signing serves a similar purpose to macOS code signing. This is not currently integrated into `aro build`.

---

## 28.9 Developer Workflow

For day-to-day development, code signing is not necessary. Use `aro run` or unsigned `aro build` binaries on your own machine.

When sharing binaries with teammates on macOS, use ad-hoc signing:

```
aro build ./MyApp --sign '-'
```

This eliminates the "damaged" error for teammates who receive the binary. They may still need to right-click and choose Open the first time, depending on their macOS version and security settings, but they will not be blocked entirely.

For public releases or distribution to users outside your organization, use Developer ID signing and notarization. This requires an Apple Developer Program membership (currently $99/year) and a Developer ID certificate issued through the developer portal.

---

*Next: Chapter 29 — Multi-file Applications*
