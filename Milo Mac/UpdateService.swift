import AppKit
import Foundation
import Observation
import Sparkle

/// In-app updates through Sparkle, from this repository's GitHub Releases.
///
/// The feed (`SUFeedURL`, `releases/latest/download/appcast.xml`) and the EdDSA public key
/// (`SUPublicEDKey`) live in `Milo-Mac-Info.plist`. `scripts/release.sh` signs each .dmg with
/// the matching private key (login keychain, Sparkle account `milo-mac`) and uploads
/// `appcast.xml` beside it. Sparkle downloads the .dmg, checks that signature and the
/// Developer ID, swaps the app in place and relaunches it. Same setup as OCR-Selection's.
///
/// One instance for the app (`shared`), started at launch so the daily check is scheduled
/// from then on; the panel's footer and Settings read and drive it.
///
/// The Debug build never starts the updater: the feed serves the Release app, and a Debug
/// build run from DerivedData must not be swapped for it.
@MainActor
@Observable
final class UpdateService {
    static let shared = UpdateService()

    static var isEnabled: Bool {
        #if DEBUG
        false
        #else
        true
        #endif
    }

    /// What the last check found, whoever started it: the silent probe Settings runs when
    /// it appears, the daily scheduled check, or the user's own.
    enum Status: Equatable {
        /// No check has finished yet (and never will in a Debug build).
        case unknown
        case checking
        case upToDate
        /// A newer release is on the feed: its display version ("0.1.6").
        case available(String)
        /// The feed could not be read (offline, GitHub unreachable, bad signature…).
        case failed
    }

    /// Mirrors `SPUUpdater.canCheckForUpdates` (false while a check is already running).
    private(set) var canCheckForUpdates = false

    private(set) var status: Status = .unknown

    var automaticallyChecksForUpdates: Bool {
        get { access(keyPath: \.automaticallyChecksForUpdates); return updater.automaticallyChecksForUpdates }
        set { withMutation(keyPath: \.automaticallyChecksForUpdates) { updater.automaticallyChecksForUpdates = newValue } }
    }

    var automaticallyDownloadsUpdates: Bool {
        get { access(keyPath: \.automaticallyDownloadsUpdates); return updater.automaticallyDownloadsUpdates }
        set { withMutation(keyPath: \.automaticallyDownloadsUpdates) { updater.automaticallyDownloadsUpdates = newValue } }
    }

    /// The installed version as Settings shows it: "0.1.5 (412)". The build number is the
    /// one Sparkle compares, the commit count `scripts/release.sh` stamps on a release.
    var installedVersion: String {
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? "?"
        let build = info?["CFBundleVersion"] as? String ?? "?"
        return "\(version) (\(build))"
    }

    @ObservationIgnored private let userDriverDelegate = UserDriverDelegate()
    @ObservationIgnored private let updaterDelegate = UpdaterDelegate()
    @ObservationIgnored private let controller: SPUStandardUpdaterController
    @ObservationIgnored private var canCheckObservation: NSKeyValueObservation?

    private var updater: SPUUpdater { controller.updater }

    private init() {
        controller = SPUStandardUpdaterController(
            startingUpdater: Self.isEnabled,
            updaterDelegate: updaterDelegate,
            userDriverDelegate: userDriverDelegate
        )
        // KVO delivers on the thread that changed the value, which for Sparkle's updater
        // is the main thread; its `canCheckForUpdates` is main-actor isolated, so it is read
        // inside the assertion too.
        canCheckObservation = controller.updater.observe(\.canCheckForUpdates, options: [.initial, .new]) { [weak self] updater, _ in
            MainActor.assumeIsolated { self?.canCheckForUpdates = updater.canCheckForUpdates }
        }
        updaterDelegate.onStatus = { [weak self] status in self?.status = status }
    }

    /// A check with no window, so Settings can say whether the installed version is the
    /// latest instead of only naming it. The answer lands in `status` through the delegate.
    /// Skipped while another check runs: that one reports to `status` too. Skipped as well
    /// when the user turned automatic checks off: then the app asks the feed only when told
    /// to, and the row keeps its "Check Now" button.
    func checkSilently() {
        guard Self.isEnabled, updater.automaticallyChecksForUpdates, updater.canCheckForUpdates else { return }
        status = .checking
        updater.checkForUpdateInformation()
    }

    /// A check the user asked for: Sparkle shows its window whatever the outcome ("up to
    /// date" included). The app is an accessory, so it is brought forward first, or the
    /// window would open behind the frontmost app.
    func checkForUpdates() {
        guard Self.isEnabled else { return }
        NSLog("🔄 Update check requested by the user")
        NSApp.activate()
        updater.checkForUpdates()
    }
}

/// Turns Sparkle's update cycle into a `UpdateService.Status`. Every kind of check goes
/// through it, so a scheduled check or the user's own keeps Settings current as well.
///
/// `didFindValidUpdate` only notes the version; the cycle's end decides, because Sparkle
/// reports "no update" as an error (`SUNoUpdateError`) and real failures the same way.
@MainActor
private final class UpdaterDelegate: NSObject, SPUUpdaterDelegate {
    var onStatus: ((UpdateService.Status) -> Void)?
    private var foundVersion: String?

    func updater(_ updater: SPUUpdater, didFindValidUpdate item: SUAppcastItem) {
        foundVersion = item.displayVersionString
    }

    func updater(_ updater: SPUUpdater, didFinishUpdateCycleFor updateCheck: SPUUpdateCheck, error: (any Error)?) {
        defer { foundVersion = nil }
        if let error = error as NSError? {
            let noUpdate = error.domain == SUSparkleErrorDomain && error.code == Int(SUError.noUpdateError.rawValue)
            if noUpdate {
                onStatus?(Self.skippedRelease(in: error).map { .available($0) } ?? .upToDate)
            } else if let foundVersion {
                // Found, then e.g. the user cancelled the installation: still there to take.
                onStatus?(.available(foundVersion))
            } else {
                NSLog("⚠️ Update check failed: \(error.localizedDescription)")
                onStatus?(.failed)
            }
        } else if let foundVersion {
            onStatus?(.available(foundVersion))
        } else {
            // Ended with neither an update nor an error (an aborted probe): say nothing
            // rather than leave the spinner of `checkSilently` up for good.
            onStatus?(.unknown)
        }
    }

    /// "No update" also covers a release the user chose to skip, which is still newer than
    /// what is installed: its display version, so the row does not call the app up to date.
    /// A release this Mac cannot run (system too old or too new) is not one to offer.
    private static func skippedRelease(in error: NSError) -> String? {
        guard let latest = error.userInfo[SPULatestAppcastItemFoundKey] as? SUAppcastItem,
              let installed = Bundle.main.infoDictionary?["CFBundleVersion"] as? String
        else { return nil }
        let reason = (error.userInfo[SPUNoUpdateFoundReasonKey] as? NSNumber)
            .flatMap { SPUNoUpdateFoundReason(rawValue: $0.int32Value) }
        let runnable = reason == nil || reason == .unknown || reason == .onLatestVersion
        guard runnable,
              SUStandardVersionComparator.default.compareVersion(latest.versionString, toVersion: installed) == .orderedDescending
        else { return nil }
        return latest.displayVersionString
    }
}

/// A menu-bar app has no Dock icon, so a scheduled update window could open behind the
/// frontmost app. Gentle reminders let Sparkle show it without stealing focus.
private final class UserDriverDelegate: NSObject, SPUStandardUserDriverDelegate {
    var supportsGentleScheduledUpdateReminders: Bool { true }
}
