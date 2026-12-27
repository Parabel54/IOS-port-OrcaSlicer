import XCTest
import UIKit

final class WorkspaceUITests: XCTestCase {
    @MainActor
    private func workspaceNavigation(_ app: XCUIApplication) -> [XCUIElement] {
        [app.buttons["File and project actions"], app.buttons["print-settings"],
         app.buttons["Prepare"], app.buttons["Preview"], app.buttons["Device"]]
    }

    @MainActor
    private func waitForStableLayout(_ app: XCUIApplication, elements: [XCUIElement],
                                     landscape: Bool = false, timeout: TimeInterval = 15,
                                     file: StaticString = #filePath, line: UInt = #line) {
        var previous: [CGRect] = []
        var stableSince = ProcessInfo.processInfo.systemUptime
        let layout = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            let bounds = app.frame.integral
            guard app.state == .runningForeground, (bounds.width > bounds.height) == landscape,
                  elements.allSatisfy({ $0.exists && $0.isHittable && bounds.contains($0.frame) && !$0.frame.isEmpty }) else {
                previous = []
                return false
            }
            let current = [bounds] + elements.map { $0.frame.integral }
            if current != previous {
                previous = current
                stableSince = ProcessInfo.processInfo.systemUptime
            }
            return ProcessInfo.processInfo.systemUptime - stableSince >= 1
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [layout], timeout: timeout), .completed,
                       "The visible controls must settle within the display before capture", file: file, line: line)
    }

    @MainActor
    private func attachScreenshot(_ name: String, screenshot: XCUIScreenshot? = nil) {
        // Capture the whole display. XCUIApplication.screenshot() can crop the
        // rotated window even after its accessibility frames report landscape.
        let attachment = XCTAttachment(screenshot: screenshot ?? XCUIScreen.main.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    @MainActor
    private func captureOpenPreviewControls(_ app: XCUIApplication) {
        let close = app.buttons["Hide preview controls"]
        let upperLayer = app.sliders["Upper preview layer"]
        let export = app.buttons["Export G-code"]
        waitForStableLayout(app, elements: workspaceNavigation(app) + [close, upperLayer, export])
        XCTAssertLessThanOrEqual(app.buttons["Device"].frame.maxY, upperLayer.frame.minY,
                                 "The layer slider must stay below the navigation tabs")
        XCTAssertLessThanOrEqual(upperLayer.frame.maxY, close.frame.minY,
                                 "The upper-layer slider must stay above the open controls")
        XCTAssertLessThanOrEqual(close.frame.maxY, export.frame.minY,
                                 "The open panel must leave the export row clear")
        attachScreenshot("preview-controls-open")
    }

    @MainActor
    private func captureDevice(_ app: XCUIApplication) {
        let cloud = app.staticTexts["Orca Cloud"].firstMatch
        waitForStableLayout(app, elements: workspaceNavigation(app) + [cloud])
        attachScreenshot("device-overview")

        let connect = app.buttons["Connect"]
        let upload = app.buttons["Upload G-code"]
        let content = app.scrollViews.firstMatch
        for _ in 0..<6 where !connect.isHittable || !upload.isHittable { content.swipeUp() }
        waitForStableLayout(app, elements: workspaceNavigation(app) + [connect, upload])
        XCTAssertTrue(connect.isEnabled)
        XCTAssertTrue(upload.isEnabled, "Switching tabs must retain the successfully sliced G-code")
        attachScreenshot("device-printer-controls")
    }

    @MainActor
    private func exerciseObjectSettings(_ app: XCUIApplication) {
        let inline = app.frame.width >= 860
        let done = app.buttons["Done"].firstMatch
        if !inline { app.buttons["print-settings"].tap() }
        let title = app.staticTexts["Print settings"].firstMatch
        let global = app.buttons["Global"].firstMatch
        let objects = app.buttons["Objects"].firstMatch
        let header = [title, global, objects] + (inline ? workspaceNavigation(app) : [done])
        waitForStableLayout(app, elements: header)
        XCTAssertLessThanOrEqual(title.frame.maxY, objects.frame.minY,
                                 "The settings scope control must stay below the toolbar")
        XCTAssertLessThanOrEqual(global.frame.maxX, objects.frame.minX + 1,
                                 "Both settings scopes must have distinct tap targets")
        if inline {
            XCTAssertLessThanOrEqual(app.buttons["Prepare"].frame.maxY, title.frame.minY)
            XCTAssertLessThanOrEqual(objects.frame.maxX, app.buttons["slice-plate"].frame.minX,
                                     "The inline settings sidebar must leave the workspace actions clear")
        } else {
            XCTAssertFalse(done.frame.intersects(title.frame), "The compact title must leave room for Done")
        }
        attachScreenshot("settings-global")
        objects.tap()

        let frequent = app.buttons["Frequent"].firstMatch
        let selected = app.descendants(matching: .any)["settings-selected-object"].firstMatch
        waitForStableLayout(app, elements: header + [frequent, selected])
        let target = app.descendants(matching: .any)["settings-override-target"].firstMatch
        if !target.exists {
            // A loaded model may leave all objects selected. Pick the model
            // before checking controls that require an individual object.
            selected.tap()
            let fixture = app.buttons["Orca import regression"].firstMatch
            XCTAssertTrue(fixture.waitForExistence(timeout: 10))
            fixture.tap()
        }
        waitForStableLayout(app, elements: header + [selected, target])
        XCTAssertLessThanOrEqual(objects.frame.maxY, selected.frame.minY)
        XCTAssertLessThanOrEqual(selected.frame.maxY, target.frame.minY + 1)
        attachScreenshot("settings-objects")
        if inline { global.tap() } else { done.tap() }
        waitForStableLayout(app, elements: workspaceNavigation(app) + [app.buttons["slice-plate"]])
    }

    @MainActor
    private func openSlicedPreview(_ app: XCUIApplication, replacingProject: Bool = false) {
        let cancel = app.buttons["Cancel"].firstMatch
        XCTAssertTrue(cancel.waitForExistence(timeout: 180), "System document picker must present")
        cancel.tap()
        if replacingProject {
            let replace = app.buttons["replace-open-model"]
            XCTAssertTrue(replace.waitForExistence(timeout: 30))
            XCTAssertTrue(app.buttons["save-and-open-model"].exists)
            attachScreenshot("open-project-review")
            replace.tap()
            let hidden = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in !replace.exists }, object: nil)
            XCTAssertEqual(XCTWaiter.wait(for: [hidden], timeout: 30), .completed)
        }
        let slice = app.buttons["slice-plate"]
        let imported = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            slice.exists && slice.isEnabled && slice.isHittable
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [imported], timeout: 180), .completed,
                       "The native picker must finish import and dismiss before rotation")
        slice.tap()
        let export = app.buttons["Export G-code"]
        let preview = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            app.state == .runningForeground && export.exists && export.isHittable
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [preview], timeout: 180), .completed,
                       "The app must slice the imported model and present its processed preview")
    }

    @MainActor
    private func exerciseDockPlugin(_ app: XCUIApplication) {
        let files = app.buttons["File and project actions"]
        for action in ["Hide", "Close"] {
            waitForStableLayout(app, elements: [files])
            files.tap()
            let run = app.buttons["Dock Panel Demo"]
            XCTAssertTrue(run.waitForExistence(timeout: 12))
            run.tap()
            let page = app.webViews.firstMatch
            XCTAssertTrue(page.waitForExistence(timeout: 20))
            let populated = page.staticTexts.matching(NSPredicate(
                format: "label CONTAINS 'object(s), refreshed' AND NOT (label BEGINSWITH '0 ')")).firstMatch
            XCTAssertTrue(populated.waitForExistence(timeout: 20), "The plugin must see the imported model")
            let button = page.buttons[action]
            waitForStableLayout(app, elements: [page.buttons["Refresh"], button])
            if action == "Hide" { attachScreenshot("bundled-plugin-plate") }
            button.tap()
            XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(
                predicate: NSPredicate(format: "exists == false"), object: page)], timeout: 10), .completed)
        }
    }

    @MainActor
    private func exerciseSaveAs(_ app: XCUIApplication) {
        let dial = app.buttons["speed-dial"]
        waitForStableLayout(app, elements: [dial])
        dial.tap()
        let search = app.searchFields.firstMatch
        XCTAssertTrue(search.waitForExistence(timeout: 10))
        search.tap()
        search.typeText("save project as")
        let action = app.buttons["action-save-as"]
        XCTAssertTrue(action.waitForExistence(timeout: 8))
        action.tap()
        let prompt = app.alerts["Save project as"]
        XCTAssertTrue(prompt.waitForExistence(timeout: 8))
        XCTAssertTrue(prompt.textFields.firstMatch.exists)
        prompt.buttons["Choose location…"].tap()
        let dismissed = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: prompt)
        XCTAssertEqual(XCTWaiter.wait(for: [dismissed], timeout: 10), .completed)
        let cancel = app.buttons["Cancel"].firstMatch
        XCTAssertTrue(cancel.waitForExistence(timeout: 45), "A fresh 3MF must reach the native Files destination picker")
        cancel.tap()
        let slice = app.buttons["slice-plate"]
        waitForStableLayout(app, elements: [slice, dial])
        XCTAssertTrue(slice.isEnabled, "Cancelling Save As must leave the imported project editable")
    }

    @MainActor
    func testPreviewNavigation() {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
        let app = XCUIApplication(bundleIdentifier: "com.orcaslicer.ios")
        app.launchArguments = ["--test-document-import", "--test-native-picker", "--test-preview-memory-warning"]
        app.launch()
        openSlicedPreview(app)
        XCTAssertFalse(app.staticTexts["Slice the plate to preview toolpaths"].exists, "Memory pressure must retain the successful slice")
        XCTAssertTrue(app.buttons["camera-home"].isHittable)
        XCTAssertTrue(app.otherElements["Navigation cube"].exists)
        app.buttons["camera-home"].tap()
        app.buttons["Preview controls"].tap()
        XCTAssertTrue(app.buttons["Hide preview controls"].waitForExistence(timeout: 10))
        captureOpenPreviewControls(app)
        XCTAssertEqual(app.sliders.matching(identifier: "Upper preview layer").count, 1,
                       "Preview controls must not duplicate the upper-layer slider")
        XCTAssertTrue(app.sliders["Toolpath move"].exists)
        let playback = app.buttons["toolhead-playback"]
        let controls = app.scrollViews["preview-controls-content"]
        for _ in 0..<3 where !playback.isHittable { controls.swipeUp() }
        XCTAssertTrue(playback.isHittable)
        let manual = app.sliders["Toolpath move"]
        for _ in 0..<3 where !manual.isHittable { controls.swipeDown() }
        XCTAssertTrue(manual.isHittable)
        manual.adjust(toNormalizedSliderPosition: 0.5)
        let beforeStep = manual.value as? String
        app.buttons["Next toolpath move"].tap()
        XCTAssertNotEqual(manual.value as? String, beforeStep, "Manual controls must advance exactly one move")
        app.buttons["Previous toolpath move"].tap()
        XCTAssertFalse(app.progressIndicators["preview-building"].exists,
                       "Manual move changes must reuse the cached toolpath buffers")
        XCTAssertEqual(playback.label, "Play", "Manual scrubbing must not start automatic playback")
        for _ in 0..<3 where !playback.isHittable { controls.swipeUp() }
        playback.tap()
        let playing = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            playback.label == "Pause"
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [playing], timeout: 5), .completed)
        let toolpath = app.sliders["Toolpath move"]
        let initialPosition = toolpath.value as? String
        let advanced = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            toolpath.value as? String != initialPosition
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [advanced], timeout: 10), .completed,
                       "Playback must advance the real toolpath cursor")
        playback.tap()
        XCTAssertEqual(playback.label, "Play")
        playback.tap()
        XCTAssertEqual(playback.label, "Pause")
        XCUIDevice.shared.press(.home)
        let background = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            app.state == .runningBackground || app.state == .runningBackgroundSuspended
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [background], timeout: 10), .completed,
                       "The sliced viewport must survive entering the background")
        app.activate()
        waitForStableLayout(app, elements: workspaceNavigation(app) + [playback, app.buttons["Export G-code"]])
        XCTAssertEqual(playback.label, "Play", "Suspending the app must pause automatic toolhead motion")
        XCTAssertTrue(app.otherElements["Navigation cube"].exists)
        XCTAssertFalse(app.staticTexts["Slice the plate to preview toolpaths"].exists)
        attachScreenshot("preview-resumed")
        playback.tap()
        app.sliders["Upper preview layer"].adjust(toNormalizedSliderPosition: 0.5)
        XCTAssertEqual(playback.label, "Play", "Changing layer bounds must stop playback")
        let information = app.buttons["Model and slice information"]
        XCTAssertTrue(information.isHittable)
        XCTAssertFalse(information.frame.intersects(app.otherElements["Navigation cube"].frame),
                       "The information action must not cover the navigation cube")
        for title in ["Prepare", "Preview", "Device"] {
            XCTAssertTrue(app.buttons[title].isHittable, "Main tabs must remain visible above Preview controls")
        }
        let files = app.buttons["File and project actions"]
        XCTAssertTrue(files.isHittable, "Preview controls must leave the Files action reachable")
        XCTAssertTrue(app.buttons["Export G-code"].isHittable, "Preview controls must leave Export reachable")
        files.tap()
        XCTAssertTrue(app.buttons["Open model…"].waitForExistence(timeout: 10))
        app.buttons["Open model…"].tap()
        openSlicedPreview(app, replacingProject: true)
        app.buttons["Preview controls"].tap()
        XCTAssertTrue(app.buttons["Hide preview controls"].waitForExistence(timeout: 10))
        let settled = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            !app.progressIndicators["preview-building"].exists
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [settled], timeout: 60), .completed)
        app.buttons["Hide preview controls"].tap()
        waitForStableLayout(app, elements: workspaceNavigation(app) + [app.buttons["Export G-code"]])
        attachScreenshot("preview-navigation")
        let action = app.buttons["preview-layer-action"]
        XCTAssertTrue(action.waitForExistence(timeout: 5))
        action.tap()
        XCTAssertTrue(app.navigationBars["Layer action"].waitForExistence(timeout: 8))
        attachScreenshot("preview-layer-actions")
        app.buttons["Cancel"].firstMatch.tap()
        waitForStableLayout(app, elements: workspaceNavigation(app) + [app.buttons["Export G-code"]])
        app.buttons["Device"].tap()
        captureDevice(app)
        XCTAssertTrue(app.buttons["Prepare"].isHittable)
        app.buttons["Prepare"].tap()
        XCTAssertTrue(app.buttons["slice-plate"].isHittable)
        XCTAssertTrue(app.buttons["camera-home"].isHittable, "Home must remain visible in Prepare without scrolling tools")
        app.buttons["camera-home"].tap()
        exerciseObjectSettings(app)
        exerciseDockPlugin(app)
        exerciseSaveAs(app)
        let dial = app.buttons["speed-dial"]
        waitForStableLayout(app, elements: [dial])
        dial.tap()
        let search = app.searchFields.firstMatch
        XCTAssertTrue(search.waitForExistence(timeout: 10))
        search.tap()
        search.typeText("preview controls")
        let controlsAction = app.buttons["action-controls"]
        let pin = app.buttons["favorite-controls"]
        waitForStableLayout(app, elements: [controlsAction, pin])
        if pin.label.hasPrefix("Pin ") { pin.tap() }
        XCTAssertTrue(app.staticTexts["Favorites"].firstMatch.waitForExistence(timeout: 6) ||
                      app.staticTexts["FAVORITES"].firstMatch.exists || pin.label.hasPrefix("Unpin "))
        attachScreenshot("speed-dial")
        controlsAction.tap()
        XCTAssertTrue(app.buttons["Hide preview controls"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.sliders["Upper preview layer"].exists)
    }

    @MainActor
    func testDesktopSupportPreview() {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
        let app = XCUIApplication(bundleIdentifier: "com.orcaslicer.ios")
        app.launchArguments = ["--test-document-import", "--test-desktop-support"]
        app.launch()
        let jump = app.buttons["preview-jump-to-layer"]
        let loaded = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            jump.exists && jump.label.contains("130 / 130") && app.buttons["Preview controls"].isHittable
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [loaded], timeout: 180), .completed)
        waitForStableLayout(app, elements: workspaceNavigation(app) + [jump])
        attachScreenshot("desktop-ad5x-support-full")
        app.buttons["Preview controls"].tap()
        let controls = app.scrollViews["preview-controls-content"]
        XCTAssertTrue(controls.waitForExistence(timeout: 10))
        let types = app.buttons["preview-line-types"]
        for _ in 0..<4 where !types.isHittable { controls.swipeUp() }
        XCTAssertTrue(types.isHittable)
        types.tap()
        let support = app.buttons["Hide Support"]
        let interface = app.buttons["Hide Support interface"]
        for _ in 0..<6 where !support.isHittable { controls.swipeUp(velocity: .slow) }
        XCTAssertTrue(support.isHittable)
        XCTAssertTrue(interface.exists)
        attachScreenshot("desktop-ad5x-support-filters")
        support.tap()
        XCTAssertTrue(app.buttons["Show Support"].waitForExistence(timeout: 10))
        XCTAssertTrue(interface.exists, "Hiding the support body must leave the interface visible")
        app.buttons["Hide preview controls"].tap()
        waitForStableLayout(app, elements: workspaceNavigation(app) + [jump])
        attachScreenshot("desktop-ad5x-support-hidden")
    }

    @MainActor
    func testGCodePreview() {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
        let app = XCUIApplication(bundleIdentifier: "com.orcaslicer.ios")
        app.launchArguments = ["--test-document-import", "--test-gcode-import"]
        app.launch()
        let opened = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            app.state == .runningForeground && app.buttons["Export G-code"].isHittable &&
                app.sliders["Upper preview layer"].exists
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [opened], timeout: 180), .completed,
                       "Opening G-code must produce a preview without loading or slicing a model")
        let closeWindow = app.buttons["hide-gcode-window"]
        if closeWindow.exists { closeWindow.tap() }
        let view = app.buttons["viewport-view-menu"]
        XCTAssertTrue(view.isHittable)
        view.tap()
        let source = app.descendants(matching: .any).matching(NSPredicate(
            format: "identifier == %@ OR label == %@", "preview-gcode-source", "Show G-code Window")).firstMatch
        XCTAssertTrue(source.waitForExistence(timeout: 5))
        source.tap()
        XCTAssertTrue(app.scrollViews["preview-gcode-source-lines"].waitForExistence(timeout: 5),
                      "View must show the source without opening the controls panel")
        XCTAssertFalse(app.buttons["Hide preview controls"].exists)
        let command = app.staticTexts["selected-gcode-command"]
        XCTAssertTrue(command.waitForExistence(timeout: 5))
        XCTAssertTrue(command.label.hasPrefix("G1 "), "Expected a real extrusion command from the cube")
        let originalLine = command.value as? String
        XCTAssertNotNil(originalLine)
        let layer = app.staticTexts["gcode-command-layer"]
        XCTAssertTrue(layer.exists)
        let originalLayer = layer.label
        attachScreenshot("source-at-top-layer")
        app.sliders["Upper preview layer"].adjust(toNormalizedSliderPosition: 0.5)
        let moved = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            command.exists && command.label.hasPrefix("G1 ") && (command.value as? String) != originalLine &&
                layer.exists && layer.label != originalLayer
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [moved], timeout: 10), .completed)
        attachScreenshot("source-at-middle-layer")

        app.buttons["Preview controls"].tap()
        XCTAssertTrue(app.buttons["Hide preview controls"].waitForExistence(timeout: 10))
        let rendered = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            app.state == .runningForeground && !app.progressIndicators["preview-building"].exists
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [rendered], timeout: 60), .completed)
        let controls = app.scrollViews["preview-controls-content"]
        let manual = app.sliders["Toolpath move"]
        for _ in 0..<4 where !manual.isHittable { controls.swipeUp(velocity: .slow) }
        XCTAssertTrue(manual.isHittable)
        let lastExtrusion = command.value as? String
        manual.adjust(toNormalizedSliderPosition: 0.4)
        let scrubbed = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            guard command.exists, let line = command.value as? String else { return false }
            return line != lastExtrusion
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [scrubbed], timeout: 10), .completed)
        let manualLine = command.value as? String
        let playback = app.buttons["toolhead-playback"]
        for _ in 0..<3 where !playback.isHittable { controls.swipeUp(velocity: .slow) }
        XCTAssertTrue(playback.isHittable)
        playback.tap()
        let advancing = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            guard command.exists, let line = command.value as? String else { return false }
            return line != manualLine
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [advancing], timeout: 10), .completed)
        if playback.label == "Pause" { playback.tap() }
        closeWindow.tap()
        XCTAssertFalse(command.exists)
        XCTAssertTrue(app.buttons["Hide preview controls"].exists,
                      "Hiding source commands must leave the scrubber and filters open")
        let estimation = app.buttons["preview-estimation"]
        for _ in 0..<3 where !estimation.isHittable { controls.swipeUp() }
        XCTAssertTrue(estimation.isHittable)
        estimation.tap()
        let details = app.descendants(matching: .any)
        XCTAssertTrue(details["preview-estimated-duration"].waitForExistence(timeout: 5))
        XCTAssertTrue(details["preview-model-filament"].exists)
        app.buttons["Hide preview controls"].tap()
        waitForStableLayout(app, elements: workspaceNavigation(app) + [app.buttons["Export G-code"]])
        attachScreenshot("standalone-gcode-preview")
        XCTAssertFalse(app.buttons["preview-layer-action"].exists, "An external job is read-only")
        let jump = app.buttons["preview-jump-to-layer"]
        jump.tap()
        let prompt = app.alerts["Jump to layer"]
        let number = prompt.textFields.firstMatch
        XCTAssertTrue(number.waitForExistence(timeout: 8))
        number.tap()
        number.typeText("2")
        let go = prompt.buttons["Go"]
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "enabled == true"), object: go)], timeout: 5), .completed)
        go.tap()
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(
            predicate: NSPredicate { _, _ in jump.label.contains("2 /") }, object: nil)], timeout: 8), .completed)
        app.buttons["Prepare"].tap()
        XCTAssertFalse(app.buttons["slice-plate"].isEnabled, "The viewed G-code must not become an editable mesh")
    }

    @MainActor
    func testTabletLandscape() {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
        let app = XCUIApplication(bundleIdentifier: "com.orcaslicer.ios")
        app.launchArguments = ["--test-view-metadata", "--test-document-import", "--test-native-picker"]
        app.launch()
        openSlicedPreview(app)
        let slice = app.buttons["slice-plate"]
        XCTAssertTrue(app.sliders["Upper preview layer"].exists)
        XCTAssertTrue(app.buttons["Prepare"].isHittable)
        XCTAssertTrue(app.buttons["Preview"].isHittable)
        XCTAssertTrue(app.buttons["Device"].isHittable)
        app.buttons["Preview controls"].tap()
        XCTAssertTrue(app.buttons["Hide preview controls"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.buttons["Prepare"].isHittable, "Preview filters must not cover the main tabs")
        XCTAssertTrue(app.buttons["Device"].isHittable)
        app.buttons["Hide preview controls"].tap()
        waitForStableLayout(app, elements: workspaceNavigation(app) + [app.buttons["Export G-code"]])
        attachScreenshot("toolpath-preview")
        app.buttons["Prepare"].tap()
        let tools = app.scrollViews["viewport-tools"]
        XCTAssertTrue(tools.waitForExistence(timeout: 10))
        let assembly = app.buttons["assembly-view"]
        for _ in 0..<4 {
            if assembly.isHittable { break }
            tools.swipeLeft()
        }
        XCTAssertTrue(assembly.isHittable)
        assembly.tap()
        let back = app.buttons["assembly-back"]
        let reset = app.buttons["assembly-reset"]
        waitForStableLayout(app, elements: [back, reset])
        attachScreenshot("assembly-view")
        reset.tap()
        back.tap()
        waitForStableLayout(app, elements: workspaceNavigation(app))
        app.buttons["Preview"].tap()
        let export = app.buttons["Export G-code"]
        waitForStableLayout(app, elements: workspaceNavigation(app) + [export])
        XCTAssertTrue(app.sliders["Upper preview layer"].exists, "Assembly inspection must preserve the slice")
        app.buttons["Prepare"].tap()
        let add = app.buttons["model-library-shortcut"]
        XCTAssertTrue(tools.waitForExistence(timeout: 10))
        for _ in 0..<4 {
            if add.isHittable { break }
            tools.swipeRight()
        }
        add.tap()
        XCTAssertTrue(app.buttons["add-primitive"].waitForExistence(timeout: 10))
        app.buttons["add-primitive"].tap()
        XCTAssertTrue(slice.waitForExistence(timeout: 10))
        app.buttons["Objects and tools"].tap()
        XCTAssertTrue(app.buttons["mesh-tools"].waitForExistence(timeout: 10))
        app.buttons["mesh-tools"].tap()
        XCTAssertTrue(app.buttons["repair-mesh"].waitForExistence(timeout: 10))
        app.buttons["repair-mesh"].tap()
        let edited = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            app.state == .runningForeground && slice.exists && slice.isEnabled && slice.isHittable
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [edited], timeout: 180), .completed,
                       "Native mesh editing must finish and dismiss its inspector")
        XCUIDevice.shared.orientation = .landscapeRight
        defer { XCUIDevice.shared.orientation = .portrait }
        let navigation = workspaceNavigation(app)
        let anchors = navigation + [app.staticTexts["OrcaSlicer"].firstMatch, app.buttons["camera-home"], slice]
        waitForStableLayout(app, elements: anchors, landscape: true, timeout: 60)
        // Verify taps on both sides after rotating, beyond accessibility frame visibility.
        app.buttons["Device"].tap()
        waitForStableLayout(app, elements: navigation + [app.staticTexts["Orca Cloud"].firstMatch], landscape: true)
        app.buttons["Prepare"].tap()
        waitForStableLayout(app, elements: anchors, landscape: true)
        let bounds = app.frame
        var landscapeScreenshot: XCUIScreenshot?
        let display = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            let screen = XCUIScreen.main.screenshot()
            let size = screen.image.size
            guard size.width > size.height,
                  abs(size.width / size.height - bounds.width / bounds.height) < 0.05 else { return false }
            landscapeScreenshot = screen
            return true
        }, object: nil)
        guard XCTWaiter.wait(for: [display], timeout: 15) == .completed,
              let landscapeScreenshot else {
            attachScreenshot("tablet-rotation-diagnostic")
            XCTFail("The screenshot must match the settled landscape display")
            return
        }
        attachScreenshot("tablet-landscape", screenshot: landscapeScreenshot)
    }
}
