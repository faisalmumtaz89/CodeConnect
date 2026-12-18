import Foundation
import Sparkle

@testable import CodeConnect

/// Settings says when Sparkle last checked (`Updates.lastChecked`). A daily check that finds an update and downloads it to
/// install on quit is one, though Sparkle never finishes that check's cycle; a check that failed is not one. Settings
/// says Up to date only when the last check found nothing newer: while what it found downloads, or once that download
/// failed, it names the version found. It says when as the app's sentences do ("2m ago").
@main
struct UpdateChecked {
    @MainActor static func main() {
        if let failure = check() {
            FileHandle.standardError.write(Data("FAIL: \(failure)\n".utf8))
            exit(1)
        }
        print("PASS: a check that found an update is the last check, a failed check is not, and Up to date means nothing newer, else Settings names what was found")
    }

    @MainActor static func check() -> String? {
        let defaults = UserDefaults.standard
        // The last check that found nothing newer, 12-12 11:28 UTC, and the daily check that found 0.19.71, 12-16 19:48.
        let nothingNewer = Date(timeIntervalSince1970: 1_797_074_880)
        let found = Date(timeIntervalSince1970: 1_797_450_480)
        defaults.set(nothingNewer, forKey: "updates.lastChecked")
        defaults.set(found, forKey: "SULastCheckTime")
        let updates = Updates()
        let updater = SPUUpdater(hostBundle: .main, applicationBundle: .main, userDriver: updates, delegate: updates)
        guard updater.lastUpdateCheckDate == found else {
            return "Sparkle reads its last check as \(String(describing: updater.lastUpdateCheckDate)), not \(found)"
        }
        // What Sparkle calls, as it calls it: each method only when the delegate has it.
        let sparkle: any SPUUpdaterDelegate = updates

        let unread = NSError(domain: SUSparkleErrorDomain, code: Int(SUError.appcastError.rawValue))
        sparkle.updater?(updater, didFinishUpdateCycleFor: .updatesInBackground, error: unread)
        if defaults.object(forKey: "updates.lastChecked") as? Date != nothingNewer {
            return "a check that could not read the appcast was kept as the last check"
        }

        let enclosure = ["url": "https://example.invalid/CodeConnect.zip", "sparkle:version": "1971", "sparkle:shortVersionString": "0.19.71"]
        guard let item = SUAppcastItem(dictionary: ["enclosure": enclosure]) else { return "the appcast item could not be made" }
        // A check finds 0.19.71; it downloads, its download fails and says nothing, and the next check finds nothing newer.
        let now = found.addingTimeInterval(120)
        sparkle.updater?(updater, didFindValidUpdate: item)
        if Updates.checkedLine(updates, at: now) != "Checked 2m ago and found 0.19.71; CodeConnect also checks once a day on its own." {
            return "while 0.19.71 downloads Settings says \(Updates.checkedLine(updates, at: now))"
        }
        let unfetched = NSError(domain: SUSparkleErrorDomain, code: Int(SUError.downloadError.rawValue))
        sparkle.updater?(updater, didFinishUpdateCycleFor: .updatesInBackground, error: unfetched)
        if updates.card != nil || !Updates.checkedLine(updates, at: now).hasPrefix("Checked 2m ago and found 0.19.71;") {
            return "once 0.19.71's download failed Settings says \(Updates.checkedLine(updates, at: now))"
        }
        let none = NSError(domain: SUSparkleErrorDomain, code: Int(SUError.noUpdateError.rawValue))
        sparkle.updater?(updater, didFinishUpdateCycleFor: .updatesInBackground, error: none)
        if !Updates.checkedLine(updates, at: now).hasPrefix("Up to date. Checked 2m ago;") {
            return "after a check that found nothing newer Settings says \(Updates.checkedLine(updates, at: now))"
        }

        sparkle.updater?(updater, didFindValidUpdate: item)
        _ = sparkle.updater?(updater, willInstallUpdateOnQuit: item, immediateInstallationBlock: {})
        if updates.card != .ready("0.19.71") { return "the downloaded update is not ready: \(String(describing: updates.card))" }
        let kept = defaults.object(forKey: "updates.lastChecked") as? Date
        if kept != found || updates.lastChecked != found {
            return "the check that found 0.19.71 at \(found) is not the last check: Settings reads \(String(describing: updates.lastChecked)), "
                + "the app keeps \(String(describing: kept))"
        }
        return nil
    }
}
