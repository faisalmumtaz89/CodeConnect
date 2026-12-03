import Foundation

/// A file the Mac app installs from its bundle (Installer.swift), and whether the copy installed is still the one it
/// carries: byte for byte, as a version string can't tell when only one of the files it ships changed.
public enum InstalledCopy {
    /// Whether `installed` holds exactly `bundled`'s bytes. A file that can't be read matches nothing.
    public static func matches(_ installed: URL, bundled: URL) -> Bool {
        guard let installed = try? Data(contentsOf: installed), let bundled = try? Data(contentsOf: bundled) else {
            return false
        }
        return installed == bundled
    }
}
