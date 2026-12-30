//
//  AlertCoordinatorTests.swift
//  ProjectorTests
//
//  Tests that raising an alert while one is already on screen queues it rather
//  than destroying it. A batch import raises one question per reel, and they
//  used to overwrite each other.
//

import XCTest
import SwiftUI
import AppKit
@testable import Projector

@MainActor
final class AlertCoordinatorTests: XCTestCase {

    /// Lets the coordinator's deferred hand-off to the next alert run.
    private func settle() async {
        await Task.yield()
        try? await Task.sleep(nanoseconds: 50_000_000)
    }

    // MARK: - Queueing

    func testFirstAlertPresentsImmediately() {
        let coordinator = AlertCoordinator()

        coordinator.show(.error("first"))

        XCTAssertEqual(coordinator.activeAlert?.id, "error")
    }

    func testSecondAlertDoesNotReplaceTheFirst() {
        let coordinator = AlertCoordinator()

        coordinator.show(.error("first"))
        coordinator.show(.duplicateMedia("second"))

        // The user is still reading the first one.
        XCTAssertEqual(coordinator.activeAlert?.id, "error")
    }

    func testDismissingPresentsTheQueuedAlert() async {
        let coordinator = AlertCoordinator()

        coordinator.show(.error("first"))
        coordinator.show(.duplicateMedia("second"))
        coordinator.dismiss()
        await settle()

        XCTAssertEqual(coordinator.activeAlert?.id, "duplicateMedia")
    }

    func testEveryQueuedAlertIsEventuallyShown() async {
        let coordinator = AlertCoordinator()
        let reels = ["R1", "R2", "R3", "R4", "R5", "R6"]

        // Six alerts raised close together, as a batch import can produce.
        for reel in reels {
            coordinator.show(.error(reel))
        }

        var seen = 0
        while coordinator.activeAlert != nil {
            seen += 1
            coordinator.dismiss()
            await settle()
        }

        XCTAssertEqual(seen, reels.count)
    }

    func testQueueDrainsInOrderRaised() async {
        let coordinator = AlertCoordinator()

        coordinator.show(.error("first"))
        coordinator.show(.duplicateMedia("second"))
        coordinator.show(.videoAlreadyInTimeline("third"))

        var order: [String] = []
        while let active = coordinator.activeAlert {
            order.append(active.id)
            coordinator.dismiss()
            await settle()
        }

        XCTAssertEqual(order, ["error", "duplicateMedia", "videoAlreadyInTimeline"])
    }

    // MARK: - Empty Queue

    func testDismissingTheOnlyAlertLeavesNothingPresenting() async {
        let coordinator = AlertCoordinator()

        coordinator.show(.error("only"))
        coordinator.dismiss()
        await settle()

        XCTAssertNil(coordinator.activeAlert)
    }

    func testDismissingWithNothingPresentingIsHarmless() async {
        let coordinator = AlertCoordinator()

        coordinator.dismiss()
        await settle()

        XCTAssertNil(coordinator.activeAlert)
    }

    // MARK: - Sheets

    func testASheetRaisedBehindAnAlertIsQueuedNotDropped() async {
        let coordinator = AlertCoordinator()

        coordinator.show(.error("busy"))
        coordinator.show(.saveProject(content: AnyView(EmptyView())))
        coordinator.dismiss()
        await settle()

        XCTAssertEqual(coordinator.activeAlert?.id, "saveProject")
    }

    func testSheetCasesAreClassifiedAsSheets() {
        XCTAssertTrue(AlertCoordinator.AlertType.saveProject(content: AnyView(EmptyView())).isSheet)
        XCTAssertTrue(AlertCoordinator.AlertType.settings(content: AnyView(EmptyView())).isSheet)
        XCTAssertTrue(AlertCoordinator.AlertType.proVideoFormatsInstall(codecName: "Avid DNxHD").isSheet)
        XCTAssertFalse(AlertCoordinator.AlertType.error("x").isSheet)
        XCTAssertFalse(AlertCoordinator.AlertType.duplicateMedia("x").isSheet)
        XCTAssertFalse(
            AlertCoordinator.AlertType.codecUnavailable(codecName: "Avid DNxHD", onInstall: {}).isSheet
        )
    }

    // MARK: - Missing Codec

    func testCodecAlertAndInstallSheetHaveDistinctIdentities() {
        // They are raised one after the other - the alert's Install button queues the
        // sheet - so sharing an id would make the queue treat them as one item.
        let alert = AlertCoordinator.AlertType.codecUnavailable(codecName: "Avid DNxHD", onInstall: {})
        let sheet = AlertCoordinator.AlertType.proVideoFormatsInstall(codecName: "Avid DNxHD")

        XCTAssertEqual(alert.id, "codecUnavailable")
        XCTAssertEqual(sheet.id, "proVideoFormatsInstall")
        XCTAssertNotEqual(alert.id, sheet.id)
    }

    func testInstallSheetRaisedFromTheAlertSurvivesTheQueue() async {
        // Tapping Install runs the action before SwiftUI dismisses the alert, so the
        // sheet is enqueued behind an alert that is still presenting. If the queue
        // dropped it, the button would silently do nothing.
        let coordinator = AlertCoordinator()

        coordinator.show(.codecUnavailable(codecName: "Avid DNxHD") {
            coordinator.show(.proVideoFormatsInstall(codecName: "Avid DNxHD"))
        })

        if case .codecUnavailable(_, let onInstall) = coordinator.activeAlert {
            onInstall()
        } else {
            return XCTFail("Expected the codec alert to be presenting")
        }

        coordinator.dismiss()
        await settle()

        XCTAssertEqual(coordinator.activeAlert?.id, "proVideoFormatsInstall")
    }

    // MARK: - Dismissal hook and Save sheet tracking

    private func saveSheet() -> AlertCoordinator.AlertType {
        .saveProject(content: AnyView(EmptyView()))
    }

    func testOnDismissRunsWhenThatAlertIsDismissed() {
        let coordinator = AlertCoordinator()
        var dismissed = 0

        coordinator.show(saveSheet(), onDismiss: { dismissed += 1 })
        XCTAssertEqual(dismissed, 0, "Showing is not dismissing")

        coordinator.dismiss()
        XCTAssertEqual(dismissed, 1)

        coordinator.dismiss()
        XCTAssertEqual(dismissed, 1, "A hook runs once, for its own alert")
    }

    func testQueuedAlertsOnDismissRunsWhenItIsDismissedNotBefore() async {
        let coordinator = AlertCoordinator()
        var dismissed = false

        coordinator.show(.error("first"))
        coordinator.show(saveSheet(), onDismiss: { dismissed = true })

        coordinator.dismiss() // the first alert
        await settle()
        XCTAssertEqual(coordinator.activeAlert?.id, "saveProject")
        XCTAssertFalse(dismissed, "The first alert's dismissal must not fire the queued one's hook")

        coordinator.dismiss()
        XCTAssertTrue(dismissed)
    }

    func testSaveSheetIsReportedWhileActiveAndWhileQueued() async {
        let coordinator = AlertCoordinator()
        XCTAssertFalse(coordinator.hasSaveSheetActiveOrQueued)

        coordinator.show(.error("busy"))
        XCTAssertFalse(coordinator.hasSaveSheetActiveOrQueued)

        coordinator.show(saveSheet())
        XCTAssertTrue(coordinator.hasSaveSheetActiveOrQueued, "Queued behind another alert still counts")

        coordinator.dismiss()
        await settle()
        XCTAssertTrue(coordinator.hasSaveSheetActiveOrQueued, "Now it is the one on screen")

        coordinator.dismiss()
        XCTAssertFalse(coordinator.hasSaveSheetActiveOrQueued)
    }
}


// MARK: - Save requests (quit / close)

@MainActor
final class SaveRequestTests: XCTestCase {

    func testAnswersOnlyOnce() {
        var answers: [Bool] = []
        let request = SaveRequest { answers.append($0) }
        XCTAssertTrue(request.isPending)

        request.finish(saved: true)
        request.finish(saved: false) // the sheet closing after it saved

        XCTAssertEqual(answers, [true])
        XCTAssertFalse(request.isPending)
    }

    /// Stands in for the view: answers every save request the way it is told to.
    private func answerRequests(saved: Bool?) -> NSObjectProtocol {
        NotificationCenter.default.addObserver(
            forName: .projectorSaveRequested, object: nil, queue: nil
        ) { note in
            if let saved { (note.object as? SaveRequest)?.finish(saved: saved) }
        }
    }

    func testContinuesAfterASuccessfulSaveAndClearsTheUnsavedFlag() {
        let observer = answerRequests(saved: true)
        defer { NotificationCenter.default.removeObserver(observer) }
        AppDelegate.hasUnsavedChanges = true
        defer { AppDelegate.hasUnsavedChanges = false }
        var continued = false

        SaveRequest.post { continued = true }

        XCTAssertTrue(continued)
        XCTAssertFalse(AppDelegate.hasUnsavedChanges)
    }

    func testDoesNotContinueWhenTheSaveWasCancelledOrFailed() {
        let observer = answerRequests(saved: false)
        defer { NotificationCenter.default.removeObserver(observer) }
        AppDelegate.hasUnsavedChanges = true
        defer { AppDelegate.hasUnsavedChanges = false }
        var continued = false

        SaveRequest.post { continued = true }

        XCTAssertFalse(continued, "Cancelling the Save sheet must cancel the quit or close")
        XCTAssertTrue(AppDelegate.hasUnsavedChanges)
    }

    func testDoesNotContinueWhileNobodyHasAnswered() {
        let observer = answerRequests(saved: nil)
        defer { NotificationCenter.default.removeObserver(observer) }
        var continued = false

        SaveRequest.post { continued = true }

        XCTAssertFalse(continued, "No fixed delay may stand in for an answer")
    }

    func testSheetDismissalAfterSavingDoesNotCountAsACancel() {
        // The Save sheet answers `saved` and is then dismissed, which fires the
        // coordinator's hook with a "not saved" answer that must be ignored.
        let coordinator = AlertCoordinator()
        var answers: [Bool] = []
        let request = SaveRequest { answers.append($0) }

        coordinator.show(.saveProject(content: AnyView(EmptyView())),
                         onDismiss: { request.finish(saved: false) })
        request.finish(saved: true)
        coordinator.dismiss()

        XCTAssertEqual(answers, [true])
    }

    func testCancellingTheSheetAnswersNotSaved() {
        let coordinator = AlertCoordinator()
        var answers: [Bool] = []
        let request = SaveRequest { answers.append($0) }

        coordinator.show(.saveProject(content: AnyView(EmptyView())),
                         onDismiss: { request.finish(saved: false) })
        coordinator.dismiss()

        XCTAssertEqual(answers, [false])
    }

    func testSavedLayoutIsReappliedOnlyWhenTheProjectIsReplaced() {
        XCTAssertFalse(ContentView.shouldReapplySavedUIState(
            fileURLChangedTo: URL(fileURLWithPath: "/tmp/Cue.projector")),
            "Saving gives the project a URL; it must not re-frame the timeline")
        XCTAssertTrue(ContentView.shouldReapplySavedUIState(fileURLChangedTo: nil),
                      "File > New from a saved project starts from default layout")
    }
}

// MARK: - Edit menu routing and text focus

@MainActor
final class EditCommandRoutingTests: XCTestCase {

    func testEveryCommandBelongsToTheFieldWhileTyping() {
        for command in EditCommand.allCases where command != .deselectAll {
            let route = EditCommandRouter.route(command, isEditingText: true, fromKeyboard: false)
            switch route {
            case .textUndo, .textRedo, .textAction: break
            default: XCTFail("\(command) must act on the text being edited, got \(route)")
            }
        }
        XCTAssertEqual(EditCommandRouter.route(.undo, isEditingText: true, fromKeyboard: false), .textUndo)
        XCTAssertEqual(EditCommandRouter.route(.redo, isEditingText: true, fromKeyboard: false), .textRedo)
    }

    func testNothingTouchesTheTimelineWhileTyping() {
        for command in EditCommand.allCases {
            if case .notify = EditCommandRouter.route(command, isEditingText: true, fromKeyboard: true) {
                XCTFail("\(command) reached the timeline while a field was being edited")
            }
        }
    }

    func testCommandsReachTheTimelineAndMediaPanelOtherwise() {
        let expected: [EditCommand: Notification.Name] = [
            .undo: .editUndo, .redo: .editRedo, .delete: .editDelete,
            .selectAll: .editSelectAll, .deselectAll: .editDeselectAll
        ]
        for (command, name) in expected {
            XCTAssertEqual(
                EditCommandRouter.route(command, isEditingText: false, fromKeyboard: false),
                .notify(name))
        }
    }

    /// The timeline has no clipboard, so Cut there could only lose the selection.
    func testClipboardCommandsActOnTextOnly() {
        for command in [EditCommand.cut, .copy, .paste] {
            XCTAssertEqual(EditCommandRouter.route(command, isEditingText: false, fromKeyboard: true), .nothing)
        }
    }

    func testOnlyUndoAndRedoReachTheProjectFromThePlayerWindow() {
        for command in EditCommand.allCases {
            let route = EditCommandRouter.route(
                command, isEditingText: false, fromKeyboard: true, isPlayerWindowKey: true)
            switch command {
            case .undo: XCTAssertEqual(route, .notify(.editUndo))
            case .redo: XCTAssertEqual(route, .notify(.editRedo))
            default: XCTAssertEqual(route, .nothing, "\(command) must not change the timeline behind the player")
            }
        }
    }

    func testDeleteKeyDeletesBackwardsInAFieldButTheMenuItemDeletesTheSelection() {
        XCTAssertEqual(
            EditCommandRouter.route(.delete, isEditingText: true, fromKeyboard: true),
            .textAction(#selector(NSResponder.deleteBackward(_:))))
        XCTAssertEqual(
            EditCommandRouter.route(.delete, isEditingText: true, fromKeyboard: false),
            .textAction(#selector(NSText.delete(_:))))
    }

    func testTextFocusDetection() {
        XCTAssertFalse(TextEditingFocus.isEditing(nil))
        XCTAssertFalse(TextEditingFocus.isEditing(NSView()))

        let fieldEditor = NSTextView()
        fieldEditor.isFieldEditor = true
        XCTAssertTrue(TextEditingFocus.isEditing(fieldEditor))

        let editable = NSTextView()
        editable.isEditable = true
        XCTAssertTrue(TextEditingFocus.isEditing(editable))

        let readOnly = NSTextView()
        readOnly.isEditable = false
        XCTAssertFalse(TextEditingFocus.isEditing(readOnly))
        // Not editing, but Copy is still for the text and not for the timeline.
        XCTAssertTrue(TextEditingFocus.ownsEditCommands(readOnly, in: nil, modal: nil))
        XCTAssertFalse(TextEditingFocus.ownsEditCommands(NSView(), in: nil, modal: nil))
        XCTAssertTrue(TextEditingFocus.ownsEditCommands(NSView(), in: nil, modal: NSWindow()))

        XCTAssertTrue(TextEditingFocus.isEditing(NSTextField()))
    }
}

// MARK: - Space in a text field

/// Space is the transport's window-wide shortcut. These tests drive a real
/// SwiftUI field next to a real shortcut button.
@MainActor
final class SpaceInTextFieldTests: XCTestCase {

    private final class Model: ObservableObject {
        @Published var text = ""
        @Published var shortcutFired = 0
    }

    private struct Probe: View {
        @ObservedObject var model: Model
        var body: some View {
            VStack {
                TextField("Name", text: $model.text)
                Button("Play") { model.shortcutFired += 1 }
                    .keyboardShortcut(.space, modifiers: [])
            }
            .frame(width: 300, height: 100)
        }
    }

    private func textField(in view: NSView) -> NSTextField? {
        if let field = view as? NSTextField, field.isEditable { return field }
        for subview in view.subviews {
            if let field = textField(in: subview) { return field }
        }
        return nil
    }

    private func keyEvent(_ characters: String, keyCode: UInt16, window: NSWindow,
                          modifiers: NSEvent.ModifierFlags = []) throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0,
            windowNumber: window.windowNumber, context: nil, characters: characters,
            charactersIgnoringModifiers: characters, isARepeat: false, keyCode: keyCode))
    }

    private func makeWindow(model: Model) async throws -> (NSWindow, NSTextField) {
        let window = NSWindow(contentRect: CGRect(x: 100, y: 100, width: 300, height: 100),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: Probe(model: model))
        window.orderFront(nil)
        try await Task.sleep(nanoseconds: 300_000_000)
        let field = try XCTUnwrap(textField(in: try XCTUnwrap(window.contentView)))
        return (window, field)
    }

    func testSpaceIsTypedAndDoesNotStartThePlaybackShortcut() async throws {
        let model = Model()
        let (window, field) = try await makeWindow(model: model)
        defer { window.orderOut(nil) }
        XCTAssertTrue(window.makeFirstResponder(field))
        XCTAssertTrue(TextEditingFocus.isEditing(window.firstResponder))
        let editor = try XCTUnwrap(window.firstResponder as? NSTextView)

        let delivered = NSApp.deliverSpaceToTextBeingEdited(
            try keyEvent(" ", keyCode: 49, window: window))

        XCTAssertTrue(delivered)
        XCTAssertEqual(editor.string, " ", "The space must arrive in the field")
        XCTAssertEqual(model.shortcutFired, 0, "Typing must not drive the transport")
    }

    func testSpaceIsLeftAloneWhenNothingIsBeingEdited() async throws {
        let model = Model()
        let (window, _) = try await makeWindow(model: model)
        defer { window.orderOut(nil) }
        window.makeFirstResponder(nil)

        let delivered = NSApp.deliverSpaceToTextBeingEdited(
            try keyEvent(" ", keyCode: 49, window: window))

        XCTAssertFalse(delivered, "With no field focused the shortcut keeps working")
    }

    func testOnlyAPlainSpaceIsDeliveredDirectly() async throws {
        let model = Model()
        let (window, field) = try await makeWindow(model: model)
        defer { window.orderOut(nil) }
        XCTAssertTrue(window.makeFirstResponder(field))

        XCTAssertFalse(NSApp.deliverSpaceToTextBeingEdited(
            try keyEvent(" ", keyCode: 49, window: window, modifiers: .command)))
        // Return and Escape must stay available to a sheet's default and
        // cancel buttons even while a field is focused.
        XCTAssertFalse(NSApp.deliverSpaceToTextBeingEdited(
            try keyEvent("\r", keyCode: 36, window: window)))
        XCTAssertFalse(NSApp.deliverSpaceToTextBeingEdited(
            try keyEvent("\u{1b}", keyCode: 53, window: window)))
    }

    func testFieldUndoRevertsTypingWithoutTouchingTheWindowsUndoManager() async throws {
        // Edit > Undo while typing goes to the field editor's own manager, which
        // is separate from the window's - the one the timeline registers on.
        let model = Model()
        let (window, field) = try await makeWindow(model: model)
        defer { window.orderOut(nil) }
        XCTAssertTrue(window.makeFirstResponder(field))
        let editor = try XCTUnwrap(window.firstResponder as? NSTextView)
        XCTAssertFalse(editor.undoManager === window.undoManager)

        editor.insertText("abc", replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertEqual(editor.string, "abc")
        editor.undoManager?.undo()

        XCTAssertEqual(editor.string, "")
    }
}

// MARK: - Quitting Behind Sheets

@MainActor
final class QuitBehindSheetsTests: XCTestCase {

    /// AppKit refuses to quit while a sheet is up, so the action has to wait.
    func testActionWaitsForTheSheetToGo() async {
        var looks = 0
        let done = expectation(description: "ran")
        SheetClearance.whenClear(isSheetUp: { looks += 1; return looks < 3 }) { done.fulfill() }
        await fulfillment(of: [done], timeout: 5)
        XCTAssertEqual(looks, 3)
    }

    func testActionIsDroppedWhenASheetStays() async throws {
        var ran = false
        SheetClearance.whenClear(polls: 2, isSheetUp: { true }) { ran = true }
        try await Task.sleep(nanoseconds: 400_000_000)
        XCTAssertFalse(ran)
    }

    func testDismissAllEmptiesTheQueueAndAnswersEveryone() async throws {
        let alerts = AlertCoordinator()
        var answered: [String] = []
        alerts.show(.error("one")) { answered.append("one") }
        alerts.show(.error("two")) { answered.append("two") }
        alerts.dismissAll()
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertNil(alerts.activeAlert)
        XCTAssertEqual(answered, ["one", "two"])
    }

    func testCloseGuardAsksFirstAndForwardsTheRest() {
        final class Original: NSObject, NSWindowDelegate {
            var resized = 0
            func windowDidResize(_ notification: Notification) { resized += 1 }
        }
        let original = Original()
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 50, height: 50),
                              styleMask: [.titled, .closable], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        var asked = 0
        let closeGuard = WindowCloseGuard(original: original) { _ in asked += 1; return false }
        window.delegate = closeGuard
        XCTAssertFalse(closeGuard.windowShouldClose(window))
        XCTAssertEqual(asked, 1)
        window.setContentSize(NSSize(width: 80, height: 80))
        XCTAssertEqual(original.resized, 1)
        window.delegate = nil
    }
}
