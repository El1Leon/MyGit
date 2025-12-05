import XCTest
@testable import MyGit

@available(macOS 10.15, *)
@MainActor
final class MyGitTests: XCTestCase {
    func testHashObjectMatchesGitForHello() {
        let content = Data("hello".utf8)
        let (hash, objectData) = MyGitCLI.hashObject(type: "blob", content: content)
        XCTAssertEqual(hash, "b6fc4c620b67d95f953a5c1c1230aaab5db5a1b0")
        XCTAssertTrue(objectData.starts(with: Data("blob 5\0".utf8)))
    }

    func testWriteObjectCreatesExpectedPath() throws {
        try withTemporaryRepository { tempURL in
            FileManager.default.changeCurrentDirectoryPath(tempURL.path)
            let options = CLIOptions(verbose: false, compress: false)
            try MyGitCLI.initRepo(options: options)

            let content = Data("sample".utf8)
            let (hash, objectData) = MyGitCLI.hashObject(type: "blob", content: content)
            try MyGitCLI.writeObject(hash: hash, content: objectData, options: options)

            let objectDir = tempURL.appendingPathComponent(".mygit/objects", isDirectory: true)
            let path = objectDir
                .appendingPathComponent(String(hash.prefix(2)), isDirectory: true)
                .appendingPathComponent(String(hash.dropFirst(2)), isDirectory: false)
            XCTAssertTrue(FileManager.default.fileExists(atPath: path.path))
        }
    }

    func testInitAddCommitFlowUpdatesRefs() throws {
        try withTemporaryRepository { tempURL in
            FileManager.default.changeCurrentDirectoryPath(tempURL.path)
            let options = CLIOptions(verbose: false, compress: false)
            try MyGitCLI.initRepo(options: options)

            // Create a file to add.
            let fileURL = tempURL.appendingPathComponent("file.txt")
            try "content".write(to: fileURL, atomically: true, encoding: .utf8)

            try MyGitCLI.addFile("file.txt", options: options)
            try MyGitCLI.commit(message: "initial", options: options)

            let headRef = tempURL.appendingPathComponent(".mygit/refs/heads/main")
            let headValue = try String(contentsOf: headRef).trimmingCharacters(in: .whitespacesAndNewlines)
            XCTAssertFalse(headValue.isEmpty)

            let headFile = tempURL.appendingPathComponent(".mygit/HEAD")
            let headContent = try String(contentsOf: headFile).trimmingCharacters(in: .whitespacesAndNewlines)
            XCTAssertTrue(headContent.hasSuffix("refs/heads/main"))
        }
    }

    // MARK: - Helpers

    private func withTemporaryRepository(_ body: (URL) throws -> Void) throws {
        let tempDirectory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: tempDirectory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDirectory) }
        try body(tempDirectory)
    }
}
