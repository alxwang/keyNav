import Foundation
import zlib

/// Random-access reader for dictzip files (`.dict.dz`): gzip whose extra field lists independently
/// compressed chunks, so any range can be read by inflating only the chunks that hold it.
final class DictZip {
    private let data: Data
    private let chunkLength: Int
    /// Compressed start offset of every chunk, plus the end of the last one.
    private let chunkOffsets: [Int]
    private var cache: [Int: Data] = [:]
    private var cacheOrder: [Int] = []

    init?(data: Data) {
        let b = [UInt8](data.prefix(1 << 16))   // the header and chunk table fit in 64 KB
        func u16(_ i: Int) -> Int { Int(b[i]) | Int(b[i + 1]) << 8 }
        guard b.count > 12, b[0] == 0x1f, b[1] == 0x8b, b[2] == 8, b[3] & 4 != 0 else { return nil }
        let flags = b[3]
        let extraEnd = 12 + u16(10)
        guard extraEnd <= b.count else { return nil }
        var chunkLength = 0
        var sizes: [Int] = []
        var q = 12
        while q + 4 <= extraEnd {
            let len = u16(q + 2)
            let body = q + 4
            if b[q] == UInt8(ascii: "R"), b[q + 1] == UInt8(ascii: "A"), len >= 6, body + len <= b.count {
                chunkLength = u16(body + 2)
                let count = u16(body + 4)
                guard body + 6 + 2 * count <= b.count else { return nil }
                sizes = (0..<count).map { u16(body + 6 + 2 * $0) }
            }
            q = body + len
        }
        var p = extraEnd
        if flags & 8 != 0 { while p < b.count, b[p] != 0 { p += 1 }; p += 1 }   // file name
        if flags & 16 != 0 { while p < b.count, b[p] != 0 { p += 1 }; p += 1 }  // comment
        if flags & 2 != 0 { p += 2 }                                            // header CRC
        guard chunkLength > 0, !sizes.isEmpty else { return nil }
        var offsets = [p]
        offsets.reserveCapacity(sizes.count + 1)
        for s in sizes { offsets.append(offsets[offsets.count - 1] + s) }
        self.data = data
        self.chunkLength = chunkLength
        self.chunkOffsets = offsets
    }

    func read(offset: Int, size: Int) -> Data? {
        guard size > 0 else { return Data() }
        let first = offset / chunkLength, last = (offset + size - 1) / chunkLength
        guard last < chunkOffsets.count - 1 else { return nil }
        var out = Data()
        for i in first...last {
            guard let c = chunk(i) else { return nil }
            out.append(c)
        }
        let start = offset - first * chunkLength
        guard start + size <= out.count else { return nil }
        return out.subdata(in: start..<(start + size))
    }

    private func chunk(_ i: Int) -> Data? {
        if let c = cache[i] { return c }
        let start = chunkOffsets[i], end = chunkOffsets[i + 1]
        guard end <= data.count else { return nil }
        var out = Data(count: chunkLength)
        let length = chunkLength
        var produced = 0
        let ok = data.withUnsafeBytes { (src: UnsafeRawBufferPointer) -> Bool in
            out.withUnsafeMutableBytes { (dst: UnsafeMutableRawBufferPointer) -> Bool in
                var s = z_stream()
                guard inflateInit2_(&s, -15, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else { return false }
                defer { inflateEnd(&s) }
                s.next_in = UnsafeMutablePointer(mutating: src.baseAddress!.assumingMemoryBound(to: Bytef.self) + start)
                s.avail_in = uInt(end - start)
                s.next_out = dst.baseAddress!.assumingMemoryBound(to: Bytef.self)
                s.avail_out = uInt(length)
                let r = inflate(&s, Z_SYNC_FLUSH)
                produced = length - Int(s.avail_out)
                return r == Z_OK || r == Z_STREAM_END || (r == Z_BUF_ERROR && produced > 0)
            }
        }
        guard ok else { return nil }
        out.count = produced
        cache[i] = out
        cacheOrder.append(i)
        if cacheOrder.count > 16 { cache[cacheOrder.removeFirst()] = nil }
        return out
    }
}

/// One StarDict dictionary (.ifo + .idx + .dict[.dz]).
final class StarDict {
    let id: String
    let name: String
    let wordCount: Int
    let folder: URL

    private let idx: Data
    private var entryStarts: [Int32] = []
    private let offsetSize: Int
    private let sameTypeSequence: String?
    private let readDict: (Int, Int) -> Data?

    enum LoadError: Error { case missing(String), badFormat(String) }

    init(ifo: URL) throws {
        let text = try String(contentsOf: ifo, encoding: .utf8)
        var fields: [String: String] = [:]
        for line in text.split(whereSeparator: \.isNewline) {
            guard let eq = line.firstIndex(of: "=") else { continue }
            fields[String(line[..<eq]).trimmingCharacters(in: .whitespaces)] = String(line[line.index(after: eq)...])
        }
        let base = ifo.deletingPathExtension()
        id = base.lastPathComponent
        folder = ifo.deletingLastPathComponent()
        name = fields["bookname"] ?? id
        wordCount = Int(fields["wordcount"] ?? "") ?? 0
        offsetSize = fields["idxoffsetbits"] == "64" ? 8 : 4
        sameTypeSequence = fields["sametypesequence"]

        let idxURL = base.appendingPathExtension("idx")
        guard FileManager.default.fileExists(atPath: idxURL.path) else {
            throw LoadError.missing("\(id).idx (a compressed .idx.gz isn't supported)")
        }
        idx = try Data(contentsOf: idxURL, options: .alwaysMapped)

        let dz = base.appendingPathExtension("dict.dz"), plain = base.appendingPathExtension("dict")
        if FileManager.default.fileExists(atPath: dz.path) {
            let raw = try Data(contentsOf: dz, options: .alwaysMapped)
            guard let reader = DictZip(data: raw) else { throw LoadError.badFormat("\(id).dict.dz is not dictzip") }
            let lock = NSLock()
            readDict = { o, s in lock.lock(); defer { lock.unlock() }; return reader.read(offset: o, size: s) }
        } else if FileManager.default.fileExists(atPath: plain.path) {
            let raw = try Data(contentsOf: plain, options: .alwaysMapped)
            readDict = { o, s in o + s <= raw.count ? raw.subdata(in: o..<(o + s)) : nil }
        } else {
            throw LoadError.missing("\(id).dict.dz")
        }
        indexEntries()
    }

    private func indexEntries() {
        var starts: [Int32] = []
        starts.reserveCapacity(wordCount)
        let skip = offsetSize + 4
        idx.withUnsafeBytes { (p: UnsafeRawBufferPointer) in
            let n = p.count
            var i = 0
            while i < n {
                starts.append(Int32(i))
                while i < n, p[i] != 0 { i += 1 }
                i += 1 + skip
            }
        }
        entryStarts = starts
    }

    /// StarDict orders the index with g_ascii_strcasecmp; compare the same way.
    private static func asciiFold(_ c: UInt8) -> UInt8 { (c >= 65 && c <= 90) ? c + 32 : c }

    private func compare(_ key: [UInt8], entry: Int, _ p: UnsafeRawBufferPointer) -> Int {
        var i = Int(entryStarts[entry]), k = 0
        while true {
            let a: UInt8 = k < key.count ? Self.asciiFold(key[k]) : 0
            let b = Self.asciiFold(p[i])
            if a != b { return Int(a) - Int(b) }
            if a == 0 { return 0 }
            i += 1; k += 1
        }
    }

    private func entryWord(_ entry: Int, _ p: UnsafeRawBufferPointer) -> (word: String, end: Int) {
        let s = Int(entryStarts[entry])
        var e = s
        while p[e] != 0 { e += 1 }
        return (String(decoding: UnsafeRawBufferPointer(rebasing: p[s..<e]), as: UTF8.self), e)
    }

    private func readUInt(_ p: UnsafeRawBufferPointer, _ at: Int, _ size: Int) -> Int {
        var v = 0
        for j in 0..<size { v = v << 8 | Int(p[at + j]) }
        return v
    }

    /// Definitions for `word`, matching case-insensitively (exact-case matches first).
    func lookup(_ word: String) -> [String] {
        let key = Array(word.utf8)
        guard !key.isEmpty, !entryStarts.isEmpty else { return [] }
        return idx.withUnsafeBytes { (p: UnsafeRawBufferPointer) -> [String] in
            var lo = 0, hi = entryStarts.count
            while lo < hi {
                let mid = (lo + hi) / 2
                if compare(key, entry: mid, p) > 0 { lo = mid + 1 } else { hi = mid }
            }
            var hits: [(exact: Bool, text: String)] = []
            var i = lo
            while i < entryStarts.count, compare(key, entry: i, p) == 0, hits.count < 8 {
                let (w, end) = entryWord(i, p)
                let offset = readUInt(p, end + 1, offsetSize)
                let size = readUInt(p, end + 1 + offsetSize, 4)
                if let d = readDict(offset, size), let text = Self.render(d, types: sameTypeSequence), !text.isEmpty {
                    hits.append((w == word, text))
                }
                i += 1
            }
            return hits.sorted { $0.exact && !$1.exact }.map(\.text)
        }
    }

    // MARK: Rendering

    private static let textTypes: Set<Character> = ["m", "l", "t", "y", "g", "h", "x", "k", "w", "r"]

    static func render(_ data: Data, types: String?) -> String? {
        var parts: [String] = []
        if let types, !types.isEmpty {
            // Fields in the given order; all but the last are NUL-terminated (lowercase) or size-prefixed.
            var rest = data[...]
            for (n, t) in types.enumerated() {
                let isLast = n == types.count - 1
                var field: Data
                if t.isLowercase {
                    if isLast { field = Data(rest); rest = rest.suffix(0) } else {
                        let end = rest.firstIndex(of: 0) ?? rest.endIndex
                        field = Data(rest[..<end]); rest = rest[min(end + 1, rest.endIndex)...]
                    }
                } else {
                    if isLast { field = Data(rest); rest = rest.suffix(0) } else {
                        guard rest.count >= 4 else { break }
                        let s = rest.prefix(4).reduce(0) { $0 << 8 | Int($1) }
                        let start = rest.startIndex + 4
                        field = Data(rest[start..<min(start + s, rest.endIndex)]); rest = rest[min(start + s, rest.endIndex)...]
                    }
                }
                if textTypes.contains(t) { parts.append(clean(String(decoding: field, as: UTF8.self), type: t)) }
            }
        } else {
            var rest = data[...]
            while let t = rest.first.map({ Character(UnicodeScalar($0)) }) {
                rest = rest.dropFirst()
                if t.isLowercase {
                    let end = rest.firstIndex(of: 0) ?? rest.endIndex
                    if textTypes.contains(t) { parts.append(clean(String(decoding: rest[..<end], as: UTF8.self), type: t)) }
                    rest = rest[min(end + 1, rest.endIndex)...]
                } else {
                    guard rest.count >= 4 else { break }
                    let s = rest.prefix(4).reduce(0) { $0 << 8 | Int($1) }
                    rest = rest.dropFirst(4)
                    rest = rest.dropFirst(s)
                }
            }
        }
        let text = parts.filter { !$0.isEmpty }.joined(separator: "\n")
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func clean(_ s: String, type: Character) -> String {
        guard "ghxk".contains(type) else { return s }
        var t = s.replacingOccurrences(of: "<br\\s*/?>", with: "\n", options: [.regularExpression, .caseInsensitive])
        t = t.replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
        for (e, c) in [("&lt;", "<"), ("&gt;", ">"), ("&quot;", "\""), ("&apos;", "'"), ("&nbsp;", " "), ("&amp;", "&")] {
            t = t.replacingOccurrences(of: e, with: c)
        }
        return t
    }
}

/// All StarDict dictionaries found in a folder (searched recursively).
final class DictionaryLibrary: @unchecked Sendable {
    static let shared = DictionaryLibrary()
    init() {}

    struct Info: Identifiable, Equatable, Sendable {
        let id: String
        let name: String
        let wordCount: Int
        let path: String
    }

    struct Entry: Sendable {
        let dictionary: String
        let text: String
    }

    private let lock = NSLock()
    private var dicts: [StarDict] = []
    private(set) var errors: [String] = []

    var infos: [Info] {
        lock.lock(); defer { lock.unlock() }
        return dicts.map { Info(id: $0.id, name: $0.name, wordCount: $0.wordCount, path: $0.folder.path) }
    }

    /// (Re)loads every dictionary under `folder`. Slow-ish (reads the indexes); call off the main thread.
    @discardableResult
    func load(folder: URL) -> [Info] {
        var found: [StarDict] = []
        var errs: [String] = []
        let en = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: nil)
        var ifos: [URL] = []
        while let url = en?.nextObject() as? URL {
            if url.pathExtension == "ifo" { ifos.append(url) }
        }
        for ifo in ifos.sorted(by: { $0.path < $1.path }) {
            do { found.append(try StarDict(ifo: ifo)) } catch { errs.append("\(ifo.lastPathComponent): \(error)") }
        }
        lock.lock()
        dicts = found
        errors = errs
        lock.unlock()
        log.notice("loaded \(found.count) dictionaries from \(folder.path, privacy: .public)")
        return infos
    }

    /// Looks up `word` (trying simple inflection stems too) in the enabled dictionaries.
    /// Returns the headword that matched and one entry per dictionary that has it.
    func lookup(_ word: String, disabled: Set<String>) -> (headword: String, entries: [Entry])? {
        lock.lock()
        let active = dicts.filter { !disabled.contains($0.id) }
        lock.unlock()
        for candidate in Self.candidates(for: word) {
            let entries = active.flatMap { d in d.lookup(candidate).prefix(2).map { Entry(dictionary: d.name, text: $0) } }
            if !entries.isEmpty { return (candidate, entries) }
        }
        return nil
    }

    /// The word itself, then lowercase, then stems for common English inflections
    /// (runs → run, studies → study, stopped → stop, making → make, bigger → big).
    static func candidates(for raw: String) -> [String] {
        let word = raw.trimmingCharacters(in: CharacterSet.punctuationCharacters.union(.whitespacesAndNewlines).union(.symbols))
        guard !word.isEmpty else { return [] }
        var out = [word]
        func add(_ s: String) { if s.count >= 2, !out.contains(s) { out.append(s) } }
        let lower = word.lowercased()
        add(lower)
        guard lower.allSatisfy({ $0.isASCII && $0.isLetter }) else { return out }

        func undouble(_ s: String) -> String? {
            guard s.count >= 3, let l = s.last, s.dropLast().last == l, !"aeiou".contains(l) else { return nil }
            return String(s.dropLast())
        }
        func stem(_ suffix: String, _ handle: (String) -> Void) {
            guard lower.hasSuffix(suffix), lower.count > suffix.count + 1 else { return }
            handle(String(lower.dropLast(suffix.count)))
        }
        stem("ies") { add($0 + "y") }
        stem("ied") { add($0 + "y") }
        stem("es") { add($0) }
        stem("s") { if !lower.hasSuffix("ss") { add($0) } }
        stem("ed") { s in add(s); add(s + "e"); if let u = undouble(s) { add(u) } }
        stem("ing") { s in add(s); add(s + "e"); if let u = undouble(s) { add(u) } }
        stem("ier") { add($0 + "y") }
        stem("iest") { add($0 + "y") }
        stem("er") { s in add(s); add(s + "e"); if let u = undouble(s) { add(u) } }
        stem("est") { s in add(s); add(s + "e"); if let u = undouble(s) { add(u) } }
        stem("ly") { add($0) }
        return out
    }
}
