# Fuji Editor

Native iPhone RAW editor for the Fujifilm X-E5. Personal app, installed with SideStore on a free Apple account.

## Commands (on a Mac)
- Tests: `swift test --package-path Packages/EditorKit --scratch-path ~/Library/Caches/fuji-editor/spm` (keeps build files out of iCloud Drive)
- Tests on real files: `Tools/fetch-samples.sh` once, then `RAF_SAMPLES="$PWD/Samples" RAF_OUTPUT="$PWD/build/samples" swift test --package-path Packages/EditorKit --scratch-path ~/Library/Caches/fuji-editor/spm --filter SampleTests`
- Xcode project: `xcodegen && open FujiEditor.xcodeproj`
- Unsigned IPA: `Tools/build-ipa.sh`

## Rules
- The RAF is never changed. Edits are parameters in `EditModel`.
- Preview and export go through the same `Renderer.encode`.
- The working space is linear Rec.2020. The tone curve and encoding come last.
- Only `CLibRaw/shim` touches LibRaw. Never edit `CLibRaw/LibRaw` (CDDL). Its version is in `VERSION.txt`.
- No app extensions and no entitlements that a free account lacks.
- RAF samples never go into the repository.
