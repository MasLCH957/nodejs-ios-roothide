# nodejs-ios-roothide

Cross-compile Node.js for roothide-jailbroken iOS (arm64), built entirely in
GitHub Actions on a macOS runner.

- Target: Node.js **26.15.1** + npm **11.21.3** (npm is pure JS and is
  packaged separately, it is not compiled here)
- Reference device: iPhone 13 Pro Max (A15), iOS 16.5, Dopamine-roothide
- Packaging: split `.deb` packages `com.maslch.nodejs` (runtime only) and
  `com.maslch.npm` (npm/npx only, depends on the runtime), architecture
  `iphoneos-arm64e`, published through MasLCH-Repo

## Status

Experimental. The iOS patch set is adapted from
[j0shua-SYSON/openclaw-ios](https://github.com/j0shua-SYSON/openclaw-ios)
(MIT), which cross-compiled Node 22.19 for iOS arm64 and validated full JIT
on an A9 / iOS 15.8.5 rootless device. Node 26.15.1 on A15 / iOS 16.5
roothide is **not yet verified**; the binary must pass on-device tests
(`node -v`, JIT, WebAssembly, HTTPS) before packaging.

## Build

Pushing changes to `.github/workflows/node-ios.yml` or
`scripts/ios-source-fixups.sh` triggers the build, or run the
`node-ios-arm64` workflow manually with a `node_ref` tag input.
The signed `node` binary is uploaded to the `node-ios` release.

## Credits

- iOS cross-compile patch set: j0shua-SYSON/openclaw-ios (MIT)
- Node.js: nodejs/node (MIT)
- Prior roothide packaging/launcher: MasLCH957/MasLCH-Repo
