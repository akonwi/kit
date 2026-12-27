import XCTest

/// Opens a message's four images in the viewer, in a session on the paired
/// server of an isolated Kit home: swipes between them, zooms one in so a
/// swipe pans instead of paging, zooms out and swipes on, jumps with a
/// thumbnail, and closes. Run by script/test_gallery.sh, which names the
/// session and sends the images.
final class GalleryUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = false
    }

    @MainActor
    func testSwipingZoomingAndPanningTheViewer() throws {
        let app: XCUIApplication
        let session: String
        if let envSession = ProcessInfo.processInfo.environment["KIT_GALLERY_SESSION"], !envSession.isEmpty {
            app = XCUIApplication.withoutDrafts()
            session = envSession
        } else {
            app = XCUIApplication.withScenario("gallery")
            session = "Gallery demo"
        }
        app.launch()
        let row = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", session)).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 15), "No session named \(session)")
        row.tap()

        // The message's last filmstrip holds the four images just sent.
        let tiles = app.buttons.matching(NSPredicate(format: "identifier == 'attachment-image' AND label BEGINSWITH 'Image 1 of 4'"))
        XCTAssertTrue(tiles.firstMatch.waitForExistence(timeout: 30), "Expected the four images in a filmstrip")
        let tile = try XCTUnwrap(tiles.allElementsBoundByIndex.last)
        let viewer = app.descendants(matching: .any)["image-viewer"]
        for _ in 0..<3 where !viewer.exists {
            tile.tap()
            _ = viewer.waitForExistence(timeout: 5)
        }
        XCTAssertTrue(viewer.exists, "Expected the viewer")
        XCTAssertTrue(shown(app, 1).waitForExistence(timeout: 5))
        XCTAssertTrue(image(app, "photo-1.png").waitForExistence(timeout: 15), "Expected the first photo decoded")
        attach(app, "First")

        // A swipe moves on once it comes to rest, and back.
        swipe(app, by: -200)
        XCTAssertTrue(shown(app, 2).waitForExistence(timeout: 5), "Expected the second image after a swipe")
        XCTAssertTrue(image(app, "photo-2.png").waitForExistence(timeout: 15))
        swipe(app, by: 200)
        XCTAssertTrue(shown(app, 1).waitForExistence(timeout: 5), "Expected the first image after a swipe back")

        // Zoomed in, a drag pans the photo and doesn't page.
        image(app, "photo-1.png").doubleTap()
        sleep(1)
        let zoomed = middle(of: app)
        swipe(app, by: -200)
        swipe(app, by: -200)
        XCTAssertTrue(shown(app, 1).exists, "Expected the zoomed photo to pan, not page")
        XCTAssertNotEqual(middle(of: app), zoomed, "Expected the photo to follow the drags")
        attach(app, "Zoomed and panned")

        // Zoomed out, swipes page again.
        image(app, "photo-1.png").doubleTap()
        sleep(1)
        swipe(app, by: -200)
        XCTAssertTrue(shown(app, 2).waitForExistence(timeout: 5), "Expected paging once zoomed out")

        // A thumbnail jumps to its image.
        app.descendants(matching: .any).matching(NSPredicate(format: "label BEGINSWITH 'Image 4 of 4'")).firstMatch.tap()
        XCTAssertTrue(shown(app, 4).waitForExistence(timeout: 5), "Expected the thumbnail's image")
        XCTAssertTrue(image(app, "photo-3.png").waitForExistence(timeout: 15))
        attach(app, "Last")

        app.buttons["Done"].tap()
        let gone = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: viewer)
        XCTAssertEqual(XCTWaiter().wait(for: [gone], timeout: 10), .completed, "Expected the viewer to close")

        // Opened from the third tile, the viewer starts on it.
        let third = app.buttons.matching(NSPredicate(format: "identifier == 'attachment-image' AND label BEGINSWITH 'Image 3 of 4'"))
        let thirdTile = try XCTUnwrap(third.allElementsBoundByIndex.last)
        for _ in 0..<3 where !viewer.exists {
            thirdTile.tap()
            _ = viewer.waitForExistence(timeout: 5)
        }
        XCTAssertTrue(shown(app, 3).waitForExistence(timeout: 5), "Expected the viewer to open on the third image")
        XCTAssertTrue(image(app, "screenshot.png").waitForExistence(timeout: 15))
        app.buttons["Done"].tap()
    }

    /// The viewer's title, "N of 4".
    @MainActor
    private func shown(_ app: XCUIApplication, _ index: Int) -> XCUIElement {
        app.descendants(matching: .any).matching(NSPredicate(format: "label BEGINSWITH %@", "\(index) of 4")).firstMatch
    }

    /// A decoded image in the viewer, named by its file.
    @MainActor
    private func image(_ app: XCUIApplication, _ name: String) -> XCUIElement {
        app.images.matching(NSPredicate(format: "label == %@", name)).firstMatch
    }

    /// The pixels of a band across the middle of the screen, below the
    /// title and above the strip.
    @MainActor
    private func middle(of app: XCUIApplication) -> Data? {
        guard let image = app.screenshot().image.cgImage else { return nil }
        let band = CGRect(x: 0, y: image.height * 3 / 10, width: image.width, height: image.height * 2 / 5)
        guard let cropped = image.cropping(to: band), let data = cropped.dataProvider?.data else { return nil }
        return data as Data
    }

    /// Drags sideways across the middle of the screen, then waits for it to settle.
    @MainActor
    private func swipe(_ app: XCUIApplication, by dx: CGFloat) {
        let middle = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.45))
        middle.withOffset(CGVector(dx: -dx / 2, dy: 0))
            .press(forDuration: 0.02, thenDragTo: middle.withOffset(CGVector(dx: dx / 2, dy: 0)), withVelocity: .default, thenHoldForDuration: 0)
        sleep(1)
    }

    @MainActor
    private func attach(_ app: XCUIApplication, _ name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
