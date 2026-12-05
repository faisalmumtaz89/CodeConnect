import Foundation
import Observation

/// User-set preferences that are not secrets and not protocol state.
///
/// Stored properties (not computed `UserDefaults` accessors) so `@Observable`
/// actually sees the writes; the defaults database is written through on each
/// change.
@MainActor
@Observable
public final class AppSettings {
    private enum Key {
        static let diffFontSize = "codeconnect.diff.fontSize"
    }

    private let defaults: UserDefaults

    public var diffFontSize: Double {
        didSet { defaults.set(diffFontSize, forKey: Key.diffFontSize) }
    }

    public static let diffFontRange: ClosedRange<Double> = 9...24

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let storedDiff = defaults.double(forKey: Key.diffFontSize)
        diffFontSize = Self.diffFontRange.contains(storedDiff) ? storedDiff : 12
    }
}
