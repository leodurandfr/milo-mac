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

    /// Mirrors `SPUUpdater.canCheckForUpdates` (false while a check is already running).
    private(set) var canCheckForUpdates = false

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
    @ObservationIgnored private let controller: SPUStandardUpdaterController
    @ObservationIgnored private var canCheckObservation: NSKeyValueObservation?

    private var updater: SPUUpdater { controller.updater }

    private init() {
        controller = SPUStandardUpdaterController(
            startingUpdater: Self.isEnabled,
            updaterDelegate: nil,
            userDriverDelegate: userDriverDelegate
        )
        // KVO delivers on the thread that changed the value, which for Sparkle's updater
        // is the main thread; its `canCheckForUpdates` is main-actor isolated, so it is read
        // inside the assertion too.
        canCheckObservation = controller.updater.observe(\.canCheckForUpdates, options: [.initial, .new]) { [weak self] updater, _ in
            MainActor.assumeIsolated { self?.canCheckForUpdates = updater.canCheckForUpdates }
        }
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

/// A menu-bar app has no Dock icon, so a scheduled update window could open behind the
/// frontmost app. Gentle reminders let Sparkle show it without stealing focus.
private final class UserDriverDelegate: NSObject, SPUStandardUserDriverDelegate {
    var supportsGentleScheduledUpdateReminders: Bool { true }
}
