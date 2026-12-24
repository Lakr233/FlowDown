import Foundation
@testable import Logger
import Testing

struct LogStoreTests {
    @Test func pathsResolveToDocumentsLogs() {
        let expected = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first ?? URL(fileURLWithPath: NSTemporaryDirectory())
        #expect(LogStore.defaultBaseDirectory().standardizedFileURL == expected.standardizedFileURL)
        #expect(LogStore.logDirectory(baseDirectory: URL(fileURLWithPath: "/tmp/flowdown-log-tests", isDirectory: true)).path == "/tmp/flowdown-log-tests/Logs")
    }

    @Test func appendAndReadTail() throws {
        try withStore { store in
            store.append(level: .info, category: "Tests", message: "hello world")
            store.flush()
            let text = store.readTail()
            #expect(text.contains("[INFO]") && text.contains("[Tests]") && text.contains("hello world"))
            for index in 0 ..< 5 { store.append(level: .debug, category: "Tail", message: "\(index)-\(String(repeating: "x", count: 40))") }
            store.flush()
            let tail = store.readTail(maxBytes: 128)
            #expect(!tail.contains("0-") && tail.contains("4-") && tail.count <= 200)
        }
    }

    @Test func readTail_cutInsideMultibyteCharacter_returnsTail() throws {
        try withStore { store in
            store.append(level: .info, category: "Tail", message: String(repeating: "中", count: 100))
            store.flush()
            for maxBytes in 10 ... 12 { #expect(store.readTail(maxBytes: maxBytes) == "中中中\n") }
        }
    }

    @Test func readRecent_goesAcrossRotatedFiles_fromTheStartOfALine() throws {
        try withStore(maxFileSize: 200, maxFiles: 4) { store in
            for index in 10 ..< 30 { store.append(level: .info, category: "Rotate", message: "中 \(index)") }
            store.flush()
            let whole = String(decoding: store.readRecent(), as: UTF8.self)
            let lines = whole.split(separator: "\n").map(String.init)
            #expect(lines.map { String($0.suffix(2)) } == (30 - lines.count ..< 30).map(String.init) && lines.count > 10)
            let length = lines[0].utf8.count + 1
            for maxBytes in length * 7 ..< length * 8 {
                #expect(String(decoding: store.readRecent(maxBytes: maxBytes), as: UTF8.self) == lines.suffix(7).map { $0 + "\n" }.joined())
            }
            #expect(store.readRecent(maxBytes: length - 1).isEmpty && store.readRecent(maxBytes: 0).isEmpty)
        }
    }

    @Test func whatOlderVersionsWrote_isGoneAtTheStart_andIsNeverShared() throws {
        let fm = FileManager.default
        let directory = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let logs = LogStore.logDirectory(baseDirectory: directory)
        try fm.createDirectory(at: logs, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: directory) }
        func writeAsBefore() throws {
            for name in ["FlowDown.log"] + (1 ... 5).map({ "FlowDown.log.\($0)" }) {
                try Data("my message, my key\n".utf8).write(to: logs.appendingPathComponent(name))
            }
        }
        func shared(after line: String) throws -> [String] {
            let store = LogStore(directory: directory)
            store.append(level: .info, category: "Tests", message: line)
            let text = String(decoding: store.readRecent(), as: UTF8.self)
            #expect(try text == store.readTail() && fm.contentsOfDirectory(atPath: logs.path) == [store.logFileURL.lastPathComponent])
            return text.split(separator: "\n").compactMap { $0.split(separator: " ").last.map(String.init) }
        }
        try writeAsBefore()
        #expect(try shared(after: "first") == ["first"])
        #expect(try shared(after: "second") == ["first", "second"])
        // An older version was used once more in between.
        try writeAsBefore()
        #expect(try shared(after: "third") == ["first", "second", "third"])
    }

    @Test func errorsAreLoggedWithoutWhatTheySay_andPathsWithoutTheUser() throws {
        let room = NSError(domain: NSPOSIXErrorDomain, code: 28)
        let error = NSError(domain: NSCocoaErrorDomain, code: 640, userInfo: [NSLocalizedDescriptionKey: "Secret", NSUnderlyingErrorKey: room])
        #expect(error.logCode == "NSCocoaErrorDomain 640 (NSPOSIXErrorDomain 28)")
        guard let user = LogStore.userFolder else { return }
        try withStore { store in
            store.append(level: .info, category: "Tests", message: "cannot write \(user)/Documents/a")
            store.flush()
            #expect(store.readTail().hasSuffix("cannot write ~/Documents/a\n"))
        }
    }

    @Test func rotationRollsOverAndClearRemovesAllFiles() throws {
        try withStore(maxFileSize: 128, maxFiles: 2) { store in
            let fm = FileManager.default
            for index in 0 ..< 12 { store.append(level: .info, category: "Rotate", message: "line-\(index)") }
            store.append(level: .info, category: "Rotate", message: "latest-entry")
            store.flush()
            #expect(fm.fileExists(atPath: store.logFileURL.path))
            #expect([1, 2].allSatisfy { fm.fileExists(atPath: store.rotatedFileURL(index: $0).path) })
            #expect(!fm.fileExists(atPath: store.rotatedFileURL(index: 3).path))
            #expect(store.readTail(maxBytes: 256).contains("latest-entry"))
            store.clear()
            #expect(((try? fm.contentsOfDirectory(at: store.logDirectory, includingPropertiesForKeys: nil)) ?? []).isEmpty && store.readTail().isEmpty)
        }
    }

    @Test func categoryResolverInfersDefaults() {
        for (name, expected) in [("ModelInference", "Model"), ("NetworkService", "Network"), ("UserInterfaceView", "UI"), ("DatabaseManager", "Database"), ("Other", "App")] {
            #expect(Logger.resolveCategory(fileID: "/tmp/\(name).swift") == expected)
        }
    }

    private func withStore(maxFileSize: Int = 512, maxFiles: Int = 3, body: (LogStore) throws -> Void) throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try body(LogStore(directory: directory, maxFileSize: maxFileSize, maxFiles: maxFiles))
    }
}
