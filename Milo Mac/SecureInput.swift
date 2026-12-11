import AppKit
import Carbon.HIToolbox
import IOKit

/// Secure Input: while any app holds it (a focused password field, Terminal's "Secure
/// Keyboard Entry", a password manager…), macOS stops delivering keystrokes to every
/// other process's event tap. The ⌥↑/↓ tap is then deaf — with the permission granted,
/// the setting on and Milō connected — and nothing in the app would otherwise say why.
enum SecureInput {
    /// Who is blocking the shortcuts right now, or `nil` when nothing is.
    struct Holder: Equatable {
        /// The holding app's name, when it can be resolved.
        let appName: String?
    }

    /// Read live: Secure Input comes and goes with the focus of other apps.
    ///
    /// `IsSecureEventInputEnabled()` is the public test. The holder's PID is not public:
    /// it is the `kCGSSessionSecureInputPID` key of the console session in the IORegistry,
    /// which is what shortcut utilities read too. If that key ever disappears, the warning
    /// stays, just without a name.
    @MainActor
    static func currentHolder() -> Holder? {
        guard IsSecureEventInputEnabled() else { return nil }

        guard let pid = holderPID() else { return Holder(appName: nil) }
        // Milō never holds it (no secure field), but if it ever did, the tap would not be
        // blocked for us — no warning to show.
        if pid == ProcessInfo.processInfo.processIdentifier { return nil }

        let name = NSRunningApplication(processIdentifier: pid)?.localizedName
        return Holder(appName: name)
    }

    private static func holderPID() -> pid_t? {
        // The registry's root entry, not "IOService:/": `IOConsoleUsers` lives on the root
        // (verified — looked up on "IOService:/" it comes back nil).
        let root = IORegistryGetRootEntry(kIOMainPortDefault)
        guard root != 0 else { return nil }
        defer { IOObjectRelease(root) }

        guard let users = IORegistryEntryCreateCFProperty(
            root, "IOConsoleUsers" as CFString, kCFAllocatorDefault, 0
        )?.takeRetainedValue() as? [[String: Any]] else { return nil }

        for user in users {
            if let pid = (user["kCGSSessionSecureInputPID"] as? NSNumber)?.int32Value, pid > 0 {
                return pid
            }
        }
        return nil
    }
}
