import AppKit
import Foundation

/// How dictated text is cleaned up before it's inserted. Tab cycles through these while dictating.
enum PolishLevel: Int, CaseIterable, Sendable {
    case none, light, rewrite

    var next: PolishLevel { PolishLevel(rawValue: (rawValue + 1) % PolishLevel.allCases.count)! }

    var title: String {
        switch self {
        case .none: "Original"
        case .light: "✦ Light cleanup"
        case .rewrite: "✦✦ Rewrite"
        }
    }

    var color: NSColor {
        switch self {
        case .none: .systemGray
        case .light: .systemBlue
        case .rewrite: .systemPurple
        }
    }
}

/// Local models offered for cleaning up dictation (Qwen3.5 GGUF builds from Unsloth).
enum PolishModel: String, CaseIterable, Codable, Identifiable {
    case qwen4B, qwen9B

    var id: String { rawValue }

    var spec: ModelSpec {
        let (file, size): (String, Int64) = switch self {
        case .qwen4B: ("Qwen3.5-4B-Q4_K_M.gguf", 2_740_937_888)
        case .qwen9B: ("Qwen3.5-9B-Q4_K_M.gguf", 5_680_522_464)
        }
        let repo = self == .qwen4B ? "Qwen3.5-4B-GGUF" : "Qwen3.5-9B-GGUF"
        return ModelSpec(id: "polish-\(rawValue)", name: title, fileName: file,
                         url: URL(string: "https://huggingface.co/unsloth/\(repo)/resolve/main/\(file)")!,
                         size: size, subfolder: "polish")
    }

    var title: String {
        switch self {
        case .qwen4B: "Qwen3.5 4B"
        case .qwen9B: "Qwen3.5 9B"
        }
    }

    var note: String {
        switch self {
        case .qwen4B: "faster, fine for light cleanup"
        case .qwen9B: "recommended: better at rewriting"
        }
    }
}

/// Looks over text before it's sent and points out things worth a second look. It never
/// changes the text: the author decides.
enum WordingCheck {
    struct Issue: Equatable {
        var quote: String
        var problem: String
        var suggestion: String
    }

    static let system = """
    你是发送前的把关助手。用户会给你一段他准备发出去的文字。你只负责指出真正值得他注意的地方，不修改原文。

    只检查这三类问题：
    1. 不公平的刻板印象或偏见：没有依据地用绝对化说法暗示某个群体的每个人都有某种特点；或者把群体层面的倾向直接套到某个具体的人身上。
    2. 可能误导人的说法：没有依据的断言、夸大的结论、把推测说成确定的事实。
    3. 把计划中或还没完成的事说成已经完成。

    以下是正常表达，不要提示：合理的概括、基于证据的观察、类比、比喻、幽默、对年龄或人群常见特点的一般描述。“是”“都”这类词本身不算绝对化，加了限定也不能让没有依据的说法变得可以接受。
    不要因为假想的反对意见而提示，不要说教，不要评论语气、文笔、语法或错别字。拿不准时不要提示。大多数文字没有问题。

    输出格式：每个问题一行，用 ||| 分成三段：
    原文片段 ||| 问题是什么（一句话） ||| 建议的替代说法（要准确，并保留作者原意和语气）
    没有问题时只输出：无
    说明用中文写；原文片段和替代说法用原文的语言。不要输出其他任何内容。
    """

    static func prompt(for text: String) -> String { "待检查的文字：\n\(text)" }

    static func parse(_ output: String) -> [Issue] {
        Polisher.clean(output).split(separator: "\n").compactMap { line in
            let parts = line.components(separatedBy: "|||").map {
                $0.trimmingCharacters(in: .whitespaces.union(CharacterSet(charactersIn: "\"“”「」")))
            }
            guard parts.count >= 2, !parts[0].isEmpty, !parts[1].isEmpty else { return nil }
            var quote = parts[0]
            // Drop list numbering the model may add ("1. ", "- ").
            if let r = quote.range(of: #"^(\d+[.、)]|[-•*])\s*"#, options: .regularExpression) {
                quote.removeSubrange(r)
            }
            quote = quote.trimmingCharacters(in: CharacterSet(charactersIn: "\"“”「」 "))
            return Issue(quote: quote, problem: parts[1], suggestion: parts.count > 2 ? parts[2] : "")
        }
    }
}

/// Turns raw dictation into cleaner text with a local model.
enum Polisher {
    /// Low temperature: this is editing, not writing.
    static let sampling = LlamaSampling(temperature: 0.3, topK: 20, topP: 0.8, repeatPenalty: 1.0)
    /// Qwen3.5 thinks before answering unless its reply starts with an empty think block.
    static let replyPrefix = "<think>\n\n</think>\n\n"

    static func system(for level: PolishLevel) -> String {
        switch level {
        case .none, .light:
            """
            你是语音输入的文字整理助手。用户会给你一段语音识别出来的口语文字，请做轻度整理：
            - 删除口头禅和语气词（嗯、啊、呃、那个、就是说、然后然后、you know、like 等）和无意义的重复；
            - 说话人中途改口时，只保留改正后的说法；
            - 修正明显的同音错别字，补全标点，合理断句。
            保持原来的用词、语气、语序和意思：不要改写句子，不要添加、删减或总结内容。
            专业术语和说话人自己的用词一律保留，不要换成近义词或更通俗的说法。
            保留原文的不确定语气（可能、大概、我觉得、may 等），不要把推测改成肯定。
            保留说话人的个人风格和幽默，不要改得更委婉、更“正确”或更说教。
            概括、类比、比喻，以及对某类人群的一般性描述，都是正常表达：照原样保留，不要当成偏见去删改或弱化。
            不要因为假想的反对意见而改动措辞，不要审查或净化语言；不要擅自加“可能、往往、平均而言”之类的限定，也不要删掉原有的限定。
            用原文的语言输出：原文是英文就输出英文，是中文就输出中文，绝对不要翻译。
            中英混杂的地方保持原样，英文单词不要翻译。不要回答或评论文字的内容。
            只输出整理后的文字，不要任何解释、批注或前缀。
            """
        case .rewrite:
            """
            你是语音输入的文字编辑。用户会给你一段语音识别出来的口语文字，思路可能有些乱。
            请把它改写成清晰、通顺、有条理的书面表达：
            - 理顺逻辑和先后顺序，合并重复的意思，把观点之间的关系（因为、所以、但是）说清楚；
            - 删除口头禅、语气词，以及改口之前的说法；
            - 用短句、直接的动词和常用词；说清楚是谁做什么；
            - 内容较多时可以分段，确实是并列的几点时可以用列表。
            清楚比简短更重要：不要为了简短删掉读者理解所需的内容，也不要为了显得全面而扩写。
            专业术语和说话人选定的用词必须保留，同一个概念始终用同一个词，不要换成更通俗的说法。
            保留所有事实、数字、条件和不确定语气（可能、大概、may 等），不要把推测改成肯定，也不要夸大。
            保留说话人的观点、语气、风格和幽默，不要改得更委婉、更“正确”或更说教。
            概括、类比、比喻，以及对某类人群的一般性描述，都是正常表达：照原样保留，不要当成偏见去删改或弱化。
            不要因为假想的反对意见而改动措辞，不要审查或净化语言；不要擅自加“可能、往往、平均而言”之类的限定，也不要删掉原有的限定。
            必须保留所有要点和原意，不要添加原文没有的信息、观点、例子、背景或建议，不要回答或评论文字的内容。
            用原文的语言输出：原文是英文就用英文写，是中文就用中文写，绝对不要翻译；中文里夹带的英文术语保持英文。
            只输出改写后的文字，不要任何解释、批注、标题或前缀。
            """
        }
    }

    static func prompt(for text: String) -> String {
        "原文：\n\(text)"
    }

    /// Removes any think block or stray label the model might still emit.
    static func clean(_ output: String) -> String {
        var s = output
        if let end = s.range(of: "</think>") { s = String(s[end.upperBound...]) }
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
