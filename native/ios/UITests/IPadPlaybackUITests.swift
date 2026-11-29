import XCTest

final class IPadPlaybackUITests: XCTestCase {
    private let app = XCUIApplication()
    private let albumName = "iPad fixture \(UUID().uuidString.prefix(8))"

    override func setUpWithError() throws {
        continueAfterFailure = false
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .pad)
        XCUIDevice.shared.orientation = .landscapeLeft

        if try findAppContainer() == nil {
            app.launch()
            app.terminate()
        }
        let appContainer = try XCTUnwrap(findAppContainer())
        let fixturePath = "Documents/Downloads/\(albumName)"
        let dir = appContainer.appendingPathComponent(fixturePath)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { [self] in
            // Simulator can relocate the data container when launching the tested app.
            if let fixture = try findAppContainer()?.appendingPathComponent(fixturePath),
               FileManager.default.fileExists(atPath: fixture.path) {
                try FileManager.default.removeItem(at: fixture)
            }
        }

        let audio = Self.silentWAV()
        for (index, title) in ["One", "Two", "Three"].enumerated() {
            let url = dir.appendingPathComponent("Playback Test - \(title).wav")
            try audio.write(to: url)
            try FileManager.default.setAttributes(
                [.modificationDate: Date(timeIntervalSince1970: Double(1_700_000_000 - index))],
                ofItemAtPath: url.path
            )
        }
        try Data("[00:00.00]Opening line\n[00:30.00]Jump here".utf8)
            .write(to: dir.appendingPathComponent("Playback Test - One.lrc"))
    }

    override func tearDownWithError() throws {
        app.terminate()
        XCUIDevice.shared.orientation = .portrait
    }

    private func findAppContainer() throws -> URL? {
        let bundleID = "com.alger.music.ios.full"
        let containers = URL(fileURLWithPath: NSHomeDirectory()).deletingLastPathComponent()
        return try FileManager.default.contentsOfDirectory(at: containers, includingPropertiesForKeys: nil)
            .first { candidate in
                let metadata = candidate.appendingPathComponent(".com.apple.mobile_container_manager.metadata.plist")
                return NSDictionary(contentsOf: metadata)?["MCMMetadataIdentifier"] as? String == bundleID
            }
    }

    func testPlayerReplacesMiniBarAndKeepsQueueOnRotation() {
        app.launch()
        let library = app.buttons["adaptive-sidebar-item-library"]
        XCTAssertTrue(library.waitForExistence(timeout: 10))
        library.tap()
        XCTAssertTrue(app.buttons["Settings"].isHittable)
        XCTAssertTrue(app.buttons["Downloads"].isHittable)
        app.buttons["Albums"].tap()
        app.staticTexts[albumName].tap()
        let firstTrack = app.buttons["Play One"]
        XCTAssertTrue(firstTrack.waitForExistence(timeout: 10))
        firstTrack.tap()

        let miniPlayer = app.buttons["Open Now Playing"]
        XCTAssertTrue(miniPlayer.waitForExistence(timeout: 5))
        XCTAssertLessThan(miniPlayer.frame.width, 480)
        miniPlayer.tap()

        let closePanel = app.buttons["Close player panel"]
        XCTAssertTrue(closePanel.waitForExistence(timeout: 5))
        XCTAssertFalse(miniPlayer.exists, "The center column must have no mini player while docked.")
        XCTAssertTrue(library.isHittable, "The sidebar remains available beside the player.")
        let pause = app.buttons["Pause"]
        XCTAssertTrue(pause.waitForExistence(timeout: 5))
        pause.tap()

        app.buttons["Lyrics"].tap()
        let jump = app.buttons["Jump here"]
        XCTAssertTrue(jump.waitForExistence(timeout: 5))
        jump.tap()
        XCTAssertTrue(app.staticTexts["0:30"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["Play"].isHittable, "Lyrics should keep the same transport.")

        app.buttons["Queue"].tap()
        let edit = app.buttons["player-queue-edit"]
        XCTAssertTrue(edit.waitForExistence(timeout: 5))
        edit.tap()
        XCTAssertEqual(edit.label, "Done")
        let reorder = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Reorder"))
        XCTAssertEqual(reorder.count, 2, "Only upcoming tracks should be movable.")
        reorder.element(boundBy: 1).press(forDuration: 0.25, thenDragTo: reorder.element(boundBy: 0))
        edit.tap()
        let panel = app.otherElements["adaptive-player-panel"]
        XCTAssertLessThan(panel.buttons["Play Three"].frame.minY, panel.buttons["Play Two"].frame.minY)

        app.buttons["adaptive-sidebar-item-favorites"].tap()
        XCTAssertTrue(app.navigationBars["Favorites"].waitForExistence(timeout: 5))
        library.tap()
        let album = app.navigationBars[albumName]
        XCTAssertTrue(album.waitForExistence(timeout: 5))

        XCUIDevice.shared.orientation = .portrait
        let closeSheet = app.buttons["Collapse Now Playing"]
        XCTAssertTrue(closeSheet.waitForExistence(timeout: 10))
        XCTAssertFalse(closePanel.exists)
        XCTAssertTrue(app.staticTexts["Play Queue"].exists)
        let transport = app.buttons["player-play-pause"]
        XCTAssertTrue(transport.waitForExistence(timeout: 5))
        transport.tap()
        XCTAssertEqual(transport.label, "Pause")

        XCUIDevice.shared.orientation = .landscapeLeft
        XCTAssertTrue(closePanel.waitForExistence(timeout: 10))
        XCTAssertFalse(closeSheet.exists)
        XCTAssertTrue(app.staticTexts["Play Queue"].exists)
        XCTAssertTrue(album.exists)
        XCTAssertFalse(miniPlayer.exists)

        closePanel.tap()
        XCTAssertTrue(miniPlayer.waitForExistence(timeout: 5))
        XCTAssertTrue(album.exists)
        XCTAssertFalse(closePanel.exists)
    }

    private static func silentWAV() -> Data {
        let rate: UInt32 = 8_000
        let bytes = rate * 2 * 90
        var result = Data()
        func ascii(_ value: String) { result.append(contentsOf: value.utf8) }
        func append<T: FixedWidthInteger>(_ value: T) {
            withUnsafeBytes(of: value.littleEndian) { result.append(contentsOf: $0) }
        }
        ascii("RIFF"); append(36 + bytes); ascii("WAVE")
        ascii("fmt "); append(UInt32(16)); append(UInt16(1)); append(UInt16(1))
        append(rate); append(rate * 2); append(UInt16(2)); append(UInt16(16))
        ascii("data"); append(bytes)
        result.append(Data(count: Int(bytes)))
        return result
    }
}
