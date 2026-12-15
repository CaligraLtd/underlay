// A fresh disk has an independent recovery passphrase and a random key.
// Only a user who requests Touch ID keeps the random key after setup.
import AppKit
import LocalAuthentication
import Security

struct DiskCreation {
    let volume = UUID().uuidString.lowercased()
    let key: Data
    let passphrase: Data
    let remember: Bool

    static func problem(_ first: String, _ second: String) -> String? {
        if first.isEmpty { return "" }
        if first.count < 8 { return "Use at least eight characters." }
        if first.utf8.count > 1024 || first.contains("\0") || first.contains(where: \.isNewline) {
            return "Use a single line of up to 1,024 bytes."
        }
        if !first.utf8.elementsEqual(second.utf8) { return second.isEmpty ? "" : "The passphrases don’t match." }
        return nil
    }

    init(passphrase: String, remember: Bool) throws {
        guard DiskCreation.problem(passphrase, passphrase) == nil else { throw CocoaError(.validationMissingMandatoryProperty) }
        var bytes = Data(count: 64)
        let result = bytes.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, 64, $0.baseAddress!) }
        guard result == errSecSuccess else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(result)) }
        self.key = bytes
        self.passphrase = Data(passphrase.utf8)
        self.remember = remember
    }
}

final class DiskLock {
    static let shared = DiskLock()
    private weak var process: Process?
    private var firstBoot: (volume: String, key: Data)?
    private var nextAttempt = 1
    private var prompted = false
    private static let service = "io.github.seg6.underlay.disk"

    private static func query(_ volume: String) -> [CFString: Any] {
        [kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecAttrAccount: volume]
    }

    static func key(for volume: String) -> Data? {
        var q = query(volume)
        q[kSecReturnData] = true
        q[kSecMatchLimit] = kSecMatchLimitOne
        var out: CFTypeRef?
        return SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess ? out as? Data : nil
    }

    static var touchAvailable: Bool {
        let context = LAContext()
        return context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: nil)
    }

    static func hasKey(_ volume: String) -> Bool {
        SecItemCopyMatching(query(volume) as CFDictionary, nil) == errSecSuccess
    }

    static func forget(_ volume: String) {
        SecItemDelete(query(volume) as CFDictionary)
    }

    func created(_ creation: DiskCreation) {
        firstBoot = (creation.volume, creation.key)
        guard creation.remember else { return }
        var q = DiskLock.query(creation.volume)
        q[kSecValueData] = creation.key
        q[kSecAttrLabel] = "Underlay disk key"
        if SecItemAdd(q as CFDictionary, nil) != errSecSuccess {
            let alert = NSAlert()
            alert.messageText = "Couldn’t save the disk key"
            alert.informativeText = "Your disk is encrypted. Use your disk passphrase at the next start."
            alert.runModal()
        }
    }

    func begin(_ vm: Process?) {
        process = vm
        nextAttempt = 1
        prompted = false
        if vm == nil { firstBoot = nil }
    }

    func asked(_ fields: [String]) {
        guard fields.count == 4, let vm = process, vm.isRunning,
              let volume = Machines.current.encryptedVolume, fields[2] == volume,
              fields[1] == "unlock", let attempt = Int(fields[3]),
              attempt == nextAttempt, attempt <= 5 else { return }
        nextAttempt += 1
        let answer = { [weak self] (data: Data?) in
            guard self?.process === vm, vm.isRunning else { return }
            let keys = data.map { [$0.map { String(format: "%02x", $0) }.joined()] } ?? []
            Bridge.post("disk-keys", [fields[0]] + keys)
        }
        if attempt == 1, let first = firstBoot, first.volume == volume {
            firstBoot = nil
            answer(first.key)
            return
        }
        let prompt = { [weak self] in
            guard let self, process === vm, vm.isRunning else { return }
            let pass = passphrase(again: prompted)
            prompted = true
            answer(pass)
        }
        if attempt == 1, DiskLock.hasKey(volume) {
            touch { [weak self] ok in
                guard self?.process === vm, vm.isRunning else { return }
                if ok, let key = DiskLock.key(for: volume) { answer(key) } else { prompt() }
            }
        } else {
            prompt()
        }
    }

    /// A finger, for the keychain's key. No sensor, none enrolled, or the
    /// prompt dismissed: no.
    private func touch(_ done: @escaping (Bool) -> Void) {
        let context = LAContext()
        context.localizedFallbackTitle = ""
        guard context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: nil) else { return done(false) }
        NSApp.activate(ignoringOtherApps: true)
        context.evaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, localizedReason: "unlock Linux's disk") { ok, _ in
            DispatchQueue.main.async { done(ok) }
        }
    }

    private func passphrase(again: Bool) -> Data? {
        let alert = NSAlert()
        alert.messageText = again ? "Wrong passphrase" : "The disk is locked"
        alert.informativeText = "Enter the passphrase for this machine's disk."
        let field = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
        alert.accessoryView = field
        alert.addButton(withTitle: "Unlock")
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = field
        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertFirstButtonReturn, !field.stringValue.isEmpty else { return nil }
        return Data(field.stringValue.utf8)
    }
}
