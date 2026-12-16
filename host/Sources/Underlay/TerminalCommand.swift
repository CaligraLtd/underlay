import Foundation

/// A Mac-wide link. Never remove an existing file or follow another
/// program's link, even when installing with administrator privileges.
struct TerminalCommand {
    enum Status { case available, installed, occupied }

    let executable: URL
    let link: URL

    var status: Status {
        let fm = FileManager.default
        if let target = try? fm.destinationOfSymbolicLink(atPath: link.path) {
            return target == executable.path ? .installed : .occupied
        }
        return fm.fileExists(atPath: link.path) ? .occupied : .available
    }

    /// The caller checks status after cancellation as well as success.
    func install() -> String? {
        let fm = FileManager.default
        switch status {
        case .installed: return nil
        case .occupied: return "Another file already exists at \(link.path)."
        case .available: break
        }
        guard fm.isExecutableFile(atPath: executable.path) else {
            return "The \(link.lastPathComponent) command is missing from this copy of \(BrandConfig.current.resolvedAppName)."
        }
        let dir = link.deletingLastPathComponent()
        if fm.isWritableFile(atPath: dir.path) {
            do {
                try fm.createSymbolicLink(at: link, withDestinationURL: executable)
                return nil
            } catch {
                return error.localizedDescription
            }
        }

        // Paths in single quotes for the shell, the whole in double for AppleScript.
        let quote = { (s: String) in "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }
        let destination = quote(link.path)
        let shell = "/bin/mkdir -p \(quote(dir.path)) && test ! -d \(destination) && /bin/ln -sh \(quote(executable.path)) \(destination)"
        let source = "do shell script \"\(shell.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\""))\" with administrator privileges"
        var failure: NSDictionary?
        NSAppleScript(source: source)?.executeAndReturnError(&failure)
        guard let failure else { return status == .installed ? nil : "Couldn’t install the command." }
        // Cancelled at the password: not a failure to report.
        if (failure[NSAppleScript.errorNumber] as? Int) == -128 { return nil }
        return failure[NSAppleScript.errorMessage] as? String ?? "Couldn’t install the command."
    }
}
