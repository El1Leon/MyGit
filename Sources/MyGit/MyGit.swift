import Foundation
import CryptoKit
import Compression

/// Entry point for the `mygit` command-line interface.
/// The implementation is intentionally minimal, but the structure is ready to grow into
/// a fuller Git-like tool with more objects and commands.
@available(macOS 10.15, *)
@MainActor
@main
struct MyGitCLI {
    private static let fileManager = FileManager.default

    private static var workingDirectory: URL {
        URL(fileURLWithPath: fileManager.currentDirectoryPath, isDirectory: true).standardizedFileURL
    }

    private static var repositoryDirectory: URL {
        workingDirectory.appendingPathComponent(".mygit", isDirectory: true)
    }

    private static var objectsDirectory: URL {
        repositoryDirectory.appendingPathComponent("objects", isDirectory: true)
    }

    private static var refsDirectory: URL {
        repositoryDirectory.appendingPathComponent("refs", isDirectory: true)
    }

    private static var indexFile: URL {
        repositoryDirectory.appendingPathComponent("index", isDirectory: false)
    }

    static func main() {
        do {
            let exitCode = try run()
            exit(exitCode)
        } catch {
            printError(error)
            exit(1)
        }
    }

    /// CLI dispatcher. Returns the exit code that should be used when terminating the process.
    static func run() throws -> Int32 {
        var arguments = Array(CommandLine.arguments.dropFirst())
        var options = CLIOptions()

        // Parse global flags before the command.
        while let next = arguments.first, next.hasPrefix("--") {
            switch next {
            case "--help", "-h":
                printUsage()
                return 0
            case "--verbose":
                options.verbose = true
                arguments.removeFirst()
            case "--compress":
                options.compress = true
                arguments.removeFirst()
            default:
                throw CLIError.invalidUsage("fatal: unknown option \(next)\n\n\(usageText)")
            }
        }

        guard let command = arguments.first else {
            printUsage()
            return 0
        }
        arguments.removeFirst()

        switch command {
        case "init":
            guard arguments.isEmpty else {
                throw CLIError.invalidUsage("Usage: mygit [--verbose] [--compress] init")
            }
            try initRepo(options: options)
            print("Initialized empty MyGit repository in \(repositoryDirectory.path)")
        case "add":
            guard let path = arguments.first, arguments.count == 1 else {
                throw CLIError.invalidUsage("Usage: mygit [--verbose] [--compress] add <filename>")
            }
            try addFile(path, options: options)
        case "commit":
            guard let parsedMessage = parseCommitArguments(arguments) else {
                throw CLIError.invalidUsage("Usage: mygit [--verbose] [--compress] commit -m \"message\"")
            }
            try commit(message: parsedMessage, options: options)
        case "status":
            guard arguments.isEmpty else {
                throw CLIError.invalidUsage("Usage: mygit [--verbose] status")
            }
            try status(options: options)
        case "log":
            guard arguments.isEmpty else {
                throw CLIError.invalidUsage("Usage: mygit [--verbose] log")
            }
            try showLog(options: options)
        default:
            throw CLIError.unsupportedCommand(command)
        }

        return 0
    }

    /// Sets up a fresh repository layout under `.mygit`.
    /// Creates the objects and refs folders, writes a HEAD file that points to `refs/heads/main`,
    /// and initializes an empty branch reference for `main`.
    static func initRepo(options: CLIOptions) throws {
        var isDirectory: ObjCBool = false
        if fileManager.fileExists(atPath: repositoryDirectory.path, isDirectory: &isDirectory) {
            guard isDirectory.boolValue else {
                throw CLIError.notADirectory(repositoryDirectory.path)
            }
        } else {
            try fileManager.createDirectory(at: repositoryDirectory, withIntermediateDirectories: true, attributes: nil)
        }

        try fileManager.createDirectory(at: objectsDirectory, withIntermediateDirectories: true, attributes: nil)
        try fileManager.createDirectory(at: refsDirectory, withIntermediateDirectories: true, attributes: nil)

        let headsDirectory = refsDirectory.appendingPathComponent("heads", isDirectory: true)
        try fileManager.createDirectory(at: headsDirectory, withIntermediateDirectories: true, attributes: nil)

        let headFile = repositoryDirectory.appendingPathComponent("HEAD", isDirectory: false)
        let headContent = "ref: refs/heads/main\n"
        try headContent.write(to: headFile, atomically: true, encoding: .utf8)

        // Initialize the main branch ref to empty so future commits can fast-path parent detection.
        let mainRef = headsDirectory.appendingPathComponent("main", isDirectory: false)
        if !fileManager.fileExists(atPath: mainRef.path) {
            try "".write(to: mainRef, atomically: true, encoding: .utf8)
        }

        // Start with an empty index.
        try saveIndex(Index(entries: [:]))
        logVerbose("Repository initialized at \(repositoryDirectory.path)", options: options)
    }

    /// Stages a single file by turning it into a blob object and storing it under `.mygit/objects`.
    /// The index is updated so subsequent commits include the staged snapshot.
    /// - Parameters:
    ///   - path: The path to the file to add, relative to the current working directory.
    ///   - options: CLI options for compression and verbosity.
    static func addFile(_ path: String, options: CLIOptions) throws {
        try ensureRepositoryExists()

        let fileURL = try normalizePath(path)
        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: fileURL.path, isDirectory: &isDirectory) else {
            throw CLIError.missingFile(fileURL.path)
        }
        guard !isDirectory.boolValue else {
            throw CLIError.pathIsDirectory(fileURL.path)
        }

        let fileData = try Data(contentsOf: fileURL)
        let (hash, objectData) = hashObject(type: "blob", content: fileData)
        try writeObject(hash: hash, content: objectData, options: options)

        var index = try loadIndex()
        let relativePath = try relativePathToWorkingDirectory(fileURL)
        index.entries[relativePath] = hash
        try saveIndex(index)

        logVerbose("Added \(relativePath) as \(hash)", options: options)
        print(hash)
    }

    /// Creates a commit object containing tree, parent, author/committer, and message metadata.
    /// The commit updates the current branch or HEAD and is stored as a Git object.
    /// - Parameters:
    ///   - message: The commit message supplied on the command line.
    ///   - options: CLI options for compression and verbosity.
    static func commit(message: String, options: CLIOptions) throws {
        try ensureRepositoryExists()

        let index = try loadIndex()
        guard !index.entries.isEmpty else {
            throw CLIError.nothingToCommit
        }

        // Build the tree object from staged blobs.
        let treeHash = try buildTree(from: index, options: options)

        let headState = try readHEAD()
        let parentHash = try currentCommitHash(from: headState)

        let author = Signature.makeDefault(isCommitter: false)
        let committer = Signature.makeDefault(isCommitter: true)
        let timestamp = Int(Date().timeIntervalSince1970)
        let timezoneSeconds = TimeZone.current.secondsFromGMT()
        let timezoneSign = timezoneSeconds >= 0 ? "+" : "-"
        let timezoneHour = abs(timezoneSeconds) / 3600
        let timezoneMinutes = (abs(timezoneSeconds) % 3600) / 60
        let timezoneString = String(format: "%@%02d%02d", timezoneSign, timezoneHour, timezoneMinutes)

        var commitLines: [String] = []
        commitLines.append("tree \(treeHash)")
        if let parentHash {
            commitLines.append("parent \(parentHash)")
        }
        commitLines.append("author \(author.name) <\(author.email)> \(timestamp) \(timezoneString)")
        commitLines.append("committer \(committer.name) <\(committer.email)> \(timestamp) \(timezoneString)")
        commitLines.append("") // blank line separates headers from message
        commitLines.append(message)

        let commitContent = commitLines.joined(separator: "\n")
        guard let commitData = commitContent.data(using: .utf8) else {
            throw CLIError.encodingFailure("Unable to encode commit message")
        }

        let (hash, objectData) = hashObject(type: "commit", content: commitData)
        try writeObject(hash: hash, content: objectData, options: options)
        try updateReferences(with: hash, head: headState)

        logVerbose("Created commit \(hash)", options: options)
        print(hash)
    }

    /// Prints a concise status of the working directory versus the staging index.
    static func status(options: CLIOptions) throws {
        try ensureRepositoryExists()
        let index = try loadIndex()
        var changed: [String] = []
        var deleted: [String] = []
        var untracked: [String] = []

        for (path, hash) in index.entries.sorted(by: { $0.key < $1.key }) {
            let fileURL = workingDirectory.appendingPathComponent(path)
            var isDirectory: ObjCBool = false
            if !fileManager.fileExists(atPath: fileURL.path, isDirectory: &isDirectory) {
                deleted.append(path)
                continue
            }
            guard !isDirectory.boolValue else { continue }

            let data = try Data(contentsOf: fileURL)
            let (workingHash, _) = hashObject(type: "blob", content: data)
            if workingHash != hash {
                changed.append(path)
            }
        }

        // Discover untracked files.
        let tracked = Set(index.entries.keys)
        let allFiles = try listFilesRecursively(at: workingDirectory)
        for file in allFiles {
            if file.hasPrefix(".mygit/") || file == ".mygit" {
                continue
            }
            if !tracked.contains(file) {
                untracked.append(file)
            }
        }

        print("On branch main")
        if changed.isEmpty && deleted.isEmpty && untracked.isEmpty {
            print("nothing to commit, working tree clean")
            return
        }

        if !changed.isEmpty || !deleted.isEmpty {
            print("\nChanges not staged for commit:")
            for path in changed {
                print("  modified:   \(path)")
            }
            for path in deleted {
                print("  deleted:    \(path)")
            }
        }

        if !untracked.isEmpty {
            print("\nUntracked files:")
            for path in untracked {
                print("  \(path)")
            }
        }
    }

    /// Walks commit history from HEAD and prints a short log.
    static func showLog(options: CLIOptions) throws {
        try ensureRepositoryExists()
        guard let headHash = try currentCommitHash(from: try readHEAD()) else {
            throw CLIError.nothingToCommit
        }

        var current: String? = headHash
        while let hash = current {
            let object = try readObject(hash: hash)
            guard object.type == "commit" else {
                throw CLIError.invalidObject("expected commit, found \(object.type)")
            }
            let commit = try parseCommitObject(object.content)
            print("commit \(hash)")
            if let author = commit.author {
                print("Author: \(author)")
            }
            print()
            print("    \(commit.message)")
            print()
            current = commit.parent
        }
    }

    /// Builds a Git-style object by prefixing the content with a header and returns its SHA-1 hash.
    /// - Parameters:
    ///   - type: Object type (e.g., "blob" or "commit").
    ///   - content: Raw payload for the object.
    /// - Returns: The hex-encoded SHA-1 hash and the complete object data ready to be written.
    static func hashObject(type: String, content: Data) -> (hash: String, objectData: Data) {
        var objectData = Data()
        let header = "\(type) \(content.count)\0"
        objectData.append(Data(header.utf8))
        objectData.append(content)

        let digest = Insecure.SHA1.hash(data: objectData)
        let hash = digest.map { String(format: "%02x", $0) }.joined()
        return (hash, objectData)
    }

    /// Writes a Git object to `.mygit/objects/aa/bb...` style storage. Optionally zlib-compresses the payload.
    /// - Parameters:
    ///   - hash: Hex SHA-1 hash for the object.
    ///   - content: Full object data (header + payload).
    ///   - options: CLI options for compression and verbosity.
    static func writeObject(hash: String, content: Data, options: CLIOptions) throws {
        let directoryName = String(hash.prefix(2))
        let fileName = String(hash.dropFirst(2))

        let objectDirectory = objectsDirectory.appendingPathComponent(directoryName, isDirectory: true)
        try fileManager.createDirectory(at: objectDirectory, withIntermediateDirectories: true, attributes: nil)

        let objectPath = objectDirectory.appendingPathComponent(fileName, isDirectory: false)
        if fileManager.fileExists(atPath: objectPath.path) {
            return
        }

        let dataToWrite: Data
        if options.compress {
            dataToWrite = try compress(content)
            logVerbose("Compressed object \(hash.prefix(7))", options: options)
        } else {
            dataToWrite = content
        }

        try dataToWrite.write(to: objectPath, options: .atomic)
    }

    /// Ensures the repository metadata folder exists before running commands that depend on it.
    private static func ensureRepositoryExists() throws {
        var isDirectory: ObjCBool = false
        if !fileManager.fileExists(atPath: repositoryDirectory.path, isDirectory: &isDirectory) || !isDirectory.boolValue {
            throw CLIError.repositoryMissing
        }
    }

    /// Parses commit flags and message.
    private static func parseCommitArguments(_ arguments: [String]) -> String? {
        for argument in arguments where argument.hasPrefix("-") && argument != "-m" {
            return nil
        }

        guard let messageFlagIndex = arguments.firstIndex(of: "-m") else { return nil }
        let messageComponents = arguments.suffix(from: arguments.index(after: messageFlagIndex))
        guard !messageComponents.isEmpty else { return nil }
        return messageComponents.joined(separator: " ")
    }

    /// Normalize a filesystem path relative to the working directory to keep consistent staging.
    private static func normalizePath(_ path: String) throws -> URL {
        let url = URL(fileURLWithPath: path, relativeTo: workingDirectory).standardizedFileURL
        return url
    }

    /// Converts an absolute file URL to a path relative to the working directory.
    private static func relativePathToWorkingDirectory(_ url: URL) throws -> String {
        let basePath = workingDirectory.path
        let fullPath = url.path
        if fullPath == basePath {
            return "."
        }

        if fullPath.hasPrefix(basePath + "/") {
            return String(fullPath.dropFirst(basePath.count + 1))
        }

        throw CLIError.pathOutsideRepository(fullPath)
    }

    /// Recursively list all files relative to the working directory.
    private static func listFilesRecursively(at url: URL) throws -> [String] {
        var results: [String] = []
        let resourceKeys: [URLResourceKey] = [.isDirectoryKey, .isRegularFileKey, .isHiddenKey]
        let enumerator = fileManager.enumerator(at: url, includingPropertiesForKeys: resourceKeys)
        while let item = enumerator?.nextObject() as? URL {
            let values = try item.resourceValues(forKeys: Set(resourceKeys))
            if values.isDirectory == true {
                continue
            }
            let relative = try relativePathToWorkingDirectory(item)
            results.append(relative)
        }
        return results
    }

    /// Build the tree structure from the staged index and return the root tree hash.
    private static func buildTree(from index: Index, options: CLIOptions) throws -> String {
        let root = TreeNode()
        for (path, hash) in index.entries {
            let components = path.split(separator: "/").map(String.init)
            try root.insert(components: components, blobHash: hash)
        }

        return try root.serializeAndStore(options: options)
    }

    /// Reads an object by hash, automatically handling optional compression.
    private static func readObject(hash: String) throws -> GitObject {
        let directoryName = String(hash.prefix(2))
        let fileName = String(hash.dropFirst(2))
        let objectPath = objectsDirectory
            .appendingPathComponent(directoryName, isDirectory: true)
            .appendingPathComponent(fileName, isDirectory: false)

        guard fileManager.fileExists(atPath: objectPath.path) else {
            throw CLIError.invalidObject("object \(hash) not found")
        }

        let data = try Data(contentsOf: objectPath)
        return try decodeObjectData(data)
    }

    /// Read and parse the HEAD file, distinguishing between symbolic and detached states.
    private static func readHEAD() throws -> HeadState {
        let headFile = repositoryDirectory.appendingPathComponent("HEAD", isDirectory: false)
        guard fileManager.fileExists(atPath: headFile.path) else {
            throw CLIError.headMissing
        }

        let content = try String(contentsOf: headFile).trimmingCharacters(in: .whitespacesAndNewlines)
        if content.hasPrefix("ref:") {
            let refPath = content.replacingOccurrences(of: "ref:", with: "").trimmingCharacters(in: .whitespaces)
            return .symbolic(refPath)
        } else if !content.isEmpty {
            return .detached(content)
        } else {
            return .unborn
        }
    }

    /// Determines the current commit hash based on HEAD state.
    private static func currentCommitHash(from head: HeadState) throws -> String? {
        switch head {
        case .symbolic(let refPath):
            let refURL = repositoryDirectory.appendingPathComponent(refPath, isDirectory: false)
            guard fileManager.fileExists(atPath: refURL.path) else {
                return nil
            }
            let hash = try String(contentsOf: refURL).trimmingCharacters(in: .whitespacesAndNewlines)
            return hash.isEmpty ? nil : hash
        case .detached(let hash):
            return hash
        case .unborn:
            return nil
        }
    }

    /// After writing a commit, update HEAD and the branch it points at.
    private static func updateReferences(with commitHash: String, head: HeadState) throws {
        switch head {
        case .symbolic(let refPath):
            let refURL = repositoryDirectory.appendingPathComponent(refPath, isDirectory: false)
            try fileManager.createDirectory(at: refURL.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: nil)
            try (commitHash + "\n").write(to: refURL, atomically: true, encoding: .utf8)
        case .detached, .unborn:
            // Detached HEAD or unborn: write the hash directly into HEAD.
            let headFile = repositoryDirectory.appendingPathComponent("HEAD", isDirectory: false)
            try (commitHash + "\n").write(to: headFile, atomically: true, encoding: .utf8)
        }
    }

    /// Loads the on-disk index or returns an empty staging area if missing.
    private static func loadIndex() throws -> Index {
        guard fileManager.fileExists(atPath: indexFile.path) else {
            return Index(entries: [:])
        }
        let data = try Data(contentsOf: indexFile)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(Index.self, from: data)
    }

    /// Writes the staging index to disk.
    private static func saveIndex(_ index: Index) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(index)
        try data.write(to: indexFile, options: .atomic)
    }

    /// Prints a brief usage guide.
    private static func printUsage() {
        print(usageText)
    }

    private static var usageText: String {
        """
        Usage:
          mygit [--verbose] [--compress] init
          mygit [--verbose] [--compress] add <filename>
          mygit [--verbose] [--compress] commit -m "message"
          mygit [--verbose] status
          mygit [--verbose] log
          mygit --help
        """
    }

    /// Sends error output to stderr for visibility in CLI contexts.
    private static func printError(_ error: Error) {
        let message: String
        if let cliError = error as? CLIError {
            message = cliError.description
        } else {
            message = error.localizedDescription
        }

        if let data = (message + "\n").data(using: .utf8) {
            FileHandle.standardError.write(data)
        } else {
            print(message)
        }
    }

    /// Optional verbose logging controlled by `--verbose`.
    private static func logVerbose(_ message: String, options: CLIOptions) {
        guard options.verbose else { return }
        print("[mygit] \(message)")
    }
}

// MARK: - Helpers and supporting types

/// Simple error type to keep user-facing messaging clear and actionable.
enum CLIError: Error, CustomStringConvertible {
    case invalidUsage(String)
    case repositoryMissing
    case missingFile(String)
    case pathIsDirectory(String)
    case pathOutsideRepository(String)
    case notADirectory(String)
    case unsupportedCommand(String)
    case encodingFailure(String)
    case headMissing
    case invalidObjectHash(String)
    case invalidObject(String)
    case compressionFailure(String)
    case nothingToCommit

    var description: String {
        switch self {
        case .invalidUsage(let message):
            return message
        case .repositoryMissing:
            return "fatal: not a mygit repository (or any of the parent directories): .mygit"
        case .missingFile(let path):
            return "fatal: pathspec '\(path)' did not match any files"
        case .pathIsDirectory(let path):
            return "fatal: pathspec '\(path)' is a directory"
        case .pathOutsideRepository(let path):
            return "fatal: path '\(path)' is outside the working directory"
        case .notADirectory(let path):
            return "fatal: expected \(path) to be a directory"
        case .unsupportedCommand(let command):
            return "fatal: unsupported command '\(command)'"
        case .encodingFailure(let reason):
            return "fatal: \(reason)"
        case .headMissing:
            return "fatal: HEAD is missing; repository may be corrupt"
        case .invalidObjectHash(let reason):
            return "fatal: invalid object hash (\(reason))"
        case .invalidObject(let reason):
            return "fatal: invalid object (\(reason))"
        case .compressionFailure(let reason):
            return "fatal: failed to compress object (\(reason))"
        case .nothingToCommit:
            return "nothing to commit, staging area is empty"
        }
    }
}

/// Global CLI options set before command dispatch.
struct CLIOptions {
    var verbose: Bool = false
    var compress: Bool = false
}

/// Simple staging index representation: path -> blob hash.
struct Index: Codable {
    var entries: [String: String]
}

/// HEAD states mirror Git: symbolic (points to a ref), detached (direct hash), or unborn (empty).
enum HeadState {
    case symbolic(String)
    case detached(String)
    case unborn
}

/// Decoded Git object representation.
struct GitObject {
    let type: String
    let content: Data
}

/// The person writing the commit. Defaults are intentionally simple for now.
struct Signature {
    let name: String
    let email: String

    static func makeDefault(isCommitter: Bool) -> Signature {
        let env = ProcessInfo.processInfo.environment
        let nameVar = isCommitter ? "MYGIT_COMMITTER_NAME" : "MYGIT_AUTHOR_NAME"
        let emailVar = isCommitter ? "MYGIT_COMMITTER_EMAIL" : "MYGIT_AUTHOR_EMAIL"

        let name = env[nameVar] ?? env["GIT_AUTHOR_NAME"] ?? {
            let full = NSFullUserName()
            return full.isEmpty ? "MyGit User" : full
        }()
        let email = env[emailVar] ?? env["GIT_AUTHOR_EMAIL"] ?? "\(NSUserName())@localhost"
        return Signature(name: name, email: email)
    }
}

/// Tree node for assembling nested directory structures from staged paths.
@MainActor
final class TreeNode {
    var blobs: [String: String] = [:] // filename -> blob hash
    var children: [String: TreeNode] = [:] // directory name -> subtree

    func insert(components: [String], blobHash: String) throws {
        guard !components.isEmpty else { return }
        if components.count == 1 {
            let name = components[0]
            blobs[name] = blobHash
            return
        }

        var remaining = components
        let head = remaining.removeFirst()
        let child = children[head] ?? TreeNode()
        children[head] = child
        try child.insert(components: remaining, blobHash: blobHash)
    }

    func serializeAndStore(options: CLIOptions) throws -> String {
        // Serialize subtrees first so we can reference their hashes.
        var content = Data()

        let directoryNames = children.keys.sorted()
        for name in directoryNames {
            if let child = children[name] {
                let treeHash = try child.serializeAndStore(options: options)
                let entry = try treeEntry(mode: "40000", name: name, objectHash: treeHash)
                content.append(entry)
            }
        }

        let fileNames = blobs.keys.sorted()
        for name in fileNames {
            guard let hash = blobs[name] else { continue }
            let entry = try treeEntry(mode: "100644", name: name, objectHash: hash)
            content.append(entry)
        }

        let (hash, objectData) = MyGitCLI.hashObject(type: "tree", content: content)
        try MyGitCLI.writeObject(hash: hash, content: objectData, options: options)
        return hash
    }

    private func treeEntry(mode: String, name: String, objectHash: String) throws -> Data {
        guard let hashBytes = Data(hexString: objectHash) else {
            throw CLIError.invalidObjectHash(objectHash)
        }

        guard let nameData = "\(mode) \(name)\0".data(using: .utf8) else {
            throw CLIError.encodingFailure("Unable to encode tree entry name \(name)")
        }

        var data = Data()
        data.append(nameData)
        data.append(hashBytes)
        return data
    }
}

private extension Data {
    /// Creates binary data from a hex string.
    init?(hexString: String) {
        let length = hexString.count / 2
        var data = Data(capacity: length)
        var index = hexString.startIndex
        for _ in 0..<length {
            let nextIndex = hexString.index(index, offsetBy: 2)
            guard nextIndex <= hexString.endIndex else { return nil }
            let byteString = hexString[index..<nextIndex]
            guard let byte = UInt8(byteString, radix: 16) else { return nil }
            data.append(byte)
            index = nextIndex
        }
        self = data
    }
}

// MARK: - Compression

private func compress(_ data: Data) throws -> Data {
    return try data.withUnsafeBytes { (sourceBuffer: UnsafeRawBufferPointer) -> Data in
        guard let sourceBase = sourceBuffer.baseAddress else {
            throw CLIError.compressionFailure("source buffer is empty")
        }

        // A rough upper bound; if the buffer is insufficient, we grow it.
        let destinationSize = compression_encode_scratch_buffer_size(COMPRESSION_ZLIB) + data.count
        var destinationData = Data(count: destinationSize)

        let encodedSize = destinationData.withUnsafeMutableBytes { destBuffer -> Int in
            guard let destBase = destBuffer.baseAddress else { return 0 }
            return compression_encode_buffer(
                destBase.assumingMemoryBound(to: UInt8.self),
                destinationSize,
                sourceBase.assumingMemoryBound(to: UInt8.self),
                data.count,
                nil,
                COMPRESSION_ZLIB
            )
        }

        guard encodedSize > 0 else {
            throw CLIError.compressionFailure("encode buffer returned zero bytes")
        }

        destinationData.removeSubrange(encodedSize..<destinationData.count)
        return destinationData
    }
}

private func decompress(_ data: Data) throws -> Data {
    return try data.withUnsafeBytes { (sourceBuffer: UnsafeRawBufferPointer) -> Data in
        guard let sourceBase = sourceBuffer.baseAddress else {
            throw CLIError.invalidObject("source buffer is empty")
        }

        // Start with a buffer twice the size; grow if needed.
        var destinationSize = data.count * 2 + 1024
        var destinationData = Data(count: destinationSize)

        var decodedSize = 0
        while true {
            decodedSize = destinationData.withUnsafeMutableBytes { destBuffer -> Int in
                guard let destBase = destBuffer.baseAddress else { return 0 }
                return compression_decode_buffer(
                    destBase.assumingMemoryBound(to: UInt8.self),
                    destinationSize,
                    sourceBase.assumingMemoryBound(to: UInt8.self),
                    data.count,
                    nil,
                    COMPRESSION_ZLIB
                )
            }

            if decodedSize > 0 && decodedSize < destinationSize {
                break
            }

            // Grow buffer and retry.
            destinationSize *= 2
            destinationData.count = destinationSize
        }

        destinationData.removeSubrange(decodedSize..<destinationData.count)
        return destinationData
    }
}

private func decodeObjectData(_ data: Data) throws -> GitObject {
    if let parsed = parseRawObject(data) {
        return parsed
    }

    let decompressed = try decompress(data)
    if let parsed = parseRawObject(decompressed) {
        return parsed
    }

    throw CLIError.invalidObject("unable to decode object")
}

private func parseRawObject(_ data: Data) -> GitObject? {
    guard let nulIndex = data.firstIndex(of: 0) else { return nil }
    guard let header = String(data: data.prefix(upTo: nulIndex), encoding: .utf8) else { return nil }
    let components = header.split(separator: " ")
    guard components.count == 2, let size = Int(components[1]) else { return nil }
    let type = String(components[0])
    let body = data.suffix(from: data.index(after: nulIndex))
    guard body.count == size else { return nil }
    return GitObject(type: type, content: Data(body))
}

private func parseCommitObject(_ data: Data) throws -> CommitObject {
    guard let fullText = String(data: data, encoding: .utf8) else {
        throw CLIError.invalidObject("commit object is not valid UTF-8")
    }

    let parts = fullText.split(separator: "\n", maxSplits: Int.max, omittingEmptySubsequences: false)
    var tree: String?
    var parent: String?
    var author: String?
    var committer: String?
    var messageLines: [Substring] = []

    var reachedMessage = false
    for line in parts {
        if reachedMessage {
            messageLines.append(line)
            continue
        }

        if line.isEmpty {
            reachedMessage = true
            continue
        }

        if line.hasPrefix("tree ") {
            tree = String(line.dropFirst(5))
        } else if line.hasPrefix("parent ") {
            parent = String(line.dropFirst(7))
        } else if line.hasPrefix("author ") {
            author = String(line.dropFirst(7))
        } else if line.hasPrefix("committer ") {
            committer = String(line.dropFirst(10))
        }
    }

    guard let tree else {
        throw CLIError.invalidObject("commit missing tree")
    }

    return CommitObject(
        tree: tree,
        parent: parent,
        author: author,
        committer: committer,
        message: messageLines.joined(separator: "\n")
    )
}
/// Parsed commit representation for log output.
struct CommitObject {
    let tree: String
    let parent: String?
    let author: String?
    let committer: String?
    let message: String
}
