import Foundation

struct KnotBarVisibilityPolicy: Equatable, Sendable {
    let allowed: Set<String>
    let hidden: Set<String>
    private let ownBundleIdentifier: String

    init(runningBundleIdentifiers: Set<String>, hidden: Set<String>, ownBundleIdentifier: String) {
        self.ownBundleIdentifier = ownBundleIdentifier
        self.hidden = Set(hidden.filter {
            $0 != ownBundleIdentifier && !$0.hasPrefix("com.apple.")
        })
        allowed = runningBundleIdentifiers.subtracting(self.hidden)
            .union([ownBundleIdentifier, "com.apple.systemuiserver"])
    }

    /// AX may report an item half-way across the chevron during layout.
    /// A bundle can have multiple icons and the system hides all of them.
    static func hiddenBundles(in groups: [(String, CGRect)], boundaryX: CGFloat) -> Set<String> {
        var left = Set<String>()
        var visible = Set<String>()
        for (bundleID, frame) in groups {
            // Allow one point for rounding between adjacent status items.
            if !frame.isEmpty, frame.minX < boundaryX - 1, frame.maxX <= boundaryX + 1 {
                left.insert(bundleID)
            } else {
                visible.insert(bundleID)
            }
        }
        return left.subtracting(visible)
    }

    func updatingRunningApplications(
        _ bundleIdentifiers: Set<String>,
        newlyHidden: Set<String> = []
    ) -> Self {
        Self(
            runningBundleIdentifiers: bundleIdentifiers,
            // Hidden groups disappear from the collapsed accessibility tree.
            // Merge newly observed items without forgetting earlier placement.
            hidden: hidden.union(newlyHidden),
            ownBundleIdentifier: ownBundleIdentifier
        )
    }
}
