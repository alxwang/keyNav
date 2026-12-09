import XCTest
@testable import KeyNav

final class TranslateRouteTests: XCTestCase {
    func testRoutes() {
        XCTAssertEqual(TextClassifier.route("apple"), .dictionary)
        XCTAssertEqual(TextClassifier.route("  Running, "), .dictionary)
        XCTAssertEqual(TextClassifier.route("苹果"), .dictionary)
        XCTAssertEqual(TextClassifier.route("take it easy"), .phrase)
        XCTAssertEqual(TextClassifier.route("good morning!"), .phrase)
        XCTAssertEqual(TextClassifier.route("不要紧张慢慢来"), .phrase)
        XCTAssertEqual(TextClassifier.route("The quick brown fox jumps over the lazy dog."), .ai)
        XCTAssertEqual(TextClassifier.route("Hi. How are you"), .ai)
        XCTAssertEqual(TextClassifier.route("今天天气很好，我们去公园散步吧。"), .ai)
    }

    func testTargets() {
        XCTAssertEqual(TextClassifier.target(for: "hello").code, "zh-CN")
        XCTAssertEqual(TextClassifier.target(for: "你好").code, "en")
    }

    func testStemCandidates() {
        XCTAssertTrue(DictionaryLibrary.candidates(for: "running").contains("run"))
        XCTAssertTrue(DictionaryLibrary.candidates(for: "studies").contains("study"))
        XCTAssertTrue(DictionaryLibrary.candidates(for: "making").contains("make"))
        XCTAssertTrue(DictionaryLibrary.candidates(for: "stopped").contains("stop"))
        XCTAssertTrue(DictionaryLibrary.candidates(for: "bigger").contains("big"))
        XCTAssertEqual(DictionaryLibrary.candidates(for: "Apple.").prefix(2), ["Apple", "apple"])
        XCTAssertEqual(DictionaryLibrary.candidates(for: "class").contains("clas"), false)
    }
}

final class StarDictTests: XCTestCase {
    /// Builds a tiny uncompressed StarDict and looks words up in it.
    func testLookupInSyntheticDictionary() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("knav-dict-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        // Sorted the StarDict way (ASCII case-insensitive).
        let words = [("Apple", "苹果"), ("banana", "香蕉"), ("run", "跑")]
        var idx = Data(), dict = Data()
        for (w, d) in words {
            let body = Data(d.utf8)
            idx.append(Data(w.utf8)); idx.append(0)
            for v in [UInt32(dict.count), UInt32(body.count)] { withUnsafeBytes(of: v.bigEndian) { idx.append(contentsOf: $0) } }
            dict.append(body)
        }
        try idx.write(to: dir.appendingPathComponent("t.idx"))
        try dict.write(to: dir.appendingPathComponent("t.dict"))
        try "StarDict's dict ifo file\nversion=2.4.2\nwordcount=3\nbookname=Test\nsametypesequence=m\n"
            .write(to: dir.appendingPathComponent("t.ifo"), atomically: true, encoding: .utf8)

        let lib = DictionaryLibrary()
        XCTAssertEqual(lib.load(folder: dir).map(\.name), ["Test"])
        XCTAssertEqual(lib.lookup("apple", disabled: [])?.entries.first?.text, "苹果")
        XCTAssertEqual(lib.lookup("running", disabled: [])?.headword, "run")
        XCTAssertNil(lib.lookup("cherry", disabled: []))
        XCTAssertNil(lib.lookup("apple", disabled: ["t"]))
    }

    /// Uses the real dictionaries in Dict/ when present (they are not in git).
    func testRealDictionariesIfPresent() throws {
        let dir = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Dict")
        guard FileManager.default.fileExists(atPath: dir.path) else { throw XCTSkip("no Dict folder") }
        let lib = DictionaryLibrary()
        let infos = lib.load(folder: dir)
        XCTAssertEqual(infos.count, 5, "errors: \(lib.errors)")
        let hit = try XCTUnwrap(lib.lookup("translation", disabled: []))
        XCTAssertGreaterThanOrEqual(hit.entries.count, 3)
        for e in hit.entries { XCTAssertTrue(TextClassifier.isChinese(e.text), "\(e.dictionary): \(e.text.prefix(80))") }
        let zh = try XCTUnwrap(lib.lookup("苹果", disabled: []))
        XCTAssertTrue(zh.entries.contains { $0.text.lowercased().contains("apple") })
        print("SAMPLE", hit.entries.map { "[\($0.dictionary)] \($0.text.prefix(120))" }.joined(separator: "\n"))
    }
}

final class ModelFilterTests: XCTestCase {
    func testChatModelFilter() {
        for id in ["gpt-4o-mini", "gpt-4.1", "o3-mini", "chatgpt-4o-latest"] { XCTAssertTrue(OpenAITranslator.isChatModel(id), id) }
        for id in ["text-embedding-3-small", "whisper-1", "tts-1", "dall-e-3", "gpt-4o-audio-preview",
                   "gpt-4o-realtime-preview", "omni-moderation-latest", "gpt-image-1", "davinci-002"] {
            XCTAssertFalse(OpenAITranslator.isChatModel(id), id)
        }
    }
}

final class ReasoningModelTests: XCTestCase {
    func testReasoningDetection() {
        for m in ["gpt-5-mini", "gpt-5", "gpt-5.1", "o3-mini", "o4-mini"] { XCTAssertTrue(OpenAITranslator.isReasoningModel(m), m) }
        for m in ["gpt-4o-mini", "gpt-4.1-mini", "gpt-5-chat-latest", "chatgpt-4o-latest"] { XCTAssertFalse(OpenAITranslator.isReasoningModel(m), m) }
    }
}

final class LocalModelTests: XCTestCase {
    func testPromptUsesTencentTemplate() {
        XCTAssertEqual(LocalModel.prompt(for: "Hello", targetCode: "zh-CN"), "把下面的文本翻译成中文，不要额外解释。\n\nHello")
        XCTAssertEqual(LocalModel.prompt(for: "你好", targetCode: "en"), "把下面的文本翻译成英语，不要额外解释。\n\n你好")
    }

    func testDecodablePrefixKeepsPartialCharacterBack() {
        let bytes = Array("中文".utf8)
        XCTAssertEqual(LlamaEngine.decodablePrefix(bytes), "中文")
        XCTAssertEqual(LlamaEngine.decodablePrefix(Array(bytes.dropLast())), "中")   // second character incomplete
    }
}

final class PolishTests: XCTestCase {
    func testTabCyclesThroughLevels() {
        XCTAssertEqual(PolishLevel.none.next, .light)
        XCTAssertEqual(PolishLevel.light.next, .rewrite)
        XCTAssertEqual(PolishLevel.rewrite.next, .none)
    }

    func testCleanDropsThinkBlockAndWhitespace() {
        XCTAssertEqual(Polisher.clean("<think>\n嗯…\n</think>\n\n明天下午三点开会。\n"), "明天下午三点开会。")
        XCTAssertEqual(Polisher.clean("  We meet at 3 pm.  "), "We meet at 3 pm.")
    }

    func testLevelsHaveDistinctPrompts() {
        XCTAssertNotEqual(Polisher.system(for: .light), Polisher.system(for: .rewrite))
        XCTAssertTrue(Polisher.prompt(for: "abc").hasSuffix("abc"))
    }

    func testPolishModelURLsMatchFiles() {
        for m in PolishModel.allCases {
            XCTAssertEqual(m.spec.url.lastPathComponent, m.spec.fileName)
            XCTAssertEqual(m.spec.subfolder, "polish")
        }
    }
}

@MainActor
final class NotesWriterTests: XCTestCase {
    func testTitleHasTimestampAndPlace() {
        var c = DateComponents(); c.year = 2026; c.month = 12; c.day = 8; c.hour = 15; c.minute = 42
        let date = Calendar.current.date(from: c)!
        XCTAssertEqual(NotesWriter.title(date: date, place: "徐汇区, 上海市"), "2026-12-08 15:42 · 徐汇区, 上海市")
        XCTAssertEqual(NotesWriter.title(date: date, place: nil), "2026-12-08 15:42")
    }

    func testHTMLEscapesAndKeepsLines() {
        let html = NotesWriter.html(title: "T", body: "a < b\n\nc & d")
        XCTAssertEqual(html, "<div><h1>T</h1></div><div>a &lt; b</div><div><br></div><div>c &amp; d</div>")
    }

    func testAppleScriptEscaping() {
        XCTAssertEqual(NotesWriter.escapeAppleScript(#"say "hi" \ bye"#), #"say \"hi\" \\ bye"#)
    }
}

final class WordingCheckTests: XCTestCase {
    func testNoIssues() {
        XCTAssertEqual(WordingCheck.parse("无"), [])
        XCTAssertEqual(WordingCheck.parse("<think>\n\n</think>\n\n无"), [])
    }

    func testParsesIssues() {
        let out = """
        1. 年轻人都不靠谱 ||| 把群体说成每个人都这样，缺少依据 ||| 有些年轻人做事不够稳妥
        - "The fix is done" ||| 修复还没完成 ||| The fix is in progress
        """
        let issues = WordingCheck.parse(out)
        XCTAssertEqual(issues.count, 2)
        XCTAssertEqual(issues[0].quote, "年轻人都不靠谱")
        XCTAssertEqual(issues[0].suggestion, "有些年轻人做事不够稳妥")
        XCTAssertEqual(issues[1].quote, "The fix is done")
        XCTAssertEqual(issues[1].problem, "修复还没完成")
    }
}
