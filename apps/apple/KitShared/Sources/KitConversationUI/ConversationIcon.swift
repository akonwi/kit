import Foundation
import SwiftUI

/// A Phosphor icon that conversation views draw, Regular weight, from this
/// module's asset catalog. An icon lives here once a shared view uses it,
/// and an app that draws the same icon elsewhere loads it from ``bundle``,
/// so each icon has one copy.
public enum ConversationIcon: String, CaseIterable, Sendable {
    case arrowRight = "arrow-right"
    case check
    case x

    /// The bundle whose asset catalog holds the icons, named by raw value.
    public static var bundle: Bundle { .module }

    /// The icon as a template image, colored by the foreground style.
    public var image: Image {
        Image(rawValue, bundle: .module).renderingMode(.template)
    }
}
