import Foundation

/// An explicit per-user option when the macOS login item lookup stalls.
/// launchd reads the file at the next GUI login. Never load it into the live session.
struct LoginAgent: Sendable {
    let directory: URL
    let application: URL

    static var current: Self? {
        guard let library = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask).first,
              Bundle.main.bundleURL.pathExtension == "app"
        else { return nil }
        return Self(directory: library.appending(path: "LaunchAgents"), application: Bundle.main.bundleURL)
    }

    private static let label = "dev.ricalexm.coderdesktop.open-at-login"
    var file: URL { directory.appending(path: Self.label + ".plist") }

    private var job: NSDictionary {
        [
            "Label": Self.label,
            "ProgramArguments": ["/usr/bin/open", "-g", "-a", application.path],
            "RunAtLoad": true,
            "LimitLoadToSessionType": "Aqua",
        ]
    }

    func isConfigured() throws -> Bool {
        let manager = FileManager.default
        let attributes: [FileAttributeKey: Any]
        do {
            attributes = try manager.attributesOfItem(atPath: file.path)
        } catch CocoaError.fileReadNoSuchFile {
            return false
        }
        guard attributes[.type] as? FileAttributeType == .typeRegular,
              attributes[.ownerAccountID] as? NSNumber == NSNumber(value: getuid()),
              let stored = try PropertyListSerialization.propertyList(
                  from: Data(contentsOf: file), format: nil
              ) as? NSDictionary, stored == job
        else { throw CocoaError(.fileReadCorruptFile) }
        return true
    }

    func setEnabled(_ enabled: Bool) throws {
        guard try isConfigured() != enabled else { return }
        let manager = FileManager.default
        if enabled {
            try manager.createDirectory(at: directory, withIntermediateDirectories: true)
            let data = try PropertyListSerialization.data(fromPropertyList: job, format: .xml, options: 0)
            try data.write(to: file, options: .withoutOverwriting)
        } else {
            try manager.removeItem(at: file)
        }
    }
}
