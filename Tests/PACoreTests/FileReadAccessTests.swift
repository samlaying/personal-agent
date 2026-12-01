import Foundation
import Testing
@testable import PACore

struct FileReadAccessTests {
    @Test func scopeFollowsActualTargetAndRejectsReplacementSymlink() throws {
        let manager = FileManager.default
        let temp = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let root = temp.appendingPathComponent("allowed")
        let sibling = temp.appendingPathComponent("allowed-other")
        try manager.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: temp) }
        try Data("测试".utf8).write(to: sibling)
        let inner = root.appendingPathComponent("inside")
        try Data().write(to: inner)
        let trusted = try FileReadAccess(path: root.path, trustedDirectory: nil).path
        let read = try FileReadAccess(path: inner.path, trustedDirectory: trusted)
        #expect(read.risk == .readOnly)
        #expect(try FileReadAccess(path: sibling.path, trustedDirectory: trusted).risk == .sensitiveRead)
        #expect(try FileReadAccess(path: inner.path, trustedDirectory: nil).risk == .sensitiveRead)
        try manager.removeItem(at: inner)
        try manager.createSymbolicLink(at: inner, withDestinationURL: sibling)
        #expect(throws: (any Error).self) { try read.openHandle(directory: false) }
        #expect(try FileReadAccess(path: inner.path, trustedDirectory: trusted).risk == .sensitiveRead)
        #expect(try FileReadAccess(path: root.path, trustedDirectory: trusted).entries().map(\.name) == ["inside"])
    }
}
