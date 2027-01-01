// swift-tools-version: 6.0
import PackageDescription

// Code shared by Kit's Apple clients: the macOS app (apps/macos) and the
// iOS app (apps/ios). It holds no AppKit or UIKit code. Its SwiftUI views are
// in KitConversationUI, which doesn't depend on KitClient (ADR 0073).
let package = Package(
    name: "KitShared",
    platforms: [.macOS(.v15), .iOS(.v18)],
    products: [
        .library(name: "KitClient", targets: ["KitClient"]),
        .library(name: "KitMermaid", targets: ["KitMermaid"]),
        .library(name: "KitMermaidScene", targets: ["KitMermaidScene"]),
        .library(name: "KitFigures", targets: ["KitFigures"]),
        .library(name: "KitStreamingMarkdown", targets: ["KitStreamingMarkdown"]),
        .library(name: "KitTranscript", targets: ["KitTranscript"]),
        .library(name: "KitPresentation", targets: ["KitPresentation"]),
        .library(name: "KitHighlighting", targets: ["KitHighlighting"]),
        .library(name: "KitArdGrammar", targets: ["KitArdGrammar"]),
        .library(name: "KitDictation", targets: ["KitDictation"]),
        .library(name: "KitConversationUI", targets: ["KitConversationUI"])
    ],
    dependencies: [
        .package(url: "https://github.com/apple/swift-openapi-generator.git", exact: "1.13.1"),
        .package(url: "https://github.com/apple/swift-openapi-runtime.git", exact: "1.12.1"),
        .package(url: "https://github.com/apple/swift-http-types.git", exact: "1.8.0"),
        .package(url: "https://github.com/swiftlang/swift-markdown.git", exact: "0.8.0"),
        // Its 0.25.0 tag was deleted upstream; pinned to the commit it named.
        .package(url: "https://github.com/ChimeHQ/SwiftTreeSitter.git", revision: "08ef81eb8620617b55b08868126707ad72bf754f"),
        // Untagged: pinned to the commit that added its Swift package.
        .package(url: "https://github.com/akonwi/tree-sitter-ard.git", revision: "a3fd3a3dc1164bc654aa3c02acc975845da77d36")
    ],
    targets: [
        // The session client: the generated OpenAPI transport and the
        // projections both apps build on. The server stays authoritative.
        .target(name: "KitClient", dependencies: [
            .product(name: "OpenAPIRuntime", package: "swift-openapi-runtime"),
            .product(name: "HTTPTypes", package: "swift-http-types"),
            .product(name: "HTTPTypesFoundation", package: "swift-http-types")
        ], exclude: ["openapi-generator-config.yaml"]),
        // Kit's Mermaid parsers and annotation text, ported from the terminal
        // client's (ADR 0046).
        .target(name: "KitMermaid"),
        // Mermaid diagrams laid out as graphics of shapes, curves and text,
        // the geometry both apps draw from (ADR 0092). Each app supplies its
        // own fonts and colors. It also holds what both share for annotating a diagram's parts:
        // where a part is drawn, Annotate mode, and the waiting comments.
        .target(name: "KitMermaidScene", dependencies: ["KitMermaid"]),
        // Kit's data figures, ported from the terminal client's (ADR 0054).
        .target(name: "KitFigures"),
        // What a transcript shows, apart from how a platform draws it: the
        // Markdown projection, which links only what the app's MarkdownLinks
        // say. It doesn't depend on KitClient (ADR 0073).
        .target(name: "KitStreamingMarkdown", dependencies: ["KitTranscript", "KitFigures"]),
        .target(name: "KitTranscript", dependencies: [
            "KitMermaid", "KitFigures",
            .product(name: "Markdown", package: "swift-markdown")
        ]),
        // How Kit presents its own transcript: its tools' rows, session
        // mentions, tool group activity, Kit's Markdown links to files and
        // sessions, and its interaction requests. Built on KitClient's
        // models; it makes the view models KitConversationUI draws.
        .target(name: "KitPresentation", dependencies: ["KitClient", "KitTranscript", "KitConversationUI", "KitStreamingMarkdown"]),
        // Code highlighting with tree-sitter. Each app supplies the grammars
        // it bundles through `SyntaxGrammars`.
        .target(name: "KitHighlighting", dependencies: [
            .product(name: "SwiftTreeSitter", package: "SwiftTreeSitter")
        ]),
        // Ard's grammar from tree-sitter-ard, which both apps bundle. Apart
        // from KitHighlighting so only the apps that color Ard link it.
        .target(name: "KitArdGrammar", dependencies: [
            "KitHighlighting",
            .product(name: "SwiftTreeSitter", package: "SwiftTreeSitter"),
            .product(name: "TreeSitterArd", package: "tree-sitter-ard")
        ]),
        // Dictation with the device's microphone and speech model. Its types
        // need iOS 26 or macOS 26 and are marked so; the package's minimums
        // stay where they are.
        .target(name: "KitDictation"),
        // Conversation views any Swift app can use: they take view models, a
        // ConversationTheme and Phosphor icons, never KitClient's types, so an
        // app feeds them from its own API (ADR 0073).
        .target(name: "KitConversationUI", dependencies: ["KitFigures"], resources: [.process("Resources")]),
        // The Mermaid parsers and graphical layout, apart from either app.
        .testTarget(name: "KitMermaidTests", dependencies: ["KitMermaid", "KitMermaidScene"]),
        // Tests of the shared modules that need no app host.
        .testTarget(name: "KitConversationUITests", dependencies: ["KitConversationUI", "KitFigures"]),
        .testTarget(name: "KitFiguresTests", dependencies: ["KitFigures"]),
        .testTarget(name: "KitClientTests", dependencies: ["KitClient"]),
        .testTarget(name: "KitTranscriptTests", dependencies: ["KitTranscript"])
    ]
)
