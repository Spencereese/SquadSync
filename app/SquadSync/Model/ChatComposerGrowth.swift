import Foundation

/// How tall the chat composer's text field may grow. Standard sizes grow to five
/// lines and then scroll inside the field. At accessibility sizes the field stays
/// compact (two lines, then it scrolls) so the message list keeps most of the
/// screen: PR53's large-text header test needs the list to stay tall.
enum ChatComposerGrowth {
    static let standardLines = 5
    static let accessibilityLines = 2

    static func maxLines(accessibilitySize: Bool) -> Int {
        accessibilitySize ? accessibilityLines : standardLines
    }

    /// The tallest the field row may be: that many lines of body text plus the
    /// text field's own padding. `lineHeight` is one scaled body line.
    static func heightCap(lineHeight: Double, accessibilitySize: Bool, chrome: Double = 24) -> Double {
        lineHeight * Double(maxLines(accessibilitySize: accessibilitySize)) + chrome
    }

    /// The smallest the row goes: the 44 pt hit size of the buttons beside it,
    /// so the field and the buttons line up when there is one line.
    static let minimumRowHeight: Double = 44
}
