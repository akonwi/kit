// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Kit",
    platforms: [.macOS(.v15)],
    products: [
        .executable(name: "Kit", targets: ["Kit"]),
        .library(name: "KitTerminal", targets: ["KitTerminal"])
    ],
    dependencies: [
        .package(path: "../apple/KitShared"),
        .package(path: "Vendor/CodeEditTextView"),
        .package(url: "https://github.com/swiftlang/swift-markdown.git", exact: "0.8.0"),
        // Its 0.25.0 tag was deleted upstream; pinned to the commit it named.
        .package(url: "https://github.com/ChimeHQ/SwiftTreeSitter.git", revision: "08ef81eb8620617b55b08868126707ad72bf754f"),
        .package(path: "Vendor/CodeEditSourceEditor"),
        .package(url: "https://github.com/CodeEditApp/CodeEditLanguages.git", exact: "0.1.20"),
        .package(url: "https://github.com/apple/swift-openapi-runtime.git", exact: "1.12.1"),
        .package(url: "https://github.com/apple/swift-http-types.git", exact: "1.8.0"),
        .package(url: "https://github.com/sparkle-project/Sparkle.git", exact: "2.10.1")
    ],
    targets: [
        // The terminal: libghostty-vt's grid, the view that draws it, and the
        // PTYs and logs that feed it. It takes its colors and font from the app.
        .target(name: "KitTerminal", dependencies: [
            "GhosttyVt", .product(name: "KitClient", package: "KitShared")
        ]),
        .executableTarget(name: "Kit", dependencies: [
            .product(name: "KitStreamingMarkdown", package: "KitShared"),
            .product(name: "CodeEditTextView", package: "CodeEditTextView"),
            .product(name: "Markdown", package: "swift-markdown"),
            .product(name: "SwiftTreeSitter", package: "SwiftTreeSitter"),
            .product(name: "CodeEditSourceEditor", package: "CodeEditSourceEditor"),
            .product(name: "CodeEditLanguages", package: "CodeEditLanguages"),
            .product(name: "OpenAPIRuntime", package: "swift-openapi-runtime"),
            .product(name: "HTTPTypes", package: "swift-http-types"),
            .product(name: "HTTPTypesFoundation", package: "swift-http-types"),
            "KitTerminal",
            .product(name: "KitClient", package: "KitShared"),
            .product(name: "KitMermaid", package: "KitShared"),
            .product(name: "KitMermaidScene", package: "KitShared"),
            .product(name: "KitFigures", package: "KitShared"),
            .product(name: "KitTranscript", package: "KitShared"),
            .product(name: "KitPresentation", package: "KitShared"),
            .product(name: "KitHighlighting", package: "KitShared"),
            .product(name: "KitArdGrammar", package: "KitShared"),
            .product(name: "KitDictation", package: "KitShared"),
            .product(name: "KitConversationUI", package: "KitShared"),
            .product(name: "Sparkle", package: "Sparkle")
        ], resources: [.process("Resources")],
        linkerSettings: [
            // Sparkle.framework is embedded in Contents/Frameworks.
            .unsafeFlags(["-Xlinker", "-rpath", "-Xlinker", "@executable_path/../Frameworks"]),
            .linkedFramework("Carbon"),
            .linkedFramework("CoreText"),
            .linkedFramework("CoreVideo"),
            .linkedFramework("IOSurface"),
            .linkedFramework("Metal"),
            .linkedFramework("QuartzCore"),
            .linkedFramework("UserNotifications"),
            .linkedLibrary("c++")
        ]),
        // libghostty-vt, built as a dynamic framework by script/build_ghosttyvt.sh
        // at a pinned Ghostty commit.
        .binaryTarget(name: "GhosttyVt", path: "Vendor/GhosttyVt/GhosttyVt.xcframework"),
        .testTarget(name: "KitTests", dependencies: [
            "Kit", "KitTerminal", .product(name: "KitStreamingMarkdown", package: "KitShared"),
            .product(name: "KitClient", package: "KitShared"),
            .product(name: "KitMermaid", package: "KitShared"),
            .product(name: "KitMermaidScene", package: "KitShared"),
            .product(name: "KitFigures", package: "KitShared"),
            .product(name: "KitTranscript", package: "KitShared"),
            .product(name: "KitPresentation", package: "KitShared"),
            .product(name: "KitHighlighting", package: "KitShared"),
            .product(name: "KitDictation", package: "KitShared"),
            .product(name: "KitConversationUI", package: "KitShared")
        ]),
        .testTarget(name: "KitTerminalTests", dependencies: [
            "KitTerminal", .product(name: "KitClient", package: "KitShared")
        ])
    ]
)
