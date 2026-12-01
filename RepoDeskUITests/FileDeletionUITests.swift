import XCTest

final class FileDeletionUITests: XCTestCase {
    @MainActor
    func testFirstConfirmationAndKeyboardSelection() throws {
        continueAfterFailure = false
        let workspaceURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("RepoDeskFileDeletionUITests-\(UUID().uuidString)")
        let repositoryURL = workspaceURL.appendingPathComponent("fixture-repo")
        let fileName = "delete-confirmation.txt"
        let fileURL = repositoryURL.appendingPathComponent(fileName)
        let defaultActionFileURL = repositoryURL.appendingPathComponent("default-delete.txt")
        try FileManager.default.createDirectory(at: repositoryURL, withIntermediateDirectories: true)
        try "fixture\n".write(to: fileURL, atomically: true, encoding: .utf8)
        try "fixture\n".write(to: defaultActionFileURL, atomically: true, encoding: .utf8)

        let app = XCUIApplication()
        app.launchArguments = [
            "--repodesk-ui-test-workspace", workspaceURL.path,
            "--repodesk-ui-test-repository", repositoryURL.lastPathComponent,
            "--repodesk-ui-test-file", fileName
        ]
        addTeardownBlock {
            app.terminate()
            try FileManager.default.removeItem(at: workspaceURL)
        }
        app.launch()

        let fileTreeButtons = app.buttons.matching(
            NSPredicate(format: "NOT (identifier BEGINSWITH %@)", "RepoDesk.FileTab.")
        )
        let fileRow = fileTreeButtons.matching(NSPredicate(format: "label CONTAINS %@", fileName)).firstMatch
        let message = app.staticTexts.matching(
            NSPredicate(format: "label CONTAINS %@", "确定要删除文件“\(fileName)”吗？")
        ).firstMatch
        let cancel = app.buttons["取消"]
        let delete = app.buttons["删除"]

        XCTAssertTrue(fileRow.waitForExistence(timeout: 10))
        fileRow.click()
        app.typeKey(.delete, modifierFlags: .command)
        XCTAssertTrue(message.waitForExistence(timeout: 3))
        XCTAssertTrue(cancel.exists)
        XCTAssertTrue(delete.isSelected)

        app.typeKey(.leftArrow, modifierFlags: [])
        XCTAssertTrue(cancel.isSelected)
        app.typeKey(.return, modifierFlags: [])
        XCTAssertTrue(delete.waitForNonExistence(timeout: 3))
        XCTAssertTrue(FileManager.default.fileExists(atPath: fileURL.path))

        fileRow.click()
        app.typeKey(.delete, modifierFlags: .command)
        XCTAssertTrue(message.waitForExistence(timeout: 3))
        app.typeKey(.leftArrow, modifierFlags: [])
        app.typeKey(.rightArrow, modifierFlags: [])
        XCTAssertTrue(delete.isSelected)
        app.typeKey(.return, modifierFlags: [])
        XCTAssertTrue(delete.waitForNonExistence(timeout: 3))
        XCTAssertTrue(fileRow.waitForNonExistence(timeout: 3))
        XCTAssertFalse(FileManager.default.fileExists(atPath: fileURL.path))

        let defaultActionFileRow = fileTreeButtons.matching(
            NSPredicate(format: "label CONTAINS %@", defaultActionFileURL.lastPathComponent)
        ).firstMatch
        XCTAssertTrue(defaultActionFileRow.waitForExistence(timeout: 3))
        defaultActionFileRow.click()
        app.typeKey(.delete, modifierFlags: .command)
        XCTAssertTrue(delete.waitForExistence(timeout: 3))
        app.typeKey(.return, modifierFlags: [])
        XCTAssertTrue(delete.waitForNonExistence(timeout: 3))
        XCTAssertTrue(defaultActionFileRow.waitForNonExistence(timeout: 3))
        XCTAssertFalse(FileManager.default.fileExists(atPath: defaultActionFileURL.path))
    }
}
