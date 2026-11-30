import Foundation
import CoreAudio
import Security

/// The "iMac Microphone (DuoDisplay)" audio device (Plugins/DuoDisplayMic, a loopback HAL driver).
/// The app plays the iMac microphone into its output side; apps record it from its input side.
enum VirtualMic {
    static let deviceUID = "DuoDisplayMic_UID"
    static let driverName = "DuoDisplayMic.driver"
    static let installPath = "/Library/Audio/Plug-Ins/HAL/" + driverName
    private static let clientsSelector = fourCharCode("ddcl")

    static var bundledDriver: URL? {
        let url = Bundle.main.bundleURL.appendingPathComponent("Contents/Resources/" + driverName)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    static var device: AudioObjectID? { CA.device(uid: deviceUID) }

    /// The installed driver differs from the one inside this app (e.g. after an update).
    static var needsUpdate: Bool {
        guard let bundled = bundledDriver else { return false }
        let a = bundled.appendingPathComponent("Contents/MacOS/DuoDisplayMic")
        let b = URL(fileURLWithPath: installPath).appendingPathComponent("Contents/MacOS/DuoDisplayMic")
        guard let x = try? Data(contentsOf: a), let y = try? Data(contentsOf: b) else { return true }
        return x != y
    }

    /// Process IDs of other apps that are recording from the virtual microphone right now.
    static func otherClients(of device: AudioObjectID) -> [pid_t] {
        var addr = CA.address(clientsSelector)
        var value: Unmanaged<CFPropertyList>?
        var size = UInt32(MemoryLayout<Unmanaged<CFPropertyList>?>.size)
        guard AudioObjectGetPropertyData(device, &addr, 0, nil, &size, &value) == noErr, let value else { return [] }
        let pids = (value.takeRetainedValue() as? [NSNumber])?.map { pid_t($0.int32Value) } ?? []
        let own = getpid()
        return pids.filter { $0 != own }
    }

    /// Copies the driver to /Library/Audio/Plug-Ins/HAL and restarts Core Audio.
    /// macOS shows its own administrator password prompt.
    ///
    /// The driver runs inside coreaudiod, so only the driver this very app was built with may be
    /// installed. As root, the whole app is first copied into a folder only root can write to and
    /// checked there against the running app's code signature (which seals the driver); the driver
    /// is then taken from that checked copy. A driver swapped inside the app bundle (before or while
    /// the password prompt is open) fails the check instead of being installed.
    static func install(completion: @escaping (String?) -> Void) {
        guard bundledDriver != nil else {
            completion("The driver is missing from the app. Rebuild with build.sh.")
            return
        }
        guard let requirement = runningAppRequirement() else {
            completion("DuoDisplay can’t verify its own code signature, so it won’t install the driver. Reinstall or rebuild the app.")
            return
        }
        func quoted(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }
        let copy = "\"$T\"/DuoDisplay.app"
        let checkFailed = "The microphone driver in DuoDisplay failed the signature check and was not installed. Reinstall DuoDisplay."
        let shell = [
            "T=$(/usr/bin/mktemp -d /private/tmp/duodisplay-mic.XXXXXX) || exit 1",
            "if /usr/bin/ditto \(quoted(Bundle.main.bundlePath)) \(copy)"
                + " && /usr/bin/codesign --verify --deep --strict -R \(quoted("=" + requirement)) \(copy) >/dev/null 2>&1; then"
                + " mkdir -p /Library/Audio/Plug-Ins/HAL && rm -rf \(quoted(installPath))"
                + " && cp -R \(copy)/Contents/Resources/\(driverName) \(quoted(installPath))"
                + " && chown -R root:wheel \(quoted(installPath)) && rc=0 || rc=1;"
                + " else echo \(quoted(checkFailed)) >&2; rc=2; fi",
            "rm -rf \"$T\"",
            "[ $rc = 0 ] || exit $rc",
            "xattr -dr com.apple.quarantine \(quoted(installPath)) 2>/dev/null",
            "killall coreaudiod",
        ].joined(separator: "; ")
        let script = "do shell script \"\(shell.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\""))\" with administrator privileges with prompt \"DuoDisplay wants to install the virtual iMac Microphone.\""
        DispatchQueue.global(qos: .userInitiated).async {
            var error: NSDictionary?
            NSAppleScript(source: script)?.executeAndReturnError(&error)
            let message = error.map { ($0[NSAppleScript.errorMessage] as? String) ?? "Installation failed" }
            DispatchQueue.main.async { completion(message) }
        }
    }

    /// Designated requirement of the running app, once the copy on disk was found to be exactly the
    /// code that is running (the kernel's view); nil if the app is unsigned or was modified.
    static func runningAppRequirement() -> String? {
        var code: SecCode?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code else { return nil }
        var staticCode: SecStaticCode?
        guard SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode else { return nil }
        var requirement: SecRequirement?
        guard SecCodeCopyDesignatedRequirement(staticCode, [], &requirement) == errSecSuccess, let requirement,
              SecCodeCheckValidity(code, [], requirement) == errSecSuccess else { return nil }
        var text: CFString?
        guard SecRequirementCopyString(requirement, [], &text) == errSecSuccess, let text else { return nil }
        return text as String
    }
}
