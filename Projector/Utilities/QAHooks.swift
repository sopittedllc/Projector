//
//  QAHooks.swift
//  Projector
//
//  Lets scripts/qa.sh drive the whole real app without showing it.
//
//  Compiled only with PROJECTOR_QA, which only scripts/qa.sh sets.
//  scripts/ship.sh refuses to release a binary that contains any of it.
//

#if PROJECTOR_QA
import AppKit
import ObjectiveC
enum QA {
    /// Whether this launch is a hidden-app run. Unit tests use the same build with it off.
    static let on = ProcessInfo.processInfo.environment["PROJECTOR_QA_RIG"] == "1"
    static let renameLane = Notification.Name("qaRename")
    static var view: ContentView?
    static var delegate: AppDelegate?
    static weak var key: NSWindow?
    static var alerts: [String] = []
    static var alertAnswers: [NSApplication.ModalResponse] = []
    static var terminations = 0
    static var beeps = 0
    static var quits = 0      // macOS went through with it
    static var blocked = 0    // macOS would have refused: a sheet is up
    static var relaunchAtQuit = false
    static func swap(_ c: AnyClass, _ a: Selector, _ b: Selector) {
        guard let x = class_getInstanceMethod(c, a), let y = class_getInstanceMethod(c, b) else { fatalError("QA swap \(a)") }
        if class_addMethod(c, a, method_getImplementation(y), method_getTypeEncoding(y)) {
            class_replaceMethod(c, b, method_getImplementation(x), method_getTypeEncoding(x))
        } else { method_exchangeImplementations(x, y) }
    }
    /// Unit tests open real windows and sheets of their own. They keep working as usual,
    /// but nobody sees them.
    private static func hideUnitTestWindows() {
        swap(NSWindow.self, #selector(setter: NSWindow.alphaValue), #selector(NSWindow.qa_setAlpha(_:)))
        swap(NSWindow.self, #selector(NSWindow.order(_:relativeTo:)), #selector(NSWindow.qaUnit_order(_:relativeTo:)))
        swap(NSWindow.self, #selector(NSWindow.orderFrontRegardless), #selector(NSWindow.qaUnit_orderFrontRegardless))
        swap(NSWindow.self, #selector(NSWindow.makeKeyAndOrderFront(_:)), #selector(NSWindow.qaUnit_makeKeyAndOrderFront(_:)))
        swap(NSWindow.self, #selector(NSWindow.orderFront(_:)), #selector(NSWindow.qaUnit_orderFront(_:)))
    }
    static func install() {
        precondition(Bundle.main.bundleIdentifier == "com.projector.qa")
        guard on else { return hideUnitTestWindows() }
        UserDefaults.standard.set(true, forKey: "hasCompletedWelcome")
        UserDefaults.standard.set(false, forKey: "SUEnableAutomaticChecks")
        UserDefaults.standard.set("", forKey: "selectedAudioOutput")
        swap(NSWindow.self, #selector(setter: NSWindow.alphaValue), #selector(NSWindow.qa_setAlpha(_:)))
        swap(NSWindow.self, #selector(NSWindow.order(_:relativeTo:)), #selector(NSWindow.qa_order(_:relativeTo:)))
        swap(NSWindow.self, #selector(NSWindow.orderFrontRegardless), #selector(NSWindow.qa_ofr))
        swap(NSWindow.self, #selector(NSWindow.makeKeyAndOrderFront(_:)), #selector(NSWindow.qa_mkof(_:)))
        swap(NSWindow.self, #selector(NSWindow.orderFront(_:)), #selector(NSWindow.qa_of(_:)))
        swap(NSWindow.self, #selector(getter: NSWindow.isKeyWindow), #selector(NSWindow.qa_isKey))
        swap(NSWindow.self, #selector(NSWindow.noResponder(for:)), #selector(NSWindow.qa_noResponder(for:)))
        swap(NSApplication.self, #selector(getter: NSApplication.keyWindow), #selector(NSApplication.qa_keyWindow))
        swap(NSApplication.self, #selector(getter: NSApplication.mainWindow), #selector(NSApplication.qa_mainWindow))
        swap(NSApplication.self, #selector(NSApplication.terminate(_:)), #selector(NSApplication.qa_terminate(_:)))
        swap(AppDelegate.self, #selector(AppDelegate.applicationShouldTerminate(_:)), #selector(AppDelegate.qa_shouldTerminate(_:)))
        swap(NSApplication.self, #selector(NSApplication.activate(ignoringOtherApps:)), #selector(NSApplication.qa_activate(_:)))
        swap(NSAlert.self, #selector(NSAlert.runModal), #selector(NSAlert.qa_runModal))
        swap(NSSavePanel.self, #selector(NSSavePanel.runModal), #selector(NSSavePanel.qa_runModal))
    }
}
extension NSWindow {
    func qa_hide() { qa_setAlpha(0); ignoresMouseEvents = true }
    @objc func qa_setAlpha(_ v: CGFloat) { qa_setAlpha(0) }
    @objc func qa_order(_ m: NSWindow.OrderingMode, relativeTo n: Int) { qa_hide(); qa_order(m == .out ? .out : .below, relativeTo: m == .out ? n : 0) }
    @objc func qa_ofr() { qa_hide(); orderBack(nil) }
    @objc func qa_mkof(_ s: Any?) { qa_hide(); orderBack(nil) }
    @objc func qa_of(_ s: Any?) { qa_hide(); orderBack(nil) }
    @objc func qaUnit_order(_ m: NSWindow.OrderingMode, relativeTo n: Int) { alphaValue = 0; qaUnit_order(m, relativeTo: n) }
    @objc func qaUnit_orderFrontRegardless() { alphaValue = 0; qaUnit_orderFrontRegardless() }
    @objc func qaUnit_makeKeyAndOrderFront(_ s: Any?) { alphaValue = 0; qaUnit_makeKeyAndOrderFront(s) }
    @objc func qaUnit_orderFront(_ s: Any?) { alphaValue = 0; qaUnit_orderFront(s) }
    @objc func qa_isKey() -> Bool { QA.key === self }
    @objc func qa_noResponder(for s: Selector) { QA.beeps += 1 }
}
extension NSApplication {
    @objc func qa_keyWindow() -> NSWindow? { QA.key }
    @objc func qa_mainWindow() -> NSWindow? { QA.key?.sheetParent ?? QA.key }
    /// Really asks macOS to quit; `qa_shouldTerminate` declines at the last step. A sheet
    /// makes AppKit refuse with a beep, so that case is counted without calling it.
    @objc func qa_terminate(_ s: Any?) {
        QA.terminations += 1
        if NSApp.windows.contains(where: { !$0.sheets.isEmpty }) || NSApp.modalWindow != nil { QA.blocked += 1; return }
        qa_terminate(s)
    }
    @objc func qa_activate(_ f: Bool) {}
}
extension AppDelegate {
    @objc dynamic func qa_shouldTerminate(_ s: NSApplication) -> UInt {
        let reply = qa_shouldTerminate(s)
        if reply == NSApplication.TerminateReply.terminateNow.rawValue { QA.quits += 1; QA.relaunchAtQuit = AppDelegate.shouldRelaunchAfterTermination }
        return NSApplication.TerminateReply.terminateCancel.rawValue
    }
}
extension NSAlert {
    @objc func qa_runModal() -> NSApplication.ModalResponse {
        QA.alerts.append(messageText)
        return QA.alertAnswers.isEmpty ? .alertThirdButtonReturn : QA.alertAnswers.removeFirst()
    }
}
extension NSSavePanel { @objc func qa_runModal() -> NSApplication.ModalResponse { .cancel } }
#endif
