//
//  SelfCheck.swift
//  Projector
//
//  The app's entry point, and the check a release runs on the finished build.
//

import AppKit
import Security

/// Starts the app, or checks it and exits when launched with `--self-check`.
@main
enum ProjectorMain {
    /// The process entry point.
    @MainActor
    static func main() {
        if CommandLine.arguments.contains(SelfCheck.argument) {
            exit(SelfCheck.run() ? EXIT_SUCCESS : EXIT_FAILURE)
        }
        ProjectorApp.main()
    }
}

/// Proves that a built, signed and notarized copy can start.
///
/// `scripts/ship.sh` runs this on the exact app it is about to publish. That the
/// process gets here at all shows macOS accepted the signature and loaded every
/// framework. It shows no window, opens no MIDI client and reads no preferences,
/// so it can run beside a copy that is in use.
enum SelfCheck {
    /// The launch argument that asks for the check.
    static let argument = "--self-check"

    /// Asset-catalog images the interface cannot do without.
    private static let requiredImages = ["TitlebarLogo", "MonoIcon", "StereoIcon"]

    /// Info.plist keys without which an installed copy could never update.
    private static let requiredKeys = ["SUFeedURL", "SUPublicEDKey"]

    /// Runs every check and prints one line for each.
    ///
    /// - Returns: Whether all of them passed.
    @MainActor
    static func run() -> Bool {
        let info = Bundle.main.infoDictionary ?? [:]
        let version = info["CFBundleShortVersionString"] as? String ?? "?"
        let build = info["CFBundleVersion"] as? String ?? "?"
        print("version \(version) build \(build) id \(Bundle.main.bundleIdentifier ?? "?")")

        var checks: [(name: String, passed: Bool)] = [("code signature", signatureIsValid())]
        checks += requiredKeys.map { ($0, !(info[$0] as? String ?? "").isEmpty) }
        checks += requiredImages.map { ("image \($0)", Bundle.main.image(forResource: $0) != nil) }
        checks.append(("Quick Look extension", quickLookExtensionIsPresent()))
        checks.append(("project save and reopen", projectSurvivesSaving()))

        for check in checks { print("\(check.passed ? "PASS" : "FAIL") \(check.name)") }
        return checks.allSatisfy(\.passed)
    }

    /// Whether the running code still matches its signature.
    private static func signatureIsValid() -> Bool {
        var code: SecCode?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code else { return false }
        return SecCodeCheckValidity(code, [], nil) == errSecSuccess
    }

    private static func quickLookExtensionIsPresent() -> Bool {
        guard let plugIns = Bundle.main.builtInPlugInsURL else { return false }
        return Bundle(url: plugIns.appendingPathComponent("ProjectorQuickLook.appex"))?.executableURL != nil
    }

    /// Saves a new project to a temporary folder and reads it back.
    @MainActor
    private static func projectSurvivesSaving() -> Bool {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let url = folder.appendingPathComponent("Check.projector")
            let saved = ProjectDocument()
            saved.timeline.audioLanes = [AudioLane(name: "Check")]
            try saved.save(to: url)
            let reopened = ProjectDocument()
            try reopened.load(from: url)
            return reopened.timeline.audioLanes.first?.name == "Check"
        } catch {
            print("  \(error)")
            return false
        }
    }
}
