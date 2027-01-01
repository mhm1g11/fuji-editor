# Fuji Editor

Native iPhone RAW editor for the Fujifilm X-E5. Personal app, installed with SideStore on a free Apple account.

## Commands (on a Mac)
- Tests: `swift test --package-path Packages/EditorKit --scratch-path ~/Library/Caches/fuji-editor/spm` (keeps build files out of iCloud Drive)
- Tests on real files: `Tools/fetch-samples.sh` once, then `RAF_SAMPLES="$PWD/Samples" RAF_OUTPUT="$PWD/build/samples" swift test --package-path Packages/EditorKit --scratch-path ~/Library/Caches/fuji-editor/spm --filter SampleTests`
- Xcode project: `xcodegen && open FujiEditor.xcodeproj`
- Unsigned IPA: `Tools/build-ipa.sh`
- Weekly signature on the iPhone: `Tools/renew-app.sh` (explains itself). It builds a copy of the committed source, so after a change run `install` again, then `now`.

## Rules
- The RAF is never changed. Edits are parameters in `EditModel`.
- Preview and export go through the same `Renderer.encode`.
- The working space is linear Rec.2020. Encoding comes last.
- The sliders, the camera look and the grain are ported from LightCraft 0.24.0 (render process 28), so that its presets give the same photo. Keep the order of steps and the constants. Keep `THIRD-PARTY-NOTICES.md`.
- Only `CLibRaw/shim` touches LibRaw. Never edit `CLibRaw/LibRaw` (CDDL). Its version is in `VERSION.txt`.
- No app extensions and no entitlements that a free account lacks.
- RAF samples never go into the repository.

## Where things go
- A new slider is a case in `Parameter`, a use in the shader or in `CLook`, and an entry in `AdjustPanel`. 0 is always neutral. Stored names never change.
- `Parameter.local` and the first 12 values in the shader have the same order.
- `Renderer.Params` and `Params` in `Shaders.swift` must have the same layout.
- `CLook` is the C++ part: it fits the look to the camera's JPEG and fills the tables, maps and grain. Its table places in `look.h` and those in `Shaders.swift` must be equal.
- `ReferenceTests` compares exports with JPEGs from LightCraft. Its comments name the variables to set.
- Masks are strokes in `EditSettings`. `MaskPainter` can redraw every texture from them.
- `Reference/` holds private photos for colour matching and never goes into the repository.
