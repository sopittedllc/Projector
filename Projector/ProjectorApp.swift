import SwiftUI
import UniformTypeIdentifiers

// MARK: - Custom UTType for .projector files

extension UTType {
    static var projectorProject: UTType {
        UTType(exportedAs: "com.keegandewitt.projector.project")
    }
}

struct ProjectorApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate

    /// The external events this app answers to: opening a `.projector` document.
    private static let externalEvents: Set<String> = ["projector", "file"]

    /// Documented wildcard for the window-level `allowing:` set - this window
    /// will take any external event rather than let a new one be opened for it.
    private static let anyExternalEvent: Set<String> = ["*"]

    init() {
        #if PROJECTOR_QA
        QA.install()
        #endif
        // Before any view or setting reads defaults: the first unsandboxed
        // launch would otherwise start from a stale or empty preferences file.
        SandboxContainerMigration.migrateIfNeeded()
    }

    var body: some Scene {
        // Single window app - only one project open at a time.
        //
        // `WindowGroup` rather than `Window`, which is macOS 13+ and would put
        // the floor above the Monterey machines composers are still working on.
        // The group can in principle open more than one window; the New Item
        // command is removed below, which is what actually keeps it to one.
        WindowGroup("Projector", id: "main") {
            ContentView()
                // Keep semantic colors consistent with the dark glass surfaces,
                // including when macOS redraws the window after losing focus.
                .preferredColorScheme(.dark)
                // Without this the group opened a *second* window every time a
                // project was double-clicked in the Finder while the app was
                // already running - a whole second copy of the interface, with
                // its own state, inside the one process. It reads as two
                // instances of the app and the only way out is to close one.
                //
                // The scene modifier below says the group can handle these
                // events; on its own that is a licence to open a new window.
                // This one is the window saying it will take them, which is
                // what makes SwiftUI route the open to the window already on
                // screen. `AppDelegate.application(_:open:)` then loads the
                // project into it, exactly as File > Open does.
                .handlesExternalEvents(
                    preferring: ProjectorApp.externalEvents,
                    allowing: ProjectorApp.anyExternalEvent
                )
        }
        .windowStyle(.automatic)
        .windowToolbarStyle(.unified)
        .handlesExternalEvents(matching: ProjectorApp.externalEvents)
        .commands {
            // Remove the New Window command from the system menu
            CommandGroup(replacing: .newItem) { }
        }
    }
}


// MARK: - App Delegate

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuItemValidation, NSWindowDelegate, NSMenuDelegate {
    /// The File item `setupMenus` put on the menu bar.
    ///
    /// A flag is not enough to know the menus are in place: SwiftUI can rebuild
    /// the main menu from its own scene commands, which drops File and Edit and
    /// the app-menu additions together. Whether this item is still on the bar
    /// is the actual test.
    private var installedFileMenuItem: NSMenuItem?

    /// When the menus were last put back after SwiftUI dropped them.
    private var lastMenuReinstall = Date.distantPast

    /// Shortest gap between reinstalls. Should SwiftUI ever answer each
    /// reinstall by dropping the menus again, this keeps the two from trading
    /// a full menu rebuild on every event.
    private static let minimumMenuReinstallInterval: TimeInterval = 1

    /// Retained so the checkmark can be refreshed when the pin is toggled from
    /// the player window rather than the menu.
    private var pinPlayerMenuItem: NSMenuItem?
    private var hasSetupWindowDelegate = false

    /// The close guards in use, kept alive here because a window holds its
    /// delegate weakly.
    private let closeGuards = NSMapTable<NSWindow, WindowCloseGuard>.weakToStrongObjects()
    private var activationAttempt = 0
    private let maxActivationAttempts = 6

    /// Checks for and installs new versions.
    ///
    /// Owned by the app delegate rather than a view: it has to outlive every
    /// window, and Sparkle's scheduled check runs whether or not anything is on
    /// screen. Reached only from the application menu's Check for Updates,
    /// which goes through `self` - Settings has no updates section, because a
    /// panel of controls for something that runs itself was three rows
    /// explaining there was nothing to do.
    ///
    /// **If that ever changes, do not reach for this through `NSApp.delegate`.**
    /// `@NSApplicationDelegateAdaptor` installs SwiftUI's own delegate - runtime
    /// class `SwiftUI.AppDelegate` - as the application delegate and forwards
    /// callbacks to this one, so `NSApp.delegate as? AppDelegate` is **always**
    /// nil. Measured, not assumed: `runtime=SwiftUI.AppDelegate
    /// expected=Projector.AppDelegate isKind=false`. That is how the old
    /// Settings section came to be permanently invisible while the menu item
    /// worked perfectly, and the two classes sharing a name is what made it so
    /// hard to see. Publish this property into the environment from the scene
    /// body instead.
    ///
    /// Typed as the protocol, not as ``SparkleUpdateService``, so an App Store
    /// build can supply a different one - see ``UpdateServiceProtocol``.
    ///
    /// The updater is main-actor isolated because Sparkle has to be driven from
    /// the main thread, while this class is not - so every use of it below goes
    /// through `MainActor.assumeIsolated`, as the pin-state observer above
    /// already does. The assumption holds: AppKit creates the delegate on the
    /// main thread, and every caller here is a menu action or a main-queue
    /// callback.
    let updateService: any UpdateServiceProtocol = MainActor.assumeIsolated {
        SparkleUpdateService()
    }

    /// URL to open when the app finishes launching (for file double-click)
    static var pendingOpenURL: URL?

    /// Tracks if there are unsaved changes (set by ContentView)
    static var hasUnsavedChanges = false

    /// Whether to start a fresh copy of the app once this one has quit.
    ///
    /// Set by ``quit(relaunching:)``, and acted on only in
    /// `applicationWillTerminate`. Launching the replacement *first* and terminating
    /// afterwards leaves two copies running whenever termination does not go through -
    /// most obviously when the unsaved-changes prompt appears, which the user never
    /// sees because the new window is already in front of it.
    private(set) static var shouldRelaunchAfterTermination = false

    /// Asks the app to quit.
    ///
    /// Returns only if the app is staying open - AppKit refused, the user
    /// cancelled, or a save has to finish first - and then the wish to relaunch is
    /// withdrawn, so that a later, ordinary quit does not start the app again.
    ///
    /// - Parameter relaunching: Whether a fresh copy should start afterwards.
    static func quit(relaunching: Bool) {
        shouldRelaunchAfterTermination = relaunching
        NSApp.terminate(nil)
        shouldRelaunchAfterTermination = false
    }

    /// How long to wait for the replacement instance to start before quitting anyway.
    private static let relaunchHandoffTimeout: TimeInterval = 10

    #if DEBUG
    /// Whether this process is only hosting unit tests.
    ///
    /// UI tests launch the app from outside and do not set this, so they still
    /// get a normal, visible app.
    private static let isHostingUnitTests =
        ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil

    /// Watches for windows appearing while hosting unit tests.
    private var testWindowObserver: NSObjectProtocol?

    /// Keeps a unit-test launch out of the way of whoever is using the Mac.
    ///
    /// The tests run inside the app, and every run used to bring the main window
    /// to the front over the user's work. Without a Dock presence the app never
    /// takes focus, and its main window is made invisible as soon as it exists.
    /// Windows a test creates itself are left alone.
    func applicationWillFinishLaunching(_ notification: Notification) {
        #if PROJECTOR_QA
        QA.delegate = self
        #endif
        guard Self.isHostingUnitTests else { return }
        #if PROJECTOR_QA
        // When the app in front is closed, macOS activates another that has windows, and
        // invisible ones count. `.accessory` can be chosen, `.prohibited` cannot, but it
        // breaks sheets. The hidden app needs those, and keeps its windows at the back.
        NSApp.setActivationPolicy(QA.on ? .accessory : .prohibited)
        #else
        NSApp.setActivationPolicy(.accessory)
        #endif
        testWindowObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didUpdateNotification, object: nil, queue: .main
        ) { _ in
            MainActor.assumeIsolated {
                for window in NSApp.windows
                where window.identifier?.rawValue.hasPrefix("main") == true && window.alphaValue > 0 {
                    window.alphaValue = 0
                    window.ignoresMouseEvents = true
                    window.orderBack(nil)
                }
            }
        }
    }
    #endif

    func applicationDidFinishLaunching(_ notification: Notification) {
        debugPrint("AppDelegate: applicationDidFinishLaunching")

        // Reading it here fixes the session clock at launch rather than at the
        // moment someone first opens a bug report.
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?"
        diagnosticLog(.info, .app, "Launched \(version) at \(SystemFacts.launchDate)")

        // Load Apple's professional video decoders, which macOS does not register on
        // its own. Without this, formats such as Avid DNxHD cannot be decoded even
        // when the Pro Video Formats package is installed. Apple's instruction is that
        // this happens once per process, so it belongs here and nowhere else.
        ProVideoFormats.registerProfessionalDecoders()
        diagnosticLog(
            .info, .app,
            "Professional video decoders registered (package installed: \(ProVideoFormats.packageAppearsInstalled))"
        )

        // Allow developers to exercise onboarding intentionally without making
        // every Debug launch forget the user's completed setup.
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("-reset-welcome") {
            AppSettings.shared.hasCompletedWelcome = false
        }
        #endif

        // Swizzle NSApplication's sendEvent to intercept CMD+S
        swizzleSendEvent()

        requestInitialActivation()

        // Setup menus after a delay to ensure SwiftUI has created them
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            debugPrint("AppDelegate: delayed setupMenus call")
            self?.setupMenus()
        }

        // Put the menus back whenever SwiftUI has rebuilt the bar without them.
        // Runs after every event, so the check must stay a pointer comparison.
        NotificationCenter.default.addObserver(
            forName: NSApplication.didUpdateNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            // Only once the first install has happened; before that SwiftUI is
            // still building its menus and the delayed call above owns setup.
            guard let self, self.installedFileMenuItem != nil, !self.menusAreInstalled,
                  Date().timeIntervalSince(self.lastMenuReinstall) >= Self.minimumMenuReinstallInterval
            else { return }
            self.lastMenuReinstall = Date()
            debugPrint("AppDelegate: main menu rebuilt without our menus, reinstalling")
            self.setupMenus()
        }

        // Also setup menus when the app becomes active (handles reactivation)
        NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            debugPrint("AppDelegate: didBecomeActive")
            self?.setupMenus()
            self?.setupWindowDelegate()
        }

        // Every main window, including one reopened later, asks before it closes.
        NotificationCenter.default.addObserver(
            forName: NSWindow.didBecomeMainNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            guard let window = note.object as? NSWindow else { return }
            self?.guardClosing(of: window)
        }

        // Keep the "Lock Player to Foreground" checkmark in step when the pin
        // is toggled from the button inside the player window.
        NotificationCenter.default.addObserver(
            forName: .playerWindowPinDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.syncPinPlayerMenuItemState()
            }
        }

        // Setup notification observer for file open
        NotificationCenter.default.addObserver(
            forName: .openFile,
            object: nil,
            queue: .main
        ) { _ in
            self.openFile()
        }
    }

    private func requestInitialActivation() {
        #if DEBUG
        if Self.isHostingUnitTests { return }
        #endif
        activationAttempt = 0
        attemptActivation()
    }

    private func attemptActivation() {
        activationAttempt += 1
        NSApp.activate(ignoringOtherApps: true)
        NSApp.unhide(nil)

        if let window = NSApp.mainWindow ?? NSApp.keyWindow ?? NSApp.windows.first {
            window.makeKeyAndOrderFront(nil)
            window.orderFrontRegardless()
            return
        }

        guard activationAttempt < maxActivationAttempts else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
            self?.attemptActivation()
        }
    }

    private func swizzleSendEvent() {
        let originalSelector = #selector(NSApplication.sendEvent(_:))
        let swizzledSelector = #selector(NSApplication.projector_sendEvent(_:))

        guard let originalMethod = class_getInstanceMethod(NSApplication.self, originalSelector),
              let swizzledMethod = class_getInstanceMethod(NSApplication.self, swizzledSelector) else {
            debugPrint("Failed to swizzle sendEvent")
            return
        }

        method_exchangeImplementations(originalMethod, swizzledMethod)
        debugPrint("sendEvent swizzled successfully")
    }

    /// Whether our File menu is on the current menu bar.
    private var menusAreInstalled: Bool {
        guard let mainMenu = NSApp.mainMenu, let fileItem = installedFileMenuItem else { return false }
        return fileItem.menu === mainMenu
    }

    private func setupMenus() {
        guard !menusAreInstalled else {
            debugPrint("setupMenus: already setup")
            return
        }

        // Find the File menu (usually second after App menu)
        guard let mainMenu = NSApp.mainMenu else {
            debugPrint("setupMenus: no mainMenu")
            return
        }

        debugPrint("setupMenus: mainMenu has %d items: %@", mainMenu.items.count, mainMenu.items.map { $0.title })

        guard mainMenu.items.count > 1 else {
            debugPrint("setupMenus: not enough menu items")
            return
        }

        // Create a completely new File menu (prevents SwiftUI from managing it)
        let newFileMenu = NSMenu(title: "File")
        newFileMenu.autoenablesItems = false

        // Save Project
        let saveItem = NSMenuItem(
            title: "Save Project",
            action: #selector(saveProject(_:)),
            keyEquivalent: "s"
        )
        saveItem.target = self
        saveItem.isEnabled = true
        newFileMenu.addItem(saveItem)

        // Save Project As
        let saveAsItem = NSMenuItem(
            title: "Save Project As...",
            action: #selector(saveProjectAs(_:)),
            keyEquivalent: "S"
        )
        saveAsItem.keyEquivalentModifierMask = [.command, .shift]
        saveAsItem.target = self
        saveAsItem.isEnabled = true
        newFileMenu.addItem(saveAsItem)

        newFileMenu.addItem(NSMenuItem.separator())

        // Open Project
        let openItem = NSMenuItem(
            title: "Open Project...",
            action: #selector(openProjectMenu(_:)),
            keyEquivalent: "o"
        )
        openItem.target = self
        openItem.isEnabled = true
        newFileMenu.addItem(openItem)

        // Open Recent. The system keeps the list (NSDocumentController), so it
        // survives relaunches and is shared with the Dock menu. AppKit only
        // adds this submenu on its own to a File menu whose Open item sends
        // `openDocument:`; ours does not, so it is built here and refilled
        // each time it opens (see `menuNeedsUpdate`).
        let openRecentMenu = NSMenu(title: Self.openRecentMenuTitle)
        openRecentMenu.autoenablesItems = false
        openRecentMenu.delegate = self
        let openRecentItem = NSMenuItem(title: Self.openRecentMenuTitle, action: nil, keyEquivalent: "")
        openRecentItem.submenu = openRecentMenu
        newFileMenu.addItem(openRecentItem)

        newFileMenu.addItem(NSMenuItem.separator())

        // New Project (clears current and starts fresh)
        let newProjectItem = NSMenuItem(
            title: "New Project",
            action: #selector(newProject(_:)),
            keyEquivalent: "n"
        )
        newProjectItem.target = self
        newProjectItem.isEnabled = true
        newFileMenu.addItem(newProjectItem)

        newFileMenu.addItem(NSMenuItem.separator())

        // Close (single window app, so this just closes the window)
        let closeItem = NSMenuItem(
            title: "Close",
            action: #selector(NSWindow.performClose(_:)),
            keyEquivalent: "w"
        )
        newFileMenu.addItem(closeItem)

        // Our own menu bar item, not SwiftUI's with its submenu swapped out.
        // SwiftUI re-syncs the items it owns, and a File item carrying a
        // foreign submenu is removed on that pass, taking the whole menu off
        // the bar. An item we inserted ourselves is left alone, which is why
        // Edit and View below have always survived.
        let fileMenuItem = NSMenuItem(title: "File", action: nil, keyEquivalent: "")
        fileMenuItem.submenu = newFileMenu

        if let existingFileIndex = mainMenu.items.firstIndex(where: { $0.title == "File" }) {
            mainMenu.removeItem(at: existingFileIndex)
        }
        mainMenu.insertItem(fileMenuItem, at: 1)
        installedFileMenuItem = fileMenuItem

        // Create Edit menu (insert after File menu)
        let editMenu = NSMenu(title: "Edit")
        editMenu.autoenablesItems = false

        // Undo
        let undoItem = NSMenuItem(
            title: "Undo",
            action: #selector(editUndo(_:)),
            keyEquivalent: "z"
        )
        undoItem.target = self
        undoItem.isEnabled = true
        editMenu.addItem(undoItem)

        // Redo
        //
        // Lowercase "z" with Shift in the modifier mask, never uppercase "Z" with
        // Shift as well: AppKit then wants Shift applied twice and the shortcut
        // matches nothing, which is why Cmd-Shift-Z did nothing at all while the
        // menu item looked correct.
        let redoItem = NSMenuItem(
            title: "Redo",
            action: #selector(editRedo(_:)),
            keyEquivalent: "z"
        )
        redoItem.keyEquivalentModifierMask = [.command, .shift]
        redoItem.target = self
        redoItem.isEnabled = true
        editMenu.addItem(redoItem)

        editMenu.addItem(NSMenuItem.separator())

        // Cut, Copy, Paste, Delete and Select All target the app delegate, which
        // decides where each goes (see `EditCommandRouter`). Left to the
        // responder chain they reached a text field and nothing else, so Delete
        // and Select All did nothing on the timeline and the media panel.
        let cutItem = NSMenuItem(
            title: "Cut",
            action: #selector(editCut(_:)),
            keyEquivalent: "x"
        )
        cutItem.target = self
        cutItem.isEnabled = true
        editMenu.addItem(cutItem)

        let copyItem = NSMenuItem(
            title: "Copy",
            action: #selector(editCopy(_:)),
            keyEquivalent: "c"
        )
        copyItem.target = self
        copyItem.isEnabled = true
        editMenu.addItem(copyItem)

        let pasteItem = NSMenuItem(
            title: "Paste",
            action: #selector(editPaste(_:)),
            keyEquivalent: "v"
        )
        pasteItem.target = self
        pasteItem.isEnabled = true
        editMenu.addItem(pasteItem)

        let deleteItem = NSMenuItem(
            title: "Delete",
            action: #selector(editDelete(_:)),
            keyEquivalent: "\u{8}" // Backspace
        )
        deleteItem.keyEquivalentModifierMask = []
        deleteItem.target = self
        deleteItem.isEnabled = true
        editMenu.addItem(deleteItem)

        editMenu.addItem(NSMenuItem.separator())

        let selectAllItem = NSMenuItem(
            title: "Select All",
            action: #selector(editSelectAll(_:)),
            keyEquivalent: "a"
        )
        selectAllItem.target = self
        selectAllItem.isEnabled = true
        editMenu.addItem(selectAllItem)

        // Deselect All
        let deselectAllItem = NSMenuItem(
            title: "Deselect All",
            action: #selector(editDeselectAll(_:)),
            keyEquivalent: "d"
        )
        deselectAllItem.keyEquivalentModifierMask = [.command, .shift]
        deselectAllItem.target = self
        deselectAllItem.isEnabled = true
        editMenu.addItem(deselectAllItem)

        // Insert Edit menu after File (index 2)
        let editMenuItem = NSMenuItem(title: "Edit", action: nil, keyEquivalent: "")
        editMenuItem.submenu = editMenu

        // Check if Edit menu already exists
        if let existingEditIndex = mainMenu.items.firstIndex(where: { $0.title == "Edit" }) {
            mainMenu.removeItem(at: existingEditIndex)
        }
        mainMenu.insertItem(editMenuItem, at: 2)

        // Create View menu (insert after Edit menu)
        let viewMenu = NSMenu(title: "View")
        viewMenu.autoenablesItems = false

        // Show Video Player window
        let showPlayerItem = NSMenuItem(
            title: "Show Video Player",
            action: #selector(showVideoPlayer(_:)),
            keyEquivalent: "P"
        )
        showPlayerItem.keyEquivalentModifierMask = [.command, .shift]
        showPlayerItem.target = self
        showPlayerItem.isEnabled = true
        viewMenu.addItem(showPlayerItem)

        // Lock Video Player to foreground (checkmark reflects current state)
        let pinPlayerItem = NSMenuItem(
            title: "Lock Player to Foreground",
            action: #selector(togglePlayerPinned(_:)),
            keyEquivalent: ""
        )
        pinPlayerItem.target = self
        pinPlayerItem.isEnabled = true
        pinPlayerItem.state = AppSettings.shared.playerWindowPinnedToFront ? .on : .off
        viewMenu.addItem(pinPlayerItem)
        self.pinPlayerMenuItem = pinPlayerItem

        viewMenu.addItem(NSMenuItem.separator())

        // Show Onboarding
        let onboardingItem = NSMenuItem(
            title: "Setup Guide...",
            action: #selector(showOnboarding(_:)),
            keyEquivalent: ""
        )
        onboardingItem.target = self
        onboardingItem.isEnabled = true
        viewMenu.addItem(onboardingItem)

        // Insert View menu after Edit (index 3)
        let viewMenuItem = NSMenuItem(title: "View", action: nil, keyEquivalent: "")
        viewMenuItem.submenu = viewMenu

        // Check if View menu already exists
        if let existingViewIndex = mainMenu.items.firstIndex(where: { $0.title == "View" }) {
            mainMenu.removeItem(at: existingViewIndex)
        }
        mainMenu.insertItem(viewMenuItem, at: 3)

        // Help > Report a Bug.
        //
        // The menus above are inserted at fixed indices because this code owns
        // them outright. Help is different: macOS keeps it last and may have
        // built one already, so this appends to whatever is there instead of
        // replacing a menu the system is entitled to add its own items to.
        let helpMenu: NSMenu
        if let existing = mainMenu.items.first(where: { $0.title == "Help" })?.submenu {
            helpMenu = existing
        } else {
            helpMenu = NSMenu(title: "Help")
            let helpMenuItem = NSMenuItem(title: "Help", action: nil, keyEquivalent: "")
            helpMenuItem.submenu = helpMenu
            mainMenu.addItem(helpMenuItem)
        }

        // Guarded on the title so a second pass cannot stack duplicates in a
        // menu this code does not exclusively own.
        if !helpMenu.items.contains(where: { $0.title == Self.reportBugMenuTitle }) {
            let reportBugItem = NSMenuItem(
                title: Self.reportBugMenuTitle,
                action: #selector(reportBug(_:)),
                keyEquivalent: ""
            )
            reportBugItem.target = self
            reportBugItem.isEnabled = true
            helpMenu.addItem(reportBugItem)
        }

        // Projector > Check for Updates.
        //
        // Same treatment as Help, and for the same reason: the application menu
        // is built by macOS from the bundle name and already holds About,
        // Services, Hide and Quit. This slots one item in below About - where
        // every Mac app puts it - rather than rebuilding a menu the system owns.
        // Omitted entirely when this build cannot update itself, rather than
        // offered and permanently greyed out - a disabled item invites the
        // question of what would enable it.
        if MainActor.assumeIsolated({ updateService.isEnabled }),
           let appMenu = mainMenu.items.first?.submenu,
           !appMenu.items.contains(where: { $0.title == Self.checkForUpdatesMenuTitle }) {
            let updatesItem = NSMenuItem(
                title: Self.checkForUpdatesMenuTitle,
                action: #selector(checkForUpdates(_:)),
                keyEquivalent: ""
            )
            updatesItem.target = self

            // Below About when there is one, otherwise at the top. Falling back
            // to the top rather than skipping the item keeps the menu useful on
            // a system that ever stops adding About for us.
            let aboutIndex = appMenu.items.firstIndex { $0.title.hasPrefix("About") }
            let insertionIndex = aboutIndex.map { $0 + 1 } ?? 0
            appMenu.insertItem(updatesItem, at: insertionIndex)
            appMenu.insertItem(NSMenuItem.separator(), at: insertionIndex + 1)
        }

        // Projector > About Projector.
        //
        // Retargeted, not replaced. macOS builds this item and its panel from the
        // bundle, and the standard panel already reads the name, version and
        // copyright out of Info.plist - so the only thing missing is the credit
        // line, which `orderFrontStandardAboutPanel(options:)` takes directly.
        // Pointing the existing item at our own action is the whole change; a
        // hand-built About window would have to re-earn all of that.
        if let appMenu = mainMenu.items.first?.submenu,
           let aboutItem = appMenu.items.first(where: { $0.title.hasPrefix("About") }) {
            aboutItem.action = #selector(showAboutPanel(_:))
            aboutItem.target = self
        }

        debugPrint("setupMenus: DONE. Added Edit, View and Help menus")
    }

    /// The credit line in the About panel.
    private static let aboutCredit = "Built in LA by So Pitted LLC"

    /// The site the About panel links to, shown without its scheme.
    private static let aboutSiteDisplay = "sopitted.llc"
    private static let aboutSiteURL = URL(string: "https://sopitted.llc")!

    /// Shows the standard About panel with our credit and a link to the site.
    ///
    /// The credit is an `NSAttributedString` rather than plain text because the
    /// URL has to be clickable: a `.link` attribute makes the panel's text view
    /// open it in the browser on its own, with no action of ours to wire up.
    @objc private func showAboutPanel(_ sender: Any?) {
        MainActor.assumeIsolated {
            let centred = NSMutableParagraphStyle()
            centred.alignment = .center

            let credits = NSMutableAttributedString(
                string: Self.aboutCredit + "\n",
                attributes: [
                    .font: NSFont.systemFont(ofSize: NSFont.smallSystemFontSize),
                    .foregroundColor: NSColor.secondaryLabelColor
                ]
            )
            credits.append(NSAttributedString(
                string: Self.aboutSiteDisplay,
                attributes: [
                    .font: NSFont.systemFont(ofSize: NSFont.smallSystemFontSize),
                    .link: Self.aboutSiteURL
                ]
            ))
            credits.addAttribute(
                .paragraphStyle,
                value: centred,
                range: NSRange(location: 0, length: credits.length)
            )

            NSApp.orderFrontStandardAboutPanel(options: [.credits: credits])
            NSApp.activate(ignoringOtherApps: true)
        }
    }

    /// Title of the Help menu item, also used to avoid adding it twice.
    private static let reportBugMenuTitle = "Report a Bug..."

    /// Title of the application menu's update item, also used to avoid adding it twice.
    private static let checkForUpdatesMenuTitle = "Check for Updates..."

    /// Checks because the user asked, and reports the answer either way.
    @objc private func checkForUpdates(_ sender: Any?) {
        MainActor.assumeIsolated { updateService.checkForUpdates() }
    }

    /// Asks the main view to open the bug report sheet.
    @objc private func reportBug(_ sender: Any?) {
        NotificationCenter.default.post(name: .projectorReportBugRequested, object: nil)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        return true
    }

    /// Starts a replacement instance, when a relaunch was asked for.
    ///
    /// Runs only once termination is actually going ahead, so a user who cancels at
    /// the unsaved-changes prompt keeps the single running app they already had.
    ///
    /// Blocking the main thread here is deliberate and safe: the process is on its way
    /// out, and the launch has to be handed to the system before it goes. The
    /// completion arrives on another queue, so the wait cannot deadlock.
    func applicationWillTerminate(_ notification: Notification) {
        // Hand CoreAudio back first. Nothing here can reach the playback engine,
        // so the owning view does it - synchronously, because the process is about
        // to go and a queued cleanup would never run.
        //
        // Without this the engine, its tap and its property listener were released
        // only by process exit, and not at all when a build was killed rather than
        // quit - which is how a day of testing leaves state behind in coreaudiod.
        NotificationCenter.default.post(name: .projectorWillTerminate, object: nil)

        guard AppDelegate.shouldRelaunchAfterTermination else { return }
        AppDelegate.shouldRelaunchAfterTermination = false

        let configuration = NSWorkspace.OpenConfiguration()
        configuration.createsNewApplicationInstance = true

        let handoff = DispatchSemaphore(value: 0)
        NSWorkspace.shared.openApplication(
            at: Bundle.main.bundleURL,
            configuration: configuration
        ) { _, error in
            if let error {
                diagnosticLog(.error, .app, "Relaunch failed: \(error.localizedDescription)")
            }
            handoff.signal()
        }
        _ = handoff.wait(timeout: .now() + AppDelegate.relaunchHandoffTimeout)
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard AppDelegate.hasUnsavedChanges else {
            return .terminateNow
        }

        // Show alert for unsaved changes
        let alert = NSAlert()
        alert.messageText = "You have unsaved changes"
        alert.informativeText = "Do you want to save your changes before quitting?"
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: "Don't Save")
        alert.addButton(withTitle: "Cancel")

        let response = alert.runModal()

        switch response {
        case .alertFirstButtonReturn: // Save
            // Quit only once a save has actually succeeded. An untitled project
            // has to go through the Save sheet first, and cancelling that sheet
            // (or a failed write) must leave the app open with the work in it.
            // Termination is refused now and asked for again from the answer.
            let relaunching = AppDelegate.shouldRelaunchAfterTermination
            saveAndContinue { AppDelegate.quit(relaunching: relaunching) }
            return .terminateCancel

        case .alertSecondButtonReturn: // Don't Save
            return .terminateNow

        case .alertThirdButtonReturn: // Cancel
            return .terminateCancel

        default:
            return .terminateCancel
        }
    }

    // MARK: - Window Delegate

    /// Makes a main window ask about unsaved changes *before* it closes.
    ///
    /// SwiftUI gives its windows a delegate of their own, so `AppDelegate` was
    /// never asked: the window closed, the app then went to quit, and only that
    /// raised the question - with no window left to show a Save sheet in, or to
    /// return to on Cancel.
    ///
    /// - Parameter window: Any window; all but the main ones are left alone.
    private func guardClosing(of window: NSWindow) {
        guard window.identifier?.rawValue.hasPrefix(Self.mainWindowIdentifierPrefix) == true,
              !(window.delegate is WindowCloseGuard) else { return }
        // `setupWindowDelegate` may have made this object the delegate already;
        // asking it twice would put the question to the user twice.
        let original = window.delegate is AppDelegate ? nil : window.delegate
        let closeGuard = WindowCloseGuard(original: original) { [weak self] window in
            self?.windowShouldClose(window) ?? true
        }
        closeGuards.setObject(closeGuard, forKey: window)
        window.delegate = closeGuard
    }

    /// How SwiftUI identifies windows of the `WindowGroup` with id "main".
    private static let mainWindowIdentifierPrefix = "main"

    private func setupWindowDelegate() {
        guard !hasSetupWindowDelegate else { return }

        // Adopt only windows that have NO delegate of their own.
        //
        // The old condition (`delegate == nil || !(delegate is AppDelegate)`)
        // stole the delegate from any window that already had one - including
        // the player window, whose PlayerWindowController implements
        // hide-on-close. Once hijacked, closing the player ran AppDelegate's
        // windowShouldClose and prompted to save the whole project.
        for window in NSApp.windows {
            if window.delegate == nil {
                window.delegate = self
                debugPrint("setupWindowDelegate: set delegate for window: %@", window.title)
            } else if !(window.delegate is AppDelegate) {
                debugPrint("setupWindowDelegate: leaving window '%@' to its own delegate", window.title)
            }

            guardClosing(of: window)

            // Configure for Liquid Glass appearance
            configureWindowForLiquidGlass(window)
        }

        hasSetupWindowDelegate = true
    }

    /// Configure window for macOS Liquid Glass / vibrancy appearance
    private func configureWindowForLiquidGlass(_ window: NSWindow) {
        // The player window styles itself (hidden traffic lights, black
        // background for video) - a transparent background and vibrancy would
        // undo both.
        guard !(window.delegate is PlayerWindowController) else { return }

        // Make the title bar transparent and blend with content
        window.titlebarAppearsTransparent = true

        // Enable full-size content view to extend behind title bar
        window.styleMask.insert(.fullSizeContentView)
        window.styleMask.insert(.resizable)

        // Vibrant appearances belong to visual effect views, not whole windows.
        // Use standard Dark Mode so semantic colors remain dark when inactive;
        // the visual effect backgrounds supply vibrancy themselves.
        window.appearance = NSAppearance(named: .darkAqua)

        // Make the window background transparent so vibrancy shows through
        window.backgroundColor = .clear

        // Configure the toolbar if present
        if let toolbar = window.toolbar {
            toolbar.displayMode = .iconOnly
        }

        debugPrint("configureWindowForLiquidGlass: configured window for Liquid Glass")
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard AppDelegate.hasUnsavedChanges else {
            return true
        }

        // Show alert for unsaved changes
        let alert = NSAlert()
        alert.messageText = "You have unsaved changes"
        alert.informativeText = "Do you want to save your changes before closing?"
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: "Don't Save")
        alert.addButton(withTitle: "Cancel")

        let response = alert.runModal()

        switch response {
        case .alertFirstButtonReturn: // Save
            // Close only once a save has actually succeeded - see
            // `applicationShouldTerminate`.
            saveAndContinue { sender.close() }
            return false

        case .alertSecondButtonReturn: // Don't Save
            // Closing the last window quits, which must not ask a second time.
            AppDelegate.hasUnsavedChanges = false
            return true

        case .alertThirdButtonReturn: // Cancel
            return false

        default:
            return false
        }
    }

    /// Saves the project and runs `afterSave` only if the project was saved.
    ///
    /// The Save sheet answers while it is still on screen, and AppKit refuses to
    /// quit behind a sheet, so `afterSave` waits for it to have gone.
    ///
    /// See ``SaveRequest/post(then:)``.
    private func saveAndContinue(_ afterSave: @escaping () -> Void) {
        SaveRequest.post {
            SheetClearance.whenClear(then: afterSave)
        }
    }

    // MARK: - Open File from Finder/Dock

    func application(_ sender: NSApplication, openFile filename: String) -> Bool {
        let url = URL(fileURLWithPath: filename)
        debugPrint("AppDelegate.openFile: called with: %@", filename)

        if url.pathExtension.lowercased() == "projector" {
            openProjectFile(url: url)
            return true
        }
        return false
    }

    func application(_ sender: NSApplication, openFiles filenames: [String]) {
        debugPrint("AppDelegate.openFiles: called with %d files", filenames.count)
        for filename in filenames {
            _ = application(sender, openFile: filename)
        }
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        debugPrint("AppDelegate.open(urls:): called with %d URLs", urls.count)
        for url in urls {
            debugPrint("AppDelegate.open(urls:): processing %@", url.path)
            if url.pathExtension.lowercased() == "projector" {
                openProjectFile(url: url)
            }
        }
    }

    private func openProjectFile(url: URL) {
        debugPrint("AppDelegate.openProjectFile: %@", url.path)

        // Delay notification to ensure SwiftUI view is ready
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            debugPrint("AppDelegate.openProjectFile: posting notification")
            NotificationCenter.default.post(name: .openProjectFile, object: url)
        }
    }

    // MARK: - Menu Validation

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        // Always enable our custom Save menu items
        if menuItem.action == #selector(saveProject(_:)) ||
           menuItem.action == #selector(saveProjectAs(_:)) {
            return true
        }
        // Greyed out while a check or install is already running, so the item
        // cannot start a second one on top of the first.
        if menuItem.action == #selector(checkForUpdates(_:)) {
            return MainActor.assumeIsolated { updateService.canCheckForUpdates }
        }
        return true
    }

    // MARK: - Save Actions (called via selector from menu commands)

    @objc func saveProject(_ sender: Any?) {
        debugPrint("saveProject called, posting notification")
        NotificationCenter.default.post(name: .saveProject, object: nil)
    }

    @objc func saveProjectAs(_ sender: Any?) {
        debugPrint("saveProjectAs called, posting notification")
        NotificationCenter.default.post(name: .saveProjectAs, object: nil)
    }

    @objc func openProjectMenu(_ sender: Any?) {
        debugPrint("openProjectMenu called, posting notification")
        NotificationCenter.default.post(name: .openProjectFromMenu, object: nil)
    }

    @objc func newProject(_ sender: Any?) {
        debugPrint("newProject called, posting notification")
        NotificationCenter.default.post(name: .newProject, object: nil)
    }

    // MARK: - Open Recent

    private static let openRecentMenuTitle = "Open Recent"
    private static let clearRecentMenuTitle = "Clear Menu"
    private static let noRecentProjectsTitle = "No Recent Projects"
    /// Standard menu-item icon size (macOS HIG "secondary" icon).
    private static let recentItemIconSize = NSSize(width: 16, height: 16)

    /// Rebuilds the Open Recent submenu from the system recents list.
    ///
    /// Called by AppKit every time the submenu is about to open, so a
    /// project opened or saved a moment ago is already listed. The list itself
    /// is maintained by `ProjectPersistenceService` via
    /// `NSDocumentController.noteNewRecentDocumentURL`.
    func menuNeedsUpdate(_ menu: NSMenu) {
        guard menu.title == Self.openRecentMenuTitle else { return }
        menu.removeAllItems()

        let recents = NSDocumentController.shared.recentDocumentURLs
        if recents.isEmpty {
            let empty = NSMenuItem(title: Self.noRecentProjectsTitle, action: nil, keyEquivalent: "")
            empty.isEnabled = false
            menu.addItem(empty)
        }

        // Two projects with the same name are told apart by their folder.
        let names = recents.map { $0.deletingPathExtension().lastPathComponent }
        let nameCounts = Dictionary(grouping: names, by: { $0 }).mapValues(\.count)
        for (url, name) in zip(recents, names) {
            let title = nameCounts[name, default: 0] > 1
                ? "\(name) — \(url.deletingLastPathComponent().path)"
                : name
            let item = NSMenuItem(
                title: title,
                action: #selector(openRecentProject(_:)),
                keyEquivalent: ""
            )
            item.target = self
            item.representedObject = url
            let icon = NSWorkspace.shared.icon(forFile: url.path)
            icon.size = Self.recentItemIconSize
            item.image = icon
            item.toolTip = url.path
            menu.addItem(item)
        }

        if !recents.isEmpty {
            menu.addItem(NSMenuItem.separator())
        }
        let clearItem = NSMenuItem(
            title: Self.clearRecentMenuTitle,
            action: #selector(clearRecentProjects(_:)),
            keyEquivalent: ""
        )
        clearItem.target = self
        clearItem.isEnabled = !recents.isEmpty
        menu.addItem(clearItem)
    }

    /// Opens the project a recent-item menu entry stands for.
    ///
    /// A project that has been moved or deleted gets a plain explanation
    /// rather than the generic "couldn't be opened" from the failed load.
    @objc func openRecentProject(_ sender: NSMenuItem) {
        guard let url = sender.representedObject as? URL else { return }
        debugPrint("openRecentProject: %@", url.path)

        guard FileManager.default.fileExists(atPath: url.path) else {
            let alert = NSAlert()
            alert.messageText = "Project Not Found"
            alert.informativeText = "The project \"\(url.deletingPathExtension().lastPathComponent)\" "
                + "could not be found. It may have been moved or deleted."
            alert.alertStyle = .warning
            alert.runModal()
            return
        }
        openProjectFile(url: url)
    }

    /// Empties the system recents list; the submenu refills on next open.
    @objc func clearRecentProjects(_ sender: Any?) {
        NSDocumentController.shared.clearRecentDocuments(nil)
    }


    // MARK: - Edit Actions

    @objc func editUndo(_ sender: Any?) { perform(.undo) }
    @objc func editRedo(_ sender: Any?) { perform(.redo) }
    @objc func editCut(_ sender: Any?) { perform(.cut) }
    @objc func editCopy(_ sender: Any?) { perform(.copy) }
    @objc func editPaste(_ sender: Any?) { perform(.paste) }
    @objc func editDelete(_ sender: Any?) { perform(.delete) }
    @objc func editSelectAll(_ sender: Any?) { perform(.selectAll) }
    @objc func editDeselectAll(_ sender: Any?) { perform(.deselectAll) }

    /// Carries out an Edit menu command where `EditCommandRouter` says it goes.
    private func perform(_ command: EditCommand) {
        debugPrint("edit command: \(command)")
        let responder = NSApp.keyWindow?.firstResponder
        let route = EditCommandRouter.route(
            command,
            isEditingText: TextEditingFocus.isEditing(responder)
                || TextEditingFocus.ownsEditCommands(responder, in: NSApp.keyWindow, modal: NSApp.modalWindow),
            fromKeyboard: NSApp.currentEvent?.type == .keyDown,
            isPlayerWindowKey: NSApp.keyWindow is PlayerVideoWindow
        )
        switch route {
        case .textUndo:
            (responder as? NSTextView)?.undoManager?.undo()
        case .textRedo:
            (responder as? NSTextView)?.undoManager?.redo()
        case .textAction(let selector):
            NSApp.sendAction(selector, to: nil, from: self)
        case .notify(let name):
            NotificationCenter.default.post(name: name, object: nil)
        case .nothing:
            break
        }
    }

    // MARK: - View Actions

    @objc func showOnboarding(_ sender: Any?) {
        debugPrint("showOnboarding called")
        NotificationCenter.default.post(name: .showOnboarding, object: nil)
    }

    // MARK: - Player Window Actions

    @MainActor
    @objc func showVideoPlayer(_ sender: Any?) {
        debugPrint("showVideoPlayer called")
        PlayerWindowController.shared.show()
    }

    @MainActor
    @objc func togglePlayerPinned(_ sender: Any?) {
        PlayerWindowController.shared.togglePinnedToFront()
        debugPrint("togglePlayerPinned -> \(AppSettings.shared.playerWindowPinnedToFront)")
        syncPinPlayerMenuItemState()
    }

    /// Keep the menu checkmark in step with the pin state, whichever surface
    /// changed it (menu item or the button in the player window).
    @MainActor
    private func syncPinPlayerMenuItemState() {
        pinPlayerMenuItem?.state = AppSettings.shared.playerWindowPinnedToFront ? .on : .off
    }

    // MARK: - Open Action

    private func openFile() {
        guard let window = NSApp.mainWindow else { return }

        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.allowedContentTypes = [.movie, .mpeg4Movie, .quickTimeMovie]

        panel.beginSheetModal(for: window) { response in
            if response == .OK, let url = panel.url {
                NotificationCenter.default.post(name: .videoFileSelected, object: url)
            }
        }
    }
}

// MARK: - Window Close Guard

/// Stands in front of a window's own delegate to decide whether it may close.
///
/// Everything else goes to the original delegate, which SwiftUI relies on.
final class WindowCloseGuard: NSObject, NSWindowDelegate {
    private weak var original: NSWindowDelegate?
    private let mayClose: (NSWindow) -> Bool

    /// - Parameters:
    ///   - original: The delegate the window had, still sent every message.
    ///   - mayClose: Asked once the original delegate has agreed to close.
    init(original: NSWindowDelegate?, mayClose: @escaping (NSWindow) -> Bool) {
        self.original = original
        self.mayClose = mayClose
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard original?.windowShouldClose?(sender) ?? true else { return false }
        return mayClose(sender)
    }

    override func responds(to aSelector: Selector!) -> Bool {
        super.responds(to: aSelector) || original?.responds(to: aSelector) == true
    }

    override func forwardingTarget(for aSelector: Selector!) -> Any? {
        original?.responds(to: aSelector) == true ? original : super.forwardingTarget(for: aSelector)
    }
}

// MARK: - Sheet Clearance

/// Waits for sheets to leave the screen before the app is asked to quit.
///
/// **AppKit will not terminate an app with a sheet up**: it beeps and refuses,
/// before `applicationShouldTerminate` is consulted. A sheet that has been
/// dismissed still counts until its closing animation is over.
enum SheetClearance {
    /// Time between looks.
    static let pollInterval: TimeInterval = 0.05

    /// Looks before giving up, five seconds' worth.
    static let maxPolls = 100

    /// Whether any window has a sheet attached.
    static var isSheetUp: Bool { NSApp.windows.contains { !$0.sheets.isEmpty } }

    /// Runs `action` on the main thread once no sheet is up, never immediately.
    ///
    /// If one stays up - another question was waiting its turn - the action is
    /// dropped: the user is being asked something, and quitting would be refused.
    ///
    /// - Parameters:
    ///   - polls: Looks left.
    ///   - isSheetUp: Whether a sheet is up. Replaced in tests.
    ///   - action: What to do once clear.
    static func whenClear(
        polls: Int = maxPolls,
        isSheetUp: @escaping () -> Bool = { SheetClearance.isSheetUp },
        then action: @escaping () -> Void
    ) {
        DispatchQueue.main.asyncAfter(deadline: .now() + pollInterval) {
            if !isSheetUp() {
                action()
            } else if polls > 1 {
                whenClear(polls: polls - 1, isSheetUp: isSheetUp, then: action)
            } else {
                diagnosticLog(.warning, .app, "A sheet stayed open; quit or close not continued.")
            }
        }
    }
}

// MARK: - Save Request

/// A request to save the project whose outcome the requester waits for.
///
/// The answer is given once: a Save sheet can report success and then be
/// dismissed, and the dismissal must not read as a cancel.
final class SaveRequest {
    private var completion: ((Bool) -> Void)?

    /// - Parameter completion: Called once, on the thread that answers, with
    ///   whether the project ended up saved.
    init(completion: @escaping (Bool) -> Void) {
        self.completion = completion
    }

    /// Whether nobody has answered yet.
    var isPending: Bool { completion != nil }

    /// Asks the interface to save the project, and runs `afterSave` only if it was saved.
    ///
    /// Posts a bare request rather than guessing: an untitled project is saved
    /// through a sheet the user can cancel, so the answer arrives later, from the
    /// view that owns the sheet. Nothing waits a fixed time for it. If nothing
    /// is listening the request never completes, which leaves the app open -
    /// the safe outcome for quit and close.
    ///
    /// - Parameter afterSave: Runs once, on the answering thread (the main
    ///   thread in the app), after the save succeeded.
    static func post(then afterSave: @escaping () -> Void) {
        let request = SaveRequest { saved in
            guard saved else { return }
            // The document says so too, but only on the next view update, and
            // quitting or closing must not find the old value and ask again.
            AppDelegate.hasUnsavedChanges = false
            afterSave()
        }
        NotificationCenter.default.post(name: .projectorSaveRequested, object: request)
    }

    /// Answers the request. Later answers are ignored.
    func finish(saved: Bool) {
        guard let completion else { return }
        self.completion = nil
        completion(saved)
    }
}

// MARK: - Edit Menu Routing

/// The commands of the Edit menu.
enum EditCommand: CaseIterable {
    case undo, redo, cut, copy, paste, delete, selectAll, deselectAll
}

/// Where an Edit command goes.
enum EditCommandRoute: Equatable {
    /// Undo what was typed in the field being edited.
    case textUndo
    /// Redo what was typed in the field being edited.
    case textRedo
    /// Send this action to the text being edited.
    case textAction(Selector)
    /// Post this notification for the timeline and media panel to answer.
    case notify(Notification.Name)
    /// Nothing applies.
    case nothing
}

/// Decides where an Edit command goes, so a text field is never overruled.
///
/// While a field is being edited every command is the field's: Cmd-Z must undo
/// typing, not the last thing done to the timeline. Otherwise the command is
/// posted for the timeline and media panel, each of which acts only if it has
/// focus - so exactly one of them answers.
///
/// Cut, Copy and Paste act on text only. The timeline has no clipboard that
/// could give back what Cut removed - trim, track and split channel included.
enum EditCommandRouter {

    /// - Parameters:
    ///   - command: The menu command.
    ///   - isEditingText: Whether a text field is being edited right now.
    ///   - fromKeyboard: Whether the Delete key (rather than the menu item) was
    ///     pressed. The key means "delete backwards" in a field; the menu item
    ///     deletes the selection.
    ///   - isPlayerWindowKey: Whether the separate player window is in front.
    ///     The timeline still believes it has focus then, so a command about
    ///     its selection would change something behind the window being used.
    ///     Undo and Redo are about the project and still apply.
    static func route(
        _ command: EditCommand,
        isEditingText: Bool,
        fromKeyboard: Bool,
        isPlayerWindowKey: Bool = false
    ) -> EditCommandRoute {
        if isEditingText {
            switch command {
            case .undo:        return .textUndo
            case .redo:        return .textRedo
            case .cut:         return .textAction(#selector(NSText.cut(_:)))
            case .copy:        return .textAction(#selector(NSText.copy(_:)))
            case .paste:       return .textAction(#selector(NSText.paste(_:)))
            case .delete:
                return .textAction(fromKeyboard
                    ? #selector(NSResponder.deleteBackward(_:))
                    : #selector(NSText.delete(_:)))
            case .selectAll:   return .textAction(#selector(NSText.selectAll(_:)))
            case .deselectAll: return .nothing
            }
        }
        switch command {
        case .undo:        return .notify(.editUndo)
        case .redo:        return .notify(.editRedo)
        case .cut, .copy, .paste: return .nothing
        case .delete:      return isPlayerWindowKey ? .nothing : .notify(.editDelete)
        case .selectAll:   return isPlayerWindowKey ? .nothing : .notify(.editSelectAll)
        case .deselectAll: return isPlayerWindowKey ? .nothing : .notify(.editDeselectAll)
        }
    }
}

// MARK: - Notifications

extension Notification.Name {
    static let openFile = Notification.Name("openFile")
    static let openProjectFile = Notification.Name("openProjectFile")
    static let openProjectFromMenu = Notification.Name("openProjectFromMenu")
    static let newProject = Notification.Name("newProject")
    static let videoFileSelected = Notification.Name("videoFileSelected")
    static let saveProject = Notification.Name("saveProject")

    /// Asks the interface to save and report back. The object is a ``SaveRequest``.
    ///
    /// Posted by quit and close, which must continue only after a save really
    /// happened - unlike ``saveProject``, which has no answer.
    static let projectorSaveRequested = Notification.Name("projectorSaveRequested")

    /// Posted by Help > Report a Bug. The menu is AppKit and has no path to
    /// `ContentView`'s state, so it asks for the sheet this way.
    static let projectorReportBugRequested = Notification.Name("projectorReportBugRequested")

    /// Asks the interface to close anything modal, because the app is about to be
    /// asked to quit and AppKit refuses to terminate behind a sheet. Posted by the
    /// updater; see `SparkleUpdateService`.
    static let projectorDismissModalsRequested = Notification.Name("projectorDismissModalsRequested")

    /// The app is quitting: release CoreAudio before the process goes.
    ///
    /// Posted from `applicationWillTerminate`, which cannot reach the engine - it
    /// belongs to the view tree - so the view that owns it does the releasing.
    static let projectorWillTerminate = Notification.Name("projectorWillTerminate")
    static let saveProjectAs = Notification.Name("saveProjectAs")
    static let checkUnsavedChanges = Notification.Name("checkUnsavedChanges")

    // Edit menu notifications
    static let editUndo = Notification.Name("editUndo")
    static let editRedo = Notification.Name("editRedo")
    static let editDelete = Notification.Name("editDelete")
    static let editSelectAll = Notification.Name("editSelectAll")
    static let editDeselectAll = Notification.Name("editDeselectAll")

    // View menu notifications
    static let showOnboarding = Notification.Name("showOnboarding")
}

// MARK: - NSApplication Swizzling for CMD+S

extension NSApplication {

    /// Key code of the space bar.
    private static let spaceKeyCode: UInt16 = 49

    /// Hands a plain Space straight to the text being edited, skipping shortcuts.
    ///
    /// Space is the transport's shortcut (`keyboardShortcut(.space, modifiers: [])`).
    /// Shortcuts are tried before the key reaches the focused view, and SwiftUI
    /// answers this one wherever focus is - measured: with a field editor as the
    /// first responder the window still reported the key handled and fired the
    /// button. So typing a space in a name or timecode field started playback and
    /// the space never arrived. Only unmodified Space is delivered this way:
    /// Return and Escape have to stay available to a sheet's default and cancel
    /// buttons.
    ///
    /// - Returns: `true` if the event went to the text being edited.
    @discardableResult
    func deliverSpaceToTextBeingEdited(_ event: NSEvent) -> Bool {
        guard event.type == .keyDown,
              event.keyCode == Self.spaceKeyCode,
              event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty,
              let responder = event.window?.firstResponder,
              TextEditingFocus.isEditing(responder) else { return false }
        responder.keyDown(with: event)
        return true
    }

    @objc func projector_sendEvent(_ event: NSEvent) {
        if deliverSpaceToTextBeingEdited(event) { return }
        if event.type == .keyDown {
            let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            if flags.contains(.command),
               let chars = event.charactersIgnoringModifiers?.lowercased() {

                // CMD+S / CMD+Shift+S - Save
                if chars == "s" {
                    if flags.contains(.shift) {
                        debugPrint("Swizzled sendEvent: CMD+Shift+S detected!")
                        NotificationCenter.default.post(name: .saveProjectAs, object: nil)
                    } else {
                        debugPrint("Swizzled sendEvent: CMD+S detected!")
                        NotificationCenter.default.post(name: .saveProject, object: nil)
                    }
                    return
                }

                // CMD+O - Open
                if chars == "o" && !flags.contains(.shift) {
                    debugPrint("Swizzled sendEvent: CMD+O detected!")
                    NotificationCenter.default.post(name: .openProjectFromMenu, object: nil)
                    return
                }

                // CMD+N - New Project (intercept to prevent new window)
                if chars == "n" && !flags.contains(.shift) {
                    debugPrint("Swizzled sendEvent: CMD+N detected!")
                    NotificationCenter.default.post(name: .newProject, object: nil)
                    return
                }
            }
        }
        // Call original (which is now projector_sendEvent due to swizzle)
        projector_sendEvent(event)
    }
}
