// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "EditorKit",
    platforms: [.iOS("26.0"), .macOS("14.0")],
    products: [.library(name: "EditorKit", targets: ["EditModel", "RawDecoding", "RenderEngine", "Exporting", "Presets"])],
    targets: [
        .target(name: "EditModel"),
        .target(
            name: "CLibRaw",
            exclude: [
                // Stand-ins for left-out stages. Including them gives duplicate symbols.
                "LibRaw/src/postprocessing/postprocessing_ph.cpp",
                "LibRaw/src/preprocessing/preprocessing_ph.cpp",
                "LibRaw/src/write/write_ph.cpp",
                "LibRaw/LICENSE.CDDL", "LibRaw/LICENSE.LGPL", "LibRaw/COPYRIGHT", "LibRaw/VERSION.txt",
            ],
            sources: ["LibRaw/src", "shim"],
            publicHeadersPath: "include",
            cxxSettings: [
                .headerSearchPath("LibRaw"),
                .define("LIBRAW_NODLL"),
                .unsafeFlags(["-O2"], .when(configuration: .debug)),
            ]
        ),
        .target(name: "RawDecoding", dependencies: ["CLibRaw"]),
        // The camera look and the slider models, ported from LightCraft.
        .target(name: "CLook", cxxSettings: [.unsafeFlags(["-O2"], .when(configuration: .debug))]),
        .target(name: "RenderEngine", dependencies: ["EditModel", "CLook"]),
        .target(name: "Exporting", dependencies: ["EditModel", "RenderEngine"]),
        .target(name: "Presets", dependencies: ["EditModel"]),
        .testTarget(name: "EditorKitTests", dependencies: ["EditModel", "CLibRaw", "RawDecoding", "RenderEngine", "Exporting", "Presets"]),
    ],
    cxxLanguageStandard: .cxx17
)
