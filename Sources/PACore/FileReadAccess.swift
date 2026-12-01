import Foundation
import Darwin

/// 一次调用只解析一次目标；审批卡与执行端共用该路径。
struct FileReadAccess: Sendable {
    let path: String
    let risk: RiskLevel

    init(path raw: String, trustedDirectory: String?) throws {
        let input = FilePath.resolve(raw).path
        guard !raw.utf8.contains(0), let resolved = realpath(input, nil) else {
            throw ToolError.failed("无法定位读取目标：\(input)")
        }
        defer { free(resolved) }
        path = String(cString: resolved)
        if let root = trustedDirectory, !root.isEmpty,
           path.utf8.elementsEqual(root.utf8) || path.utf8.starts(with: (root == "/" ? "/" : root + "/").utf8) {
            risk = .readOnly
        } else {
            risk = .sensitiveRead
        }
    }

    func openHandle(directory: Bool) throws -> FileHandle {
        // 审批后若任何路径组件被换成符号链接，系统直接拒绝打开。
        let flags = O_RDONLY | O_CLOEXEC | O_NOFOLLOW_ANY | O_NONBLOCK | (directory ? O_DIRECTORY : 0)
        let fd = open(path, flags)
        guard fd >= 0 else { throw ToolError.failed("无法安全打开：\(path)") }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0, directory || (info.st_mode & S_IFMT) == S_IFREG else {
            throw ToolError.failed("请选择普通文本文件：\(path)")
        }
        return handle
    }

    func entries() throws -> [(name: String, directory: Bool, size: Int64)] {
        let handle = try openHandle(directory: true)
        defer { try? handle.close() }
        let fd = dup(handle.fileDescriptor)
        guard fd >= 0 else { throw ToolError.failed("无法读取目录：\(path)") }
        guard let stream = fdopendir(fd) else {
            close(fd)
            throw ToolError.failed("无法读取目录：\(path)")
        }
        defer { closedir(stream) }
        var entries: [(name: String, directory: Bool, size: Int64)] = []
        while true {
            errno = 0
            guard let entry = readdir(stream) else {
                if errno != 0 { throw ToolError.failed("目录读取中断：\(path)") }
                return entries
            }
            let name = withUnsafeBytes(of: entry.pointee.d_name) {
                String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self)
            }
            guard name != ".", name != ".." else { continue }
            var info = stat()
            guard fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else { continue }
            entries.append((name, info.st_mode & S_IFMT == S_IFDIR, info.st_size))
        }
    }
}
