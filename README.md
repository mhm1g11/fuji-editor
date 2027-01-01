<p align="center">
  <img src="Design/banner.png" alt="Fuji Editor. RAW photos from the Fujifilm X-E5, developed on an iPhone" width="100%">
</p>

<p align="center">
  <a href="https://github.com/mhm1g11/fuji-editor/actions/workflows/build.yml"><img src="https://github.com/mhm1g11/fuji-editor/actions/workflows/build.yml/badge.svg?branch=main" alt="Build status"></a>
  <img src="https://img.shields.io/badge/iOS-26%2B-121317" alt="iOS 26 or newer">
  <img src="https://img.shields.io/badge/Swift-SwiftUI%20%2B%20Metal-EE5A48" alt="Swift, SwiftUI and Metal">
</p>

Fuji Editor is a native iPhone app that develops RAF files from the Fujifilm X-E5. It works offline, needs no subscription, and never changes the original file.

This is a personal project at an early stage. It is built for one camera and is not on the App Store.

## What it does

| Part | What you can do |
|---|---|
| **Develop** | Exposure, white balance, tone curves, an eight-colour mixer, colour grading, sharpening, noise reduction and film grain |
| **Presets** | Save your own, share a folder through iCloud Drive, and import presets from LightCraft (`.lcpreset`) or Lightroom (`.xmp`) |
| **Brush** | Up to eight masks per photo, each with its own light and colour settings |
| **Crop** | Common formats, free crop and straightening, or the whole photo on a white square |
| **Export** | JPEG at full size, 2048 px or 1080 px wide, saved to Photos or Files |

Lightroom presets come out close rather than identical, because Adobe does not publish its formulas. The app names any setting it had to skip.

## How it works

Every edit is a set of numbers stored beside a copy of the RAF. The preview and the export share the same rendering code, so the JPEG follows what you saw on screen.

The RAF is decoded into linear Rec.2020, a wide colour space that leaves room for editing. Metal then applies the look, the sliders and the masks on the GPU. Conversion to sRGB for the JPEG comes last.

Apple's decoder is the default. LibRaw is there for comparison, and for files that Apple rejects. The camera look, sliders and grain are ported from [LightCraft](https://github.com/storytold/lightcraft), an open-source photo editor.

## Build it yourself

You need a Mac with Xcode 26 or newer and [Homebrew](https://brew.sh).

```sh
git clone https://github.com/mhm1g11/fuji-editor
cd fuji-editor
brew install xcodegen
xcodegen && open FujiEditor.xcodeproj
```

Pick an iPhone simulator in Xcode and press ⌘R.

To use your own iPhone, first change `PRODUCT_BUNDLE_IDENTIFIER` in `project.yml` to a name of your own and run `xcodegen` again. Then choose your team under Signing & Capabilities. A free Apple account is enough, but the app stops opening after seven days and must be installed again.

Run the tests with `swift test --package-path Packages/EditorKit`. The architecture and the rules for changes are in [CLAUDE.md](CLAUDE.md).

## Credits

Fuji Editor builds on [LightCraft](https://github.com/storytold/lightcraft), used under MIT, and [LibRaw](https://www.libraw.org), used under CDDL-1.0. The full texts are in [THIRD-PARTY-NOTICES.md](THIRD-PARTY-NOTICES.md) and the LibRaw folder.

The project is independent and is not affiliated with or endorsed by Fujifilm, Apple or Adobe. Their product names are used only to describe compatibility.
