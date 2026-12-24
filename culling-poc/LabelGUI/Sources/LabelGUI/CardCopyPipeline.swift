import CryptoKit
import Darwin
import Foundation

// MARK: - 复制一个文件的两步，和两步之间的交接（2026-12-23）
//
// 以前一个文件从头走到尾才轮到下一个：读一块 → 算 → 写 → …… → 重读校验 → 改名，读卡器大半时间在等；而且「重读校验」
// 读到的是系统还留在内存里的那一份（实测写完 100% 还在内存里，1 GB 读 47 毫秒），盘真写坏了也查不出来。现在：
// - 第一步 stage：读卡、算 SHA-256、写 `.名字.part`、fsync。读和写交叠（读卡那条线程先把下一块读好）；读写都绕过系统缓存
//   （F_NOCACHE）—— 光在重读时绕没用：写的时候留在内存里的页，重读照样从内存给（实测）。
// - 第二步 settle：从盘上把 .part 整份重读一遍、和读卡时算的比，对上才改成正式名字。
// - CardImporter.execute 里两步各一条线程，按文件交叠：校验这一个的时候已经在读下一个。
// 数据安全的几条（卡只读、只写目标文件夹里、.part、校验过才改名、绝不覆盖）和以前一样，见 CardImport.swift 开头。

/// 一头放、一头取，满了放的等、空了取的等。
final class HandoffQueue<Item>: @unchecked Sendable {
    private let condition = NSCondition()
    private var items: [Item] = []
    /// 取走了、还没做完的（finishOne 才算完）。
    private var working = 0
    private var closed = false
    private let limit: Int

    init(limit: Int) { self.limit = max(1, limit) }

    func push(_ item: Item) {
        condition.lock()
        while items.count + working >= limit { condition.wait() }
        items.append(item)
        condition.broadcast()
        condition.unlock()
    }

    /// nil = 关了、也取完了。
    func next() -> Item? {
        condition.lock()
        defer { condition.unlock() }
        while items.isEmpty {
            if closed { return nil }
            condition.wait()
        }
        working += 1
        return items.removeFirst()
    }

    /// next() 拿走的那一件做完了（位子空出来）。
    func finishOne() {
        condition.lock()
        working -= 1
        condition.broadcast()
        condition.unlock()
    }

    /// 等到放进去的都做完。
    func waitUntilIdle() {
        condition.lock()
        while !items.isEmpty || working > 0 { condition.wait() }
        condition.unlock()
    }

    func close() {
        condition.lock()
        closed = true
        condition.broadcast()
        condition.unlock()
    }
}

/// 复制用的内存块（按页对齐：绕过缓存的读写要求这个）。一次导入几千个文件，反复要、反复还很费，留几块接着用。
private final class CopyBuffers: @unchecked Sendable {
    static let shared = CopyBuffers()
    static let size = 8 << 20
    private let lock = NSLock()
    private var spare: [UnsafeMutableRawPointer] = []

    func take() -> UnsafeMutableRawPointer {
        lock.lock()
        defer { lock.unlock() }
        return spare.popLast() ?? UnsafeMutableRawPointer.allocate(byteCount: Self.size, alignment: 16_384)
    }

    func give(_ buffer: UnsafeMutableRawPointer) {
        lock.lock()
        defer { lock.unlock() }
        if spare.count < 8 { spare.append(buffer) } else { buffer.deallocate() }
    }

    func drop() {
        lock.lock()
        defer { lock.unlock() }
        spare.forEach { $0.deallocate() }
        spare = []
    }
}

extension CardImporter {
    /// 写好、落了盘、还没校验的一个文件（`.名字.part`）。
    struct Staged {
        let copy: Copy
        let part: URL
        /// 读卡时算的。
        let digest: SHA256.Digest
    }

    /// 校验过、改成正式名字的。
    struct Settled {
        /// 账本 key（指纹读不出来 = nil：文件好好的，只是不记账，下次导进同一个文件夹时整份比对会认出来）。
        let key: String?
        let sha256: String
    }

    /// 导完一批以后把留着的内存块还掉。
    static func releaseCopyBuffers() { CopyBuffers.shared.drop() }

    /// 绕过系统缓存打开着的文件，一块一块交给 `use`。大文件另开一条线程先把下一块读好；一块就读完的小文件不值得。
    private static func stream(_ fd: Int32, size: Int64, cancel: AnalysisEngine.CancelFlag?,
                               use: (UnsafeRawBufferPointer) throws -> Void) throws {
        func readChunk(into buffer: UnsafeMutableRawPointer) -> Int {
            while true {
                let n = read(fd, buffer, CopyBuffers.size)
                if n < 0, errno == EINTR { continue }
                return n
            }
        }
        if size < Int64(CopyBuffers.size) {
            let buffer = CopyBuffers.shared.take()
            defer { CopyBuffers.shared.give(buffer) }
            while true {
                if cancel?.isSet == true { throw ImportError.cancelled }
                let n = readChunk(into: buffer)
                if n < 0 { throw StreamReadError(code: errno) }
                if n == 0 { return }
                try use(UnsafeRawBufferPointer(start: buffer, count: n))
            }
        }
        let spare = HandoffQueue<UnsafeMutableRawPointer>(limit: 3)
        // count < 0 = 读出错，errno 是它的相反数。
        let ready = HandoffQueue<(buffer: UnsafeMutableRawPointer, count: Int)>(limit: 3)
        for _ in 0..<3 { spare.push(CopyBuffers.shared.take()) }
        let reader = DispatchGroup()
        DispatchQueue.global(qos: .userInitiated).async(group: reader) {
            while let buffer = spare.next() {
                spare.finishOne()
                let n = readChunk(into: buffer)
                ready.push((buffer, n < 0 ? -Int(errno) : n))
                if n <= 0 { break }
            }
            ready.close()
        }
        // 怎么出去都要等读的那条线程停下、内存块收齐（fd 是调用的人关的，不能还有人在读）。
        defer {
            spare.close()
            while let left = ready.next() {
                ready.finishOne()
                CopyBuffers.shared.give(left.buffer)
            }
            reader.wait()
            while let left = spare.next() {
                spare.finishOne()
                CopyBuffers.shared.give(left)
            }
        }
        while let chunk = ready.next() {
            ready.finishOne()
            // 先还再用不行：还了读的那条线程就会往里写。
            defer { spare.push(chunk.buffer) }
            if cancel?.isSet == true { throw ImportError.cancelled }
            if chunk.count < 0 { throw StreamReadError(code: Int32(-chunk.count)) }
            if chunk.count == 0 { return }
            try use(UnsafeRawBufferPointer(start: chunk.buffer, count: chunk.count))
        }
    }

    private struct StreamReadError: Error { let code: Int32 }

    /// 第一步：读卡，边算 SHA-256 边写成目标里的 `.名字.part`，落盘。出错 / 取消时删掉 .part。
    /// 错误分清楚：读卡出错 / 写目标出错 / 盘满 / 同名 —— 用户看到的原因不能全是「存储卡坏了」。
    static func stage(_ copy: Copy, into destination: URL, cancel: AnalysisEngine.CancelFlag,
                      onBytes: (Int64) -> Void) throws -> Staged {
        let fm = FileManager.default
        let name = copy.originalName
        let final = copy.target
        let part = final.deletingLastPathComponent().appendingPathComponent("." + final.lastPathComponent + ".part")
        try requireInside(final, destination)
        try requireInside(part, destination)
        // 计划之后才冒出来的同名文件（别的程序刚写进来）：不覆盖，报错跳过。
        if fm.fileExists(atPath: final.path) { throw ImportError.targetExists(final.lastPathComponent) }

        let input = open(copy.source.path, O_RDONLY)
        guard input >= 0 else { throw ImportError.readFailed(name, describe(errnoError(errno))) }
        defer { close(input) }
        _ = fcntl(input, F_NOCACHE, 1)

        // 上次崩掉留下的半截 —— 是我们自己的临时文件，在目标文件夹里。
        if entryExists(part) {
            do { try fm.removeItem(at: part) } catch { throw ImportError.writeFailed(name, describe(error)) }
        }
        func writeError(_ code: Int32) -> ImportError {
            code == ENOSPC ? .diskFull(name) : .writeFailed(name, describe(errnoError(code)))
        }
        // O_EXCL：刚删掉又冒出来的（包括替身）不顺着写。
        let output = open(part.path, O_WRONLY | O_CREAT | O_EXCL, 0o644)
        guard output >= 0 else {
            let code = errno
            throw code == ENOSPC ? ImportError.diskFull(name) : ImportError.writeFailed(name, "建不了临时文件（\(describe(errnoError(code)))）")
        }
        var outputOpen = true
        var finished = false
        defer {
            if outputOpen { close(output) }
            if !finished { try? fm.removeItem(at: part) }
        }
        _ = fcntl(output, F_NOCACHE, 1)

        var hasher = SHA256()
        var written: Int64 = 0
        do {
            try stream(input, size: copy.size, cancel: cancel) { chunk in
                hasher.update(bufferPointer: chunk)
                var offset = 0
                while offset < chunk.count {
                    let n = write(output, chunk.baseAddress! + offset, chunk.count - offset)
                    if n < 0 {
                        if errno == EINTR { continue }
                        throw writeError(errno)
                    }
                    offset += n
                }
                written += Int64(chunk.count)
                onBytes(Int64(chunk.count))
            }
        } catch let error as StreamReadError {
            throw ImportError.readFailed(name, describe(errnoError(error.code)))
        }
        guard fsync(output) == 0 else { throw writeError(errno) }
        var info = stat()
        guard fstat(output, &info) == 0 else { throw writeError(errno) }
        outputOpen = false
        guard close(output) == 0 else { throw writeError(errno) }
        guard written == copy.size, info.st_size == copy.size else { throw ImportError.sizeMismatch(name) }
        finished = true
        return Staged(copy: copy, part: part, digest: hasher.finalize())
    }

    /// 第二步：从盘上把 .part 重读一遍、对上了才改成正式名字（绝不覆盖）。没成就删掉 .part。
    static func settle(_ staged: Staged, cancel: AnalysisEngine.CancelFlag?) throws -> Settled {
        let fm = FileManager.default
        let copy = staged.copy, part = staged.part, final = staged.copy.target
        let name = copy.originalName
        var finished = false
        defer { if !finished { try? fm.removeItem(at: part) } }
        cacheProbe?.look(at: part)
        let reread: SHA256.Digest
        // 重读校验也看取消旗：几十 GB 的视频要读上好一会儿，别让「取消」、⌘Q 干等。
        do {
            reread = try sha256(of: part, cancel: cancel)
        } catch ImportError.cancelled {
            throw ImportError.cancelled
        } catch {
            throw ImportError.writeFailed(name, describe(error))
        }
        guard reread == staged.digest else { throw ImportError.verifyFailed(name) }

        // 时间戳跟原片一样：访达按日期排、分析的增量复用（大小 + 修改时间）都靠它。改的是目标里的 .part。
        var attrs: [FileAttributeKey: Any] = [:]
        if let m = copy.modified { attrs[.modificationDate] = m }
        if let c = copy.created { attrs[.creationDate] = c }
        if !attrs.isEmpty { try? fm.setAttributes(attrs, ofItemAtPath: part.path) }

        // RENAME_EXCL：目标已存在就失败 —— 原子的「绝不覆盖」。
        // 不是每种卷都支持它：SMB / NFS 共享、部分 exFAT 盘（macOS 14 的 exfat 内核扩展实测过；15 以后换成
        // FSKit，没实测）回 ENOTSUP。只在 ENOTSUP 时退回：lstat 看正式名字在不在，不在再普通 rename ——
        // 这两步之间不是原子的，所以在这些非 APFS 卷上「绝不覆盖」降成了尽力而为（整张开始前、stage 开头
        // 都已经查过同名，剩下的是几微秒的窗口）。用 lstat 不用 fileExists：fileExists 跟着符号链接走，
        // 悬空的符号链接会被当成「不存在」然后被 rename 盖掉。EINVAL 不算「不支持」：macOS 上那是 flags
        // 不合法或路径本身有问题，照常报错。
        var renameCode: Int32 = 0
        if pretendNoExclusiveRename {
            renameCode = ENOTSUP
        } else if renamex_np(part.path, final.path, UInt32(RENAME_EXCL)) != 0 {
            renameCode = errno
        }
        if renameCode == ENOTSUP {
            renameFallbacks.add()
            var existing = stat()
            if lstat(final.path, &existing) == 0 { throw ImportError.targetExists(final.lastPathComponent) }
            let probe = errno
            // 连「在不在」都说不清（没权限、I/O 错）：不冒险改名。
            if probe != ENOENT { throw ImportError.writeFailed(name, describe(errnoError(probe))) }
            if rename(part.path, final.path) != 0 {
                let code = errno
                if code == ENOSPC { throw ImportError.diskFull(name) }
                throw ImportError.writeFailed(name, describe(errnoError(code)))
            }
        } else if renameCode != 0 {
            if renameCode == EEXIST { throw ImportError.targetExists(final.lastPathComponent) }
            throw ImportError.writeFailed(name, String(cString: strerror(renameCode)))
        }
        finished = true
        let key = (try? fingerprint(final, size: copy.size)).map { Ledger.key(name: name, size: copy.size, fingerprint: $0) }
        return Settled(key: key, sha256: reread.map { String(format: "%02x", $0) }.joined())
    }

    /// 写好了、不要了（取消、整个停下）：删掉 .part。
    static func discard(_ staged: Staged) { try? FileManager.default.removeItem(at: staged.part) }

    /// 两步连着走：「复制原片到…」「复制高 ISO RAW」、第二份备份用这一个 —— 同一套校验、同一道绝不覆盖的闸。
    static func copyOne(_ copy: Copy, into destination: URL, cancel: AnalysisEngine.CancelFlag,
                        onBytes: (Int64) -> Void) throws -> Settled {
        try settle(stage(copy, into: destination, cancel: cancel, onBytes: onBytes), cancel: cancel)
    }

    /// 整份的 SHA-256，绕过系统缓存读（刚用 stage 写的就是从盘上读回来；别的程序写的、还留在内存里的页照样从内存给）。
    static func sha256(of url: URL, cancel: AnalysisEngine.CancelFlag? = nil) throws -> SHA256.Digest {
        let fd = open(url.path, O_RDONLY)
        guard fd >= 0 else { throw errnoError(errno) }
        defer { close(fd) }
        _ = fcntl(fd, F_NOCACHE, 1)
        var info = stat()
        guard fstat(fd, &info) == 0 else { throw errnoError(errno) }
        var hasher = SHA256()
        do {
            try stream(fd, size: Int64(info.st_size), cancel: cancel) { hasher.update(bufferPointer: $0) }
        } catch let error as StreamReadError {
            throw errnoError(error.code)
        }
        return hasher.finalize()
    }

    // MARK: 测试用：校验之前那一刻，文件还有多少留在内存里

    /// LABELGUI_TEST_CACHE_PROBE=1（只在设了 LABELGUI_DATA_DIR 时）：每个文件校验之前数一遍（mincore）。留在内存里的
    /// 那部分，重读校验读到的是内存、不是盘 —— 回归按它卡住「又退回假校验」。
    static let cacheProbe: CacheProbe? = {
        let env = ProcessInfo.processInfo.environment
        return env["LABELGUI_TEST_CACHE_PROBE"] == "1" && !(env["LABELGUI_DATA_DIR"] ?? "").isEmpty ? CacheProbe() : nil
    }()

    final class CacheProbe: @unchecked Sendable {
        private let lock = NSLock()
        private(set) var files = 0
        private(set) var pages = 0
        private(set) var resident = 0

        func look(at url: URL) {
            let fd = open(url.path, O_RDONLY)
            guard fd >= 0 else { return }
            defer { close(fd) }
            var info = stat()
            guard fstat(fd, &info) == 0, info.st_size > 0,
                  let map = mmap(nil, Int(info.st_size), PROT_READ, MAP_SHARED, fd, 0), map != MAP_FAILED else { return }
            defer { munmap(map, Int(info.st_size)) }
            let page = Int(getpagesize())
            var state = [CChar](repeating: 0, count: (Int(info.st_size) + page - 1) / page)
            guard mincore(map, Int(info.st_size), &state) == 0 else { return }
            lock.lock()
            files += 1
            pages += state.count
            resident += state.filter { $0 & 1 != 0 }.count
            lock.unlock()
        }
    }
}
