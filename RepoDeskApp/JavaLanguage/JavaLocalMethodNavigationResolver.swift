import Foundation

/// Document parsing for local calls and explicit field receivers.
/// JDT remains authoritative for inheritance and complex Java type inference.
enum JavaLocalMethodNavigationResolver {
    private typealias Token = JavaSyntaxHighlighter.Token

    private struct Parameter {
        let name: String
        let type: String
        let isVarargs: Bool
    }

    private struct Method {
        let name: Int
        let close: Int
        let owner: Int
        let parameters: [Parameter]
        let body: Range<Int>?
    }

    /// Only fields with an explicit, unshadowed type qualify for source-first
    /// cross-file navigation. Parameters, inferred types and chains need JDT.
    static func receiverCall(for request: JavaNavigationRequest) -> (typeName: String, methodName: String, argumentCount: Int)? {
        guard request.action == .contextual || request.action == .declaration else { return nil }
        let index = SourceLineIndex(text: request.documentText)
        guard index.lineStartOffsets.indices.contains(request.position.line) else { return nil }
        let offset = index.lineStartOffsets[request.position.line] + request.position.character
        let tokens = JavaSyntaxHighlighter.tokenize(request.documentText).filter { $0.kind != .comment }
        guard let call = tokens.firstIndex(where: { NSLocationInRange(offset, $0.range) }),
              call >= 2, call + 1 < tokens.count, tokens[call].kind == .identifier,
              tokens[call - 1].text == ".", tokens[call - 2].kind == .identifier,
              tokens[call + 1].text == "(" else { return nil }
        let receiver = call - 2
        let explicitThis = receiver >= 2 && tokens[receiver - 1].text == "." && tokens[receiver - 2].text == "this"
            && (receiver < 3 || tokens[receiver - 3].text != ".")
        guard receiver == 0 || tokens[receiver - 1].text != "." || explicitThis else { return nil }
        let structure = Structure(tokens: tokens)
        guard let owner = structure.owners[call], structure.typeNames[owner] != nil,
              structure.owners[owner] == nil, !structure.inheritedOwners.contains(owner),
              let close = structure.pairs[call + 1],
              let arguments = split((call + 2)..<close, tokens: tokens, structure: structure, isParameters: false) else { return nil }
        let fields = Set(JavaSyntaxHighlighter.highlights(in: request.documentText)
            .filter { $0.style == .fieldDeclaration }.map(\.range.location))
        let declarations = tokens.indices.filter {
            tokens[$0].text == tokens[receiver].text && fields.contains(tokens[$0].range.location)
                && structure.owners[$0] == owner
        }
        guard declarations.count == 1, let field = declarations.first,
              let type = variableType(at: field, tokens: tokens),
              !type.contains("["), !structure.typeNames.values.contains(type) else { return nil }
        if !explicitThis {
            // Conservatively decline any other bare use of this name. In
            // particular this catches parameters, locals and lambda bindings.
            guard tokens.indices.allSatisfy({ i in
                tokens[i].text != tokens[receiver].text || i == field
                    || (i + 1 < tokens.count && tokens[i + 1].text == ".")
            }) else { return nil }
        }
        // A type parameter may shadow an imported type of the same name.
        guard !tokens.indices.contains(where: { i in
            tokens[i].text == type && i > 0 && ["<", ","].contains(tokens[i - 1].text)
        }) else { return nil }
        return (type, tokens[call].text, arguments.count)
    }

    static func uniqueReceiverTarget(
        named name: String, argumentCount: Int, in text: String, fileURL: URL, typeName: String
    ) -> JavaNavigationTarget? {
        let targets = declarations(named: name, in: text, fileURL: fileURL, typeName: typeName)
        guard targets.count == 1, let target = targets.first else { return nil }
        let tokens = JavaSyntaxHighlighter.tokenize(text).filter { $0.kind != .comment }
        let structure = Structure(tokens: tokens)
        let index = SourceLineIndex(text: text)
        let offset = index.lineStartOffsets[target.range.start.line] + target.range.start.character
        guard let method = tokens.firstIndex(where: { $0.range.location == offset }),
              let owner = structure.owners[method], structure.owners[owner] == nil,
              !structure.inheritedOwners.contains(owner),
              let close = structure.pairs[method + 1],
              let parts = split((method + 2)..<close, tokens: tokens, structure: structure, isParameters: true) else { return nil }
        let parameters = parts.compactMap { parameter($0, tokens: tokens, structure: structure) }
        guard parameters.count == parts.count,
              parameters.last?.isVarargs == true ? argumentCount >= parameters.count - 1 : argumentCount == parameters.count else { return nil }
        return target
    }

    static func declarations(named name: String, in text: String, fileURL: URL, typeName: String) -> [JavaNavigationTarget] {
        let tokens = JavaSyntaxHighlighter.tokenize(text).filter { $0.kind != .comment }
        let structure = Structure(tokens: tokens)
        let declarations = Set(JavaSyntaxHighlighter.highlights(in: text)
            .filter { $0.style == .methodDeclaration }.map(\.range.location))
        let request = JavaNavigationRequest(action: .declaration, fileURL: fileURL,
                                            position: JavaSourcePosition(line: 0, character: 0), documentText: text)
        return tokens.indices.compactMap { index in
            guard tokens[index].text == name, declarations.contains(tokens[index].range.location),
                  let owner = structure.owners[index], structure.typeNames[owner] == typeName,
                  let close = structure.pairs[index + 1] else { return nil }
            return target(name: index, close: close, owner: owner, request: request, tokens: tokens, structure: structure)
        }
    }

    static func targets(for request: JavaNavigationRequest) -> [JavaNavigationTarget] {
        guard request.action == .contextual || request.action == .declaration else { return [] }
        let text = request.documentText
        let lineIndex = SourceLineIndex(text: text)
        guard lineIndex.lineStartOffsets.indices.contains(request.position.line) else { return [] }
        let offset = lineIndex.lineStartOffsets[request.position.line] + request.position.character
        let tokens = JavaSyntaxHighlighter.tokenize(text).filter { $0.kind != .comment }
        guard let call = tokens.firstIndex(where: { NSLocationInRange(offset, $0.range) }),
              tokens[call].kind == .identifier,
              tokens.indices.contains(call + 1), tokens[call + 1].text == "(" else { return [] }
        let structure = Structure(tokens: tokens)
        guard let owner = structure.owners[call], structure.typeNames[owner] != nil else { return [] }
        // Bare calls and this.method() belong to the current type. Other receivers,
        // constructors, method references and qualified Outer.this need JDT.
        if call > 0, tokens[call - 1].text == "." {
            guard call >= 2, tokens[call - 2].text == "this",
                  call < 3 || tokens[call - 3].text != "." else { return [] }
        } else if call > 0, ["new", ":", "@"].contains(tokens[call - 1].text) {
            return []
        }
        let spans = JavaSyntaxHighlighter.highlights(in: text)
        let declarationOffsets = Set(spans.filter { $0.style == .methodDeclaration }.map(\.range.location))
        if declarationOffsets.contains(tokens[call].range.location) {
            // Command+click on a declaration finds callers; Command+B stays here.
            guard request.action == .declaration else { return [] }
            return [target(name: call, close: structure.pairs[call + 1] ?? call,
                           owner: owner, request: request, tokens: tokens, structure: structure)]
        }
        guard spans.contains(where: { $0.style == .methodCall && $0.range == tokens[call].range }),
              let callClose = structure.pairs[call + 1] else { return [] }
        let methods: [Method] = tokens.indices.compactMap { index in
            guard declarationOffsets.contains(tokens[index].range.location),
                  structure.owners[index] == owner,
                  tokens.indices.contains(index + 1),
                  let close = structure.pairs[index + 1],
                  let parts = split((index + 2)..<close, tokens: tokens, structure: structure, isParameters: true) else { return nil }
            let parameters = parts.compactMap { parameter($0, tokens: tokens, structure: structure) }
            guard parameters.count == parts.count else { return nil }
            var end = close + 1
            while end < tokens.count, !["{", ";"].contains(tokens[end].text) { end += 1 }
            let body = end < tokens.count && tokens[end].text == "{"
                ? structure.pairs[end].map { end..<$0 } : nil
            return Method(name: index, close: close, owner: owner, parameters: parameters, body: body)
        }
        let named = methods.filter { tokens[$0.name].text == tokens[call].text }
        guard !named.isEmpty else { return [] }
        let arguments = split((call + 2)..<callClose, tokens: tokens, structure: structure, isParameters: false)
        var candidates = named
        var hasExactSignature = false
        if let arguments {
            candidates = named.filter {
                $0.parameters.last?.isVarargs == true
                    ? arguments.count >= $0.parameters.count - 1
                    : arguments.count == $0.parameters.count
            }
            let types = arguments.map {
                argumentType($0, call: call, methods: methods, tokens: tokens, structure: structure, spans: spans)
            }
            // Select only an exact fixed-arity signature. Widening, boxing,
            // inheritance, generics and unknown expressions keep their candidates.
            if types.allSatisfy({ $0 != nil }) {
                let exact = candidates.filter { method in
                    !method.parameters.contains(where: \.isVarargs)
                        && zip(method.parameters, types).allSatisfy { $0.type == $1 }
                }
                if exact.count == 1 {
                    candidates = exact
                    hasExactSignature = true
                }
            }
        }
        // A superclass/interface may contribute an overload absent from this
        // document. Without an exact local binding, defer that lookup to JDT.
        if structure.inheritedOwners.contains(owner), !hasExactSignature { return [] }
        return candidates.map {
            target(name: $0.name, close: $0.close, owner: $0.owner,
                   request: request, tokens: tokens, structure: structure)
        }
    }

    private static func target(
        name: Int, close: Int, owner: Int, request: JavaNavigationRequest,
        tokens: [Token], structure: Structure
    ) -> JavaNavigationTarget {
        let index = SourceLineIndex(text: request.documentText)
        func position(_ offset: Int) -> JavaSourcePosition {
            let line = index.lineNumber(containingUTF16Offset: offset) - 1
            return JavaSourcePosition(line: line, character: offset - index.lineStartOffsets[line])
        }
        let nameRange = tokens[name].range
        let range = JavaSourceRange(start: position(nameRange.location), end: position(NSMaxRange(nameRange)))
        let signature = (request.documentText as NSString).substring(with: NSRange(
            location: NSMaxRange(nameRange), length: NSMaxRange(tokens[close].range) - NSMaxRange(nameRange)
        )).components(separatedBy: .whitespacesAndNewlines).filter { !$0.isEmpty }.joined(separator: " ")
        return JavaNavigationTarget(fileURL: request.fileURL.standardizedFileURL,
                                    range: range, selectionRange: range, name: tokens[name].text,
                                    detail: signature, containerName: structure.typeNames[owner], kind: .method)
    }

    private struct Structure {
        var pairs: [Int: Int] = [:]
        var scopes: [Int?]
        var owners: [Int?]
        var parents: [Int: Int] = [:]
        var typeNames: [Int: String] = [:]
        var inheritedOwners: Set<Int> = []

        init(tokens: [Token]) {
            scopes = Array(repeating: nil, count: tokens.count)
            owners = scopes
            var delimiters: [Int] = []
            var braces: [Int] = []
            var types: [Int] = []
            var boundary = 0
            for i in tokens.indices {
                scopes[i] = braces.last
                owners[i] = types.last
                let value = tokens[i].text
                guard tokens[i].kind != .string else { continue }
                if ["(", "[", "{"].contains(value) {
                    delimiters.append(i)
                } else if let open = delimiters.last,
                          [")": "(", "]": "[", "}": "{"][value] == tokens[open].text {
                    pairs[open] = i
                    delimiters.removeLast()
                }
                if value == "{" {
                    if let parent = braces.last { parents[i] = parent }
                    braces.append(i)
                    let header = boundary..<i
                    if let keyword = header.last(where: { ["class", "interface", "enum", "record"].contains(tokens[$0].text) }),
                       keyword + 1 < i, tokens[keyword + 1].kind == .identifier,
                       keyword == 0 || tokens[keyword - 1].text != "." {
                        typeNames[i] = tokens[keyword + 1].text
                        if ((keyword + 2)..<i).contains(where: { ["extends", "implements"].contains(tokens[$0].text) }) {
                            inheritedOwners.insert(i)
                        }
                        types.append(i)
                    } else if header.contains(where: { tokens[$0].text == "new" }), i > 0, tokens[i - 1].text == ")" {
                        // Anonymous classes form a type boundary but have no safe
                        // local type name; do not resolve their calls on the outer type.
                        types.append(i)
                    }
                    boundary = i + 1
                } else if value == "}" {
                    if let current = braces.last, types.last == current { types.removeLast() }
                    if !braces.isEmpty { braces.removeLast() }
                    boundary = i + 1
                } else if value == ";" {
                    boundary = i + 1
                }
            }
        }

        func isVisible(scope: Int?, at index: Int) -> Bool {
            guard let scope else { return false }
            var current = scopes[index]
            while let value = current {
                if value == scope { return true }
                current = parents[value]
            }
            return false
        }
    }

    private static func split(
        _ range: Range<Int>, tokens: [Token], structure: Structure, isParameters: Bool
    ) -> [Range<Int>]? {
        guard !range.isEmpty else { return [] }
        var parts: [Range<Int>] = []
        var start = range.lowerBound
        var cursor = start
        var angles = 0
        while cursor < range.upperBound {
            let token = tokens[cursor]
            if let close = structure.pairs[cursor], close < range.upperBound {
                cursor = close + 1
                continue
            }
            if token.kind != .string {
                if ["<", ">"].contains(token.text) {
                    // Angle brackets in expressions can also mean comparisons.
                    // Do not invent an argument count when the grammar is unclear.
                    guard isParameters else { return nil }
                    angles += token.text == "<" ? 1 : -1
                } else if token.text == ",", angles == 0 {
                    guard start < cursor else { return nil }
                    parts.append(start..<cursor)
                    start = cursor + 1
                }
            }
            cursor += 1
        }
        guard angles == 0, start < range.upperBound else { return nil }
        parts.append(start..<range.upperBound)
        return parts
    }

    private static func parameter(_ range: Range<Int>, tokens: [Token], structure: Structure) -> Parameter? {
        var indices: [Int] = []
        var cursor = range.lowerBound
        while cursor < range.upperBound {
            if tokens[cursor].text == "@" {
                cursor += 1
                while cursor < range.upperBound, tokens[cursor].kind == .identifier || tokens[cursor].text == "." {
                    let wasDot = tokens[cursor].text == "."
                    cursor += 1
                    if !wasDot, cursor >= range.upperBound || tokens[cursor].text != "." { break }
                }
                if cursor < range.upperBound, let close = structure.pairs[cursor] { cursor = close + 1 }
            } else {
                if tokens[cursor].text != "final" { indices.append(cursor) }
                cursor += 1
            }
        }
        guard let name = indices.last(where: { tokens[$0].kind == .identifier }),
              let first = indices.first, first < name else { return nil }
        let type = indices.filter { $0 < name }.map { tokens[$0].text }.joined()
        let suffix = indices.filter { $0 > name }.map { tokens[$0].text }.joined()
        return Parameter(name: tokens[name].text, type: type + suffix, isVarargs: type.hasSuffix("..."))
    }

    private static func argumentType(
        _ range: Range<Int>, call: Int, methods: [Method], tokens: [Token],
        structure: Structure, spans: [JavaSyntaxHighlightSpan]
    ) -> String? {
        guard range.count == 1 else { return nil }
        let token = tokens[range.lowerBound]
        if token.kind == .string { return token.text.hasPrefix("'") ? "char" : "String" }
        if ["true", "false"].contains(token.text) { return "boolean" }
        if token.kind == .number {
            let value = token.text
            if value.range(of: #"^(?:0[xX][0-9a-fA-F_]+|0[bB][01_]+|[0-9_]+)[lL]?$"#, options: .regularExpression) != nil {
                return value.lowercased().hasSuffix("l") ? "long" : "int"
            }
            if value.range(of: #"^[0-9_]+(?:\.[0-9_]*)?(?:[eE][0-9_]+)?[fFdD]?$"#, options: .regularExpression) != nil {
                return value.lowercased().hasSuffix("f") ? "float" : "double"
            }
            return nil
        }
        guard token.kind == .identifier,
              let method = methods.first(where: { $0.body?.contains(call) == true && $0.owner == structure.owners[call] }) else { return nil }
        if let body = method.body {
            for i in (body.lowerBound..<call).reversed()
                where tokens[i].text == token.text && structure.isVisible(scope: structure.scopes[i], at: call) {
                if let type = variableType(at: i, tokens: tokens, requiresStatementBoundary: true) { return type }
            }
        }
        if let parameter = method.parameters.first(where: { $0.name == token.text }) { return parameter.type }
        let fields = Set(spans.filter { $0.style == .fieldDeclaration }.map(\.range.location))
        for i in tokens.indices where tokens[i].text == token.text
            && fields.contains(tokens[i].range.location) && structure.owners[i] == method.owner {
            if let type = variableType(at: i, tokens: tokens) { return type }
        }
        return nil
    }

    private static func variableType(at index: Int, tokens: [Token], requiresStatementBoundary: Bool = false) -> String? {
        guard index > 0, index + 1 < tokens.count,
              ["=", ";", ",", ")"].contains(tokens[index + 1].text) else { return nil }
        var start = index - 1
        while start > 0, ["[", "]"].contains(tokens[start].text) { start -= 1 }
        guard tokens[start].kind == .identifier
                || ["byte", "short", "int", "long", "float", "double", "char", "boolean"].contains(tokens[start].text) else { return nil }
        while start >= 2, tokens[start - 1].text == ".", tokens[start - 2].kind == .identifier { start -= 2 }
        if requiresStatementBoundary {
            let boundary = start > 0 && tokens[start - 1].text == "final" ? start - 1 : start
            guard boundary > 0, ["{", "}", ";"].contains(tokens[boundary - 1].text) else { return nil }
        }
        return tokens[start..<index].map(\.text).joined()
    }
}
