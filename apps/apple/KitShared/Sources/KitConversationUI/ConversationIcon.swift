import Foundation
import SwiftUI

/// A Phosphor icon that conversation views draw, Regular weight, from this
/// module's asset catalog. An icon lives here once a shared view uses it,
/// and an app that draws the same icon elsewhere loads it from ``bundle``,
/// so each icon has one copy.
public enum ConversationIcon: String, CaseIterable, Sendable {
    case arrowElbowDownLeft = "arrow-elbow-down-left"
    case arrowRight = "arrow-right"
    case arrowUp = "arrow-up"
    case arrowUpRight = "arrow-up-right"
    case arrowsLeftRight = "arrows-left-right"
    case arrowsOutSimple = "arrows-out-simple"
    case caretDown = "caret-down"
    case caretLeft = "caret-left"
    case caretRight = "caret-right"
    case caretUp = "caret-up"
    case chatCircle = "chat-circle"
    case chatCircleDots = "chat-circle-dots"
    case check
    case copy
    case dotsThree = "dots-three"
    case file
    case filePlus = "file-plus"
    case files
    case folder
    case image
    case info
    case lightbulb
    case magnifyingGlass = "magnifying-glass"
    case minus
    case note
    case notePencil = "note-pencil"
    case pencilSimple = "pencil-simple"
    case plug
    case plugsConnected = "plugs-connected"
    case plus
    case plusSquare = "plus-square"
    case prohibit
    case question
    case robot
    case sparkle
    case stack
    case stop
    case terminalWindow = "terminal-window"
    case timer
    case trash
    case warning
    case warningCircle = "warning-circle"
    case warningOctagon = "warning-octagon"
    case wrench
    case x

    /// The bundle whose asset catalog holds the icons, named by raw value.
    public static var bundle: Bundle { .module }

    /// The icon as a template image, colored by the foreground style.
    public var image: Image {
        Image(rawValue, bundle: .module).renderingMode(.template)
    }
}
