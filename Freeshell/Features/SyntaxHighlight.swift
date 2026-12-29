import SwiftUI
import UIKit

/// 轻量语法高亮（项9）：纯正则、iOS 14 兼容，不引入第三方编辑器。
///
/// 设计取舍：
/// - 只做“够看”的词法着色：注释 / 字符串 / 关键字 / 数字 / 类型 /
///   注解 / 配置键等。不是完整解析器，复杂嵌套（如字符串里含注释符）
///   靠“受保护区间”尽量避免误染，但不保证与 IDE 完全一致。
/// - 编辑器是 UITextView 包装：高亮只改 NSTextStorage 的属性，
///   不替换文本、不动选区，因此与 SFTP 编辑冲突检测（保存时比对
///   远端 size/mtime）完全共存，撤销栈也不被高亮打断。
/// - 大文件保护：超过 maxHighlightCharacters 时只用纯文本属性，
///   避免每次击键全量正则导致卡顿；上限与 UI 提示文案对应。

enum SyntaxLanguage: String {
    case swift, cFamily, javaKotlin, go, rust, javascript, php
    case python, ruby, shell, sql
    case json, yaml, toml, ini, xmlHTML, css, markdown, dockerfile, makefile
    case plain

    /// 工具栏展示名（语言专名不本地化）。
    var displayName: String {
        switch self {
        case .swift: return "Swift"
        case .cFamily: return "C / C++"
        case .javaKotlin: return "Java / Kotlin"
        case .go: return "Go"
        case .rust: return "Rust"
        case .javascript: return "JS / TS"
        case .php: return "PHP"
        case .python: return "Python"
        case .ruby: return "Ruby"
        case .shell: return "Shell"
        case .sql: return "SQL"
        case .json: return "JSON"
        case .yaml: return "YAML"
        case .toml: return "TOML"
        case .ini: return "INI / Conf"
        case .xmlHTML: return "HTML / XML"
        case .css: return "CSS"
        case .markdown: return "Markdown"
        case .dockerfile: return "Dockerfile"
        case .makefile: return "Makefile"
        case .plain: return "Text"
        }
    }

    static func detect(fileName: String) -> SyntaxLanguage {
        let lower = fileName.lowercased()
        if lower == "dockerfile" || lower.hasPrefix("dockerfile.") { return .dockerfile }
        if lower == "makefile" || lower == "gnumakefile" { return .makefile }
        if lower == ".gitignore" || lower == ".dockerignore" || lower == ".env"
            || lower.hasPrefix(".env.") { return .ini }
        switch (lower as NSString).pathExtension {
        case "swift": return .swift
        case "c", "h", "cpp", "cc", "cxx", "hpp", "m", "mm", "cs": return .cFamily
        case "java", "kt", "kts", "scala", "groovy": return .javaKotlin
        case "go": return .go
        case "rs": return .rust
        case "js", "jsx", "ts", "tsx", "mjs", "cjs", "vue": return .javascript
        case "php": return .php
        case "py", "pyw": return .python
        case "rb", "rake", "gemspec": return .ruby
        case "sh", "bash", "zsh", "fish": return .shell
        case "sql": return .sql
        case "json", "jsonc": return .json
        case "yml", "yaml": return .yaml
        case "toml": return .toml
        case "ini", "conf", "cfg", "properties", "env": return .ini
        case "html", "htm", "xml", "plist", "svg": return .xmlHTML
        case "css", "scss", "less": return .css
        case "md", "markdown": return .markdown
        default: return .plain
        }
    }
}

enum SyntaxHighlighter {
    /// 超过此字符数不再高亮（纯文本编辑），防大文件卡顿。
    static let maxHighlightCharacters = 200_000

    private struct Rule {
        let pattern: String
        let color: UIColor
        let options: NSRegularExpression.Options
        /// 允许覆盖受保护区间（如 JSON 键本身是字符串，但应按“键”着色）。
        let overridesProtected: Bool
        init(_ pattern: String, _ color: UIColor,
             _ options: NSRegularExpression.Options = [],
             overridesProtected: Bool = false) {
            self.pattern = pattern
            self.color = color
            self.options = options
            self.overridesProtected = overridesProtected
        }
    }

    // 动态色：深浅色模式自动适配（iOS 13+，部署目标 iOS 14 可用）。
    private static var keywordColor: UIColor { .systemPurple }
    private static var stringColor: UIColor { .systemRed }
    private static var commentColor: UIColor { .secondaryLabel }
    private static var numberColor: UIColor { .systemBlue }
    private static var typeColor: UIColor { .systemTeal }
    private static var accentColor: UIColor { .systemOrange }
    private static var keyColor: UIColor { .systemIndigo }

    private static var regexCache: [String: NSRegularExpression] = [:]
    private static let cacheLock = NSLock()

    private static func regex(_ pattern: String,
                              _ options: NSRegularExpression.Options) -> NSRegularExpression? {
        let key = "\(options.rawValue)|\(pattern)"
        cacheLock.lock()
        defer { cacheLock.unlock() }
        if let cached = regexCache[key] { return cached }
        let compiled = try? NSRegularExpression(pattern: pattern, options: options)
        if let compiled { regexCache[key] = compiled }
        return compiled
    }

    /// 对 storage 全量着色。只改属性，不改文本与选区。
    static func apply(to storage: NSTextStorage, language: SyntaxLanguage,
                      font: UIFont, enabled: Bool) {
        let text = storage.string
        let full = NSRange(location: 0, length: (text as NSString).length)
        storage.beginEditing()
        defer { storage.endEditing() }
        storage.setAttributes([.font: font, .foregroundColor: UIColor.label],
                              range: full)
        guard enabled, language != .plain,
              text.count <= maxHighlightCharacters, full.length > 0 else { return }

        // 1) 先找注释与字符串，记为受保护区间，后续规则不染其内部；
        //    最后再给它们上色（注释优先于字符串内的注释符等边界情况
        //    无法靠正则完全区分，这里以“先出现者胜”近似处理）。
        var protected: [NSRange] = []
        var deferred: [(NSRange, UIColor)] = []
        for rule in protectedRules(for: language) {
            guard let re = regex(rule.pattern, rule.options) else { continue }
            re.enumerateMatches(in: text, range: full) { match, _, _ in
                guard let range = match?.range, range.length > 0 else { return }
                if protected.contains(where: { NSIntersectionRange($0, range).length > 0 }) {
                    return
                }
                protected.append(range)
                deferred.append((range, rule.color))
            }
        }

        // 2) 普通规则：跳过受保护区间内的匹配（overridesProtected 除外，
        //    其区间记入 overridden，第 3 步不再被字符串色覆盖）。
        var overridden: [NSRange] = []
        for rule in rules(for: language) {
            guard let re = regex(rule.pattern, rule.options) else { continue }
            re.enumerateMatches(in: text, range: full) { match, _, _ in
                guard let match else { return }
                // 有捕获组时只染第 1 组（如 JSON/YAML 的键），否则染整段。
                let range = match.numberOfRanges > 1
                    && match.range(at: 1).location != NSNotFound
                    ? match.range(at: 1) : match.range
                guard range.length > 0,
                      rule.overridesProtected || !protected.contains(where: {
                          NSIntersectionRange($0, range).length > 0
                      }) else { return }
                storage.addAttribute(.foregroundColor, value: rule.color, range: range)
                if rule.overridesProtected { overridden.append(range) }
            }
        }

        // 3) 注释 / 字符串最后上色，覆盖任何误染。
        for (range, color) in deferred
        where !overridden.contains(where: {
            NSIntersectionRange($0, range).length > 0
        }) {
            storage.addAttribute(.foregroundColor, value: color, range: range)
        }
    }

    // MARK: - 规则表

    private static func protectedRules(for language: SyntaxLanguage) -> [Rule] {
        let dq = #""(?:\\.|[^"\\])*"#
        let sq = #"'(?:\\.|[^'\\])*"#
        let bt = #"`(?:\\.|[^`\\])*`"#
        let lineSlash = #"//[^\n]*"#
        let blockSlash = #"/\*[\s\S]*?\*/"#
        let hash = #"#[^\n]*"#
        switch language {
        case .python:
            return [Rule(#"\"\"\"[\s\S]*?\"\"\"|'\'\'[\s\S]*?'\'\'"#, stringColor),
                    Rule(dq, stringColor), Rule(sq, stringColor),
                    Rule(hash, commentColor)]
        case .shell, .yaml, .toml, .dockerfile, .makefile, .ruby:
            return [Rule(dq, stringColor), Rule(sq, stringColor),
                    Rule(hash, commentColor)]
        case .ini:
            return [Rule(dq, stringColor), Rule(sq, stringColor),
                    Rule(#"[#;][^\n]*"#, commentColor)]
        case .sql:
            return [Rule(sq, stringColor), Rule(#"--[^\n]*"#, commentColor),
                    Rule(blockSlash, commentColor)]
        case .xmlHTML, .markdown:
            return [Rule(#"<!--[\s\S]*?-->"#, commentColor),
                    Rule(dq, stringColor), Rule(sq, stringColor)]
        case .css:
            return [Rule(blockSlash, commentColor),
                    Rule(dq, stringColor), Rule(sq, stringColor)]
        case .json:
            return [Rule(dq, stringColor)]
        case .plain:
            return []
        default:
            // Swift/C/Java/Go/Rust/JS/PHP 等：// 与 /* */ 注释 + 三种引号。
            // PHP 另有 # 注释，误染属性/颜色值的风险低，一并支持。
            var result = [Rule(blockSlash, commentColor),
                          Rule(lineSlash, commentColor),
                          Rule(dq, stringColor), Rule(sq, stringColor),
                          Rule(bt, stringColor)]
            if language == .php { result.append(Rule(hash, commentColor)) }
            return result
        }
    }

    private static func keywordRule(_ words: String) -> Rule {
        Rule(#"\b(?:\#(words))\b"#, keywordColor)
    }

    private static var numberRule: Rule {
        Rule(#"\b0[xX][0-9a-fA-F_]+\b|\b\d[\d_]*(?:\.\d[\d_]*)?(?:[eE][+-]?\d+)?\b"#,
             numberColor)
    }

    private static var typeRule: Rule {
        Rule(#"\b[A-Z][A-Za-z0-9_]*\b"#, typeColor)
    }

    private static var callRule: Rule {
        Rule(#"\b([A-Za-z_][A-Za-z0-9_]*)(?=\s*\()"#, accentColor)
    }

    private static func rules(for language: SyntaxLanguage) -> [Rule] {
        switch language {
        case .swift:
            return [keywordRule("import|class|struct|enum|extension|protocol|func|var|let|if|else|guard|return|for|while|switch|case|default|break|continue|do|catch|throw|throws|rethrows|try|in|where|as|is|nil|true|false|self|Self|super|init|deinit|subscript|typealias|associatedtype|static|final|override|private|fileprivate|internal|public|open|weak|unowned|lazy|mutating|nonmutating|convenience|required|indirect|some|any|await|async|actor|defer|repeat|fallthrough|operator|precedencegroup|get|set|willSet|didSet|inout|indirect"),
                    Rule(#"@[A-Za-z_][A-Za-z0-9_]*"#, accentColor),
                    typeRule, callRule, numberRule]
        case .cFamily:
            return [Rule(#"^\s*#\s*\w+"#, accentColor, [.anchorsMatchLines]),
                    keywordRule("include|define|ifdef|ifndef|endif|if|else|elif|for|while|do|switch|case|default|break|continue|return|struct|union|enum|typedef|static|const|volatile|extern|inline|void|int|char|short|long|float|double|unsigned|signed|bool|true|false|nullptr|NULL|class|public|private|protected|virtual|template|typename|namespace|using|new|delete|this|sizeof|auto|register|goto|constexpr|noexcept|override|final|friend|operator|try|catch|throw|interface|implementation|protocol|property|synthesize|nonatomic|strong|weak|assign|copy|readonly|readwrite"),
                    typeRule, callRule, numberRule]
        case .javaKotlin:
            return [keywordRule("package|import|class|interface|object|enum|fun|val|var|if|else|when|for|while|do|return|break|continue|try|catch|finally|throw|throws|new|this|super|null|true|false|public|private|protected|internal|static|final|abstract|override|open|suspend|data|sealed|companion|init|constructor|extends|implements|instanceof|void|int|long|double|float|boolean|char|byte|short|synchronized|volatile|transient|native|is|as|in|out|by|lazy|lateinit|vararg|reified|inline|noinline|crossinline"),
                    Rule(#"@[A-Za-z_][A-Za-z0-9_]*"#, accentColor),
                    typeRule, callRule, numberRule]
        case .go:
            return [keywordRule("package|import|func|var|const|type|struct|interface|map|chan|go|defer|return|if|else|for|range|switch|case|default|select|break|continue|goto|fallthrough|nil|true|false|iota|string|int|int8|int16|int32|int64|uint|uint8|uint16|uint32|uint64|float32|float64|bool|byte|rune|error|append|cap|close|copy|delete|len|make|new|panic|recover|print|println"),
                    typeRule, callRule, numberRule]
        case .rust:
            return [keywordRule("fn|let|mut|const|static|struct|enum|impl|trait|for|in|if|else|match|loop|while|return|break|continue|pub|mod|use|crate|self|Self|super|where|type|ref|move|dyn|async|await|unsafe|extern|as|true|false|Some|None|Ok|Err|i8|i16|i32|i64|i128|isize|u8|u16|u32|u64|u128|usize|f32|f64|bool|char|str|String|Vec|Option|Result|Box"),
                    Rule(#"#!?\[[^\]]*\]"#, accentColor),
                    Rule(#"\b[A-Za-z_][A-Za-z0-9_]*!"#, accentColor),
                    typeRule, callRule, numberRule]
        case .javascript:
            return [keywordRule("import|export|from|default|const|let|var|function|class|extends|if|else|for|while|do|switch|case|break|continue|return|new|delete|typeof|instanceof|in|of|try|catch|finally|throw|async|await|yield|this|super|null|undefined|true|false|void|interface|type|enum|implements|public|private|protected|readonly|abstract|static|get|set|declare|namespace|keyof|infer|is|as|satisfies"),
                    typeRule, callRule, numberRule]
        case .php:
            return [Rule(#"<\?php|\?>"#, accentColor),
                    Rule(#"\$[A-Za-z_][A-Za-z0-9_]*"#, accentColor),
                    keywordRule("function|class|interface|trait|extends|implements|public|private|protected|static|final|abstract|const|var|if|elseif|else|foreach|for|while|do|switch|case|default|break|continue|return|new|echo|print|try|catch|finally|throw|use|namespace|as|global|require|require_once|include|include_once|true|false|null|array|list|fn|match|enum|readonly"),
                    typeRule, callRule, numberRule]
        case .python:
            return [keywordRule("import|from|class|def|return|if|elif|else|for|while|try|except|finally|with|as|pass|break|continue|lambda|yield|raise|global|nonlocal|assert|del|in|is|not|and|or|None|True|False|async|await|print|len|range|str|int|float|bool|list|dict|set|tuple|self|cls"),
                    Rule(#"@[A-Za-z_][A-Za-z0-9_.]*"#, accentColor),
                    typeRule, callRule, numberRule]
        case .ruby:
            return [keywordRule("require|require_relative|class|module|def|end|if|elsif|else|unless|case|when|while|until|for|in|do|begin|rescue|ensure|raise|return|yield|self|nil|true|false|attr_accessor|attr_reader|attr_writer|include|extend|private|protected|public|lambda|proc|puts|print|new"),
                    Rule(#"[:@][A-Za-z_][A-Za-z0-9_]*"#, accentColor),
                    typeRule, callRule, numberRule]
        case .shell:
            return [keywordRule("if|then|else|elif|fi|for|while|until|do|done|case|esac|function|return|exit|break|continue|local|export|readonly|declare|typeset|shift|set|unset|source|alias|unalias|echo|printf|read|test|eval|exec|trap|in"),
                    Rule(#"\$\{[^}]*\}|\$[A-Za-z_][A-Za-z0-9_]*|\$[@*#?$!0-9-]"#,
                         accentColor),
                    callRule, numberRule]
        case .sql:
            return [Rule(#"\b(?:SELECT|FROM|WHERE|INSERT|INTO|VALUES|UPDATE|SET|DELETE|CREATE|TABLE|INDEX|VIEW|DROP|ALTER|ADD|COLUMN|PRIMARY|KEY|FOREIGN|REFERENCES|JOIN|LEFT|RIGHT|INNER|OUTER|FULL|ON|GROUP|BY|ORDER|HAVING|LIMIT|OFFSET|UNION|ALL|DISTINCT|AS|AND|OR|NOT|NULL|IS|IN|LIKE|BETWEEN|EXISTS|CASE|WHEN|THEN|ELSE|END|BEGIN|COMMIT|ROLLBACK|TRANSACTION|GRANT|REVOKE|VARCHAR|TEXT|INTEGER|INT|BIGINT|BOOLEAN|TIMESTAMP|DATE|DEFAULT|UNIQUE|CHECK|CONSTRAINT)\b"#,
                         keywordColor, [.caseInsensitive]),
                    callRule, numberRule]
        case .json:
            return [Rule(#"("(?:\\.|[^"\\])*")\s*:"#, keyColor,
                         overridesProtected: true),
                    keywordRule("true|false|null"), numberRule]
        case .yaml:
            return [Rule(#"^\s*-?\s*([A-Za-z0-9_.\-]+)\s*:"#, keyColor,
                         [.anchorsMatchLines]),
                    keywordRule("true|false|null|yes|no|on|off"), numberRule]
        case .toml:
            return [Rule(#"^\s*\[([^\]]+)\]"#, typeColor, [.anchorsMatchLines]),
                    Rule(#"^\s*([A-Za-z0-9_.\-]+)\s*="#, keyColor,
                         [.anchorsMatchLines]),
                    keywordRule("true|false"), numberRule]
        case .ini:
            return [Rule(#"^\s*\[([^\]]+)\]"#, typeColor, [.anchorsMatchLines]),
                    Rule(#"^\s*([A-Za-z0-9_.\-]+)\s*[=:]"#, keyColor,
                         [.anchorsMatchLines]),
                    numberRule]
        case .xmlHTML:
            return [Rule(#"</?[A-Za-z][A-Za-z0-9\-]*"#, keywordColor),
                    Rule(#"\b([A-Za-z\-]+)="#, keyColor),
                    Rule(#"&[A-Za-z]+;|&#[0-9]+;"#, accentColor)]
        case .css:
            return [Rule(#"^\s*([a-z\-]+)\s*:"#, keyColor, [.anchorsMatchLines]),
                    Rule(#"[.#][A-Za-z_][A-Za-z0-9_\-]*"#, typeColor),
                    Rule(#"@[A-Za-z\-]+"#, accentColor),
                    Rule(#"#[0-9a-fA-F]{3,8}\b"#, numberColor),
                    numberRule]
        case .markdown:
            return [Rule(#"^#{1,6}\s.*$"#, keywordColor, [.anchorsMatchLines]),
                    Rule(#"\*\*[^*]+\*\*|__[^_]+__"#, accentColor),
                    Rule(#"`[^`]+`"#, stringColor),
                    Rule(#"^\s*[-*+]\s"#, accentColor, [.anchorsMatchLines]),
                    Rule(#"\[([^\]]+)\]\([^)]*\)"#, keyColor)]
        case .dockerfile:
            return [Rule(#"^\s*(FROM|RUN|CMD|LABEL|MAINTAINER|EXPOSE|ENV|ADD|COPY|ENTRYPOINT|VOLUME|USER|WORKDIR|ARG|ONBUILD|STOPSIGNAL|HEALTHCHECK|SHELL)\b"#,
                         keywordColor, [.anchorsMatchLines, .caseInsensitive]),
                    Rule(#"\$\{[^}]*\}|\$[A-Za-z_][A-Za-z0-9_]*"#, accentColor),
                    numberRule]
        case .makefile:
            return [Rule(#"^([A-Za-z0-9_.\-/]+)\s*:(?!=)"#, keyColor,
                         [.anchorsMatchLines]),
                    Rule(#"\$\([^)]*\)|\$\{[^}]*\}"#, accentColor),
                    keywordRule("ifeq|ifneq|ifdef|ifndef|else|endif|include|export|define|endef"),
                    numberRule]
        case .plain:
            return []
        }
    }
}

/// 带高亮的文本编辑 / 只读预览视图（iOS 14）。
struct SyntaxHighlightTextView: UIViewRepresentable {
    @Binding var text: String
    var language: SyntaxLanguage
    var isEditable: Bool = true
    var highlightEnabled: Bool = true
    /// 打开时定位到的行号（1 起，远程 grep 结果点开用）；nil 不定位。
    var focusLine: Int? = nil

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> UITextView {
        let view = UITextView()
        view.delegate = context.coordinator
        view.isEditable = isEditable
        view.isSelectable = true
        view.font = Coordinator.font
        view.backgroundColor = .systemBackground
        view.textColor = .label
        view.autocapitalizationType = .none
        view.autocorrectionType = .no
        view.smartQuotesType = .no
        view.smartDashesType = .no
        view.smartInsertDeleteType = .no
        view.spellCheckingType = .no
        view.keyboardType = .asciiCapable
        view.textContainerInset = UIEdgeInsets(top: 8, left: 8, bottom: 8, right: 8)
        view.alwaysBounceVertical = true
        view.text = text
        context.coordinator.applyHighlight(to: view)
        if let focusLine {
            context.coordinator.focus(line: focusLine, in: view)
        }
        return view
    }

    func updateUIView(_ view: UITextView, context: Context) {
        context.coordinator.parent = self
        if view.isEditable != isEditable { view.isEditable = isEditable }
        if view.text != text {
            let selection = view.selectedRange
            view.text = text
            let length = (text as NSString).length
            view.selectedRange = NSRange(
                location: min(selection.location, length),
                length: min(selection.length,
                            max(0, length - min(selection.location, length))))
            context.coordinator.applyHighlight(to: view)
        } else if context.coordinator.lastLanguage != language
                    || context.coordinator.lastHighlightEnabled != highlightEnabled {
            context.coordinator.applyHighlight(to: view)
        }
    }

    final class Coordinator: NSObject, UITextViewDelegate {
        var parent: SyntaxHighlightTextView
        var lastLanguage: SyntaxLanguage?
        var lastHighlightEnabled: Bool?
        private var pendingHighlight: DispatchWorkItem?

        static var font: UIFont {
            UIFont.monospacedSystemFont(ofSize: 14, weight: .regular)
        }

        init(_ parent: SyntaxHighlightTextView) { self.parent = parent }

        func textViewDidChange(_ textView: UITextView) {
            parent.text = textView.text ?? ""
            // 防抖：连续击键时合并高亮，避免每字全量正则。
            pendingHighlight?.cancel()
            let work = DispatchWorkItem { [weak self, weak textView] in
                guard let self, let textView else { return }
                self.applyHighlight(to: textView)
            }
            pendingHighlight = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15, execute: work)
        }

        func applyHighlight(to view: UITextView) {
            lastLanguage = parent.language
            lastHighlightEnabled = parent.highlightEnabled
            let selection = view.selectedRange
            SyntaxHighlighter.apply(to: view.textStorage,
                                    language: parent.language,
                                    font: Self.font,
                                    enabled: parent.highlightEnabled)
            // 属性修改理论上不动选区，仍恢复一次兜底。
            let length = (view.text as NSString).length
            if selection.location <= length {
                view.selectedRange = NSRange(
                    location: selection.location,
                    length: min(selection.length, length - selection.location))
            }
        }

        /// 定位到指定行：选中整行并滚动可见（布局完成后执行）。
        func focus(line: Int, in view: UITextView) {
            DispatchQueue.main.async { [weak view] in
                guard let view else { return }
                let nsText = view.text as NSString
                var location = 0
                var current = 1
                while current < line, location < nsText.length {
                    let newline = nsText.range(
                        of: "\n", range: NSRange(location: location,
                                                 length: nsText.length - location))
                    if newline.location == NSNotFound { break }
                    location = newline.location + 1
                    current += 1
                }
                let lineEnd = nsText.range(
                    of: "\n", range: NSRange(location: location,
                                             length: nsText.length - location))
                let end = lineEnd.location == NSNotFound ? nsText.length : lineEnd.location
                let range = NSRange(location: location, length: max(0, end - location))
                view.selectedRange = range
                view.scrollRangeToVisible(range)
                if view.isEditable { view.becomeFirstResponder() }
            }
        }
    }
}
