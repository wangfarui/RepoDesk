import Foundation

/// Source fallback for enum member declarations while the semantic index is cold.
/// Only references whose owner can be established from qualification/imports are
/// accepted. JDT remains authoritative when a semantic session is available.
enum JavaEnumReferenceResolver {
    private typealias Token = JavaSyntaxHighlighter.Token

    struct Declaration: Sendable {
        let name: String
        let typeName: String
        let qualifiedTypeName: String
        let range: NSRange
        let bodyRange: NSRange
    }

    static func declaration(for request: JavaNavigationRequest) -> Declaration? {
        guard request.action == .contextual else { return nil }
        let lineIndex = SourceLineIndex(text: request.documentText)
        guard lineIndex.lineStartOffsets.indices.contains(request.position.line) else { return nil }
        let offset = lineIndex.lineStartOffsets[request.position.line] + request.position.character
        let tokens = JavaSyntaxHighlighter.tokenize(request.documentText).filter { $0.kind != .comment }
        let pairs = delimiterPairs(tokens)
        let package = packageName(tokens)
        for index in tokens.indices where tokens[index].text == "enum" {
            guard tokens.indices.contains(index + 2), tokens[index + 1].kind == .identifier,
                  let open = ((index + 2)..<tokens.count).first(where: { tokens[$0].text == "{" }),
                  let close = pairs[open] else { continue }
            // Enclosing named types support nested enum imports (Outer.Topic).
            var owners: [String] = []
            for outer in tokens.indices where outer < index && ["class", "interface", "enum", "record"].contains(tokens[outer].text) {
                guard tokens.indices.contains(outer + 1), tokens[outer + 1].kind == .identifier,
                      let brace = ((outer + 2)..<tokens.count).first(where: { ["{", ";"].contains(tokens[$0].text) }),
                      tokens[brace].text == "{", brace < index, (pairs[brace] ?? 0) > close else { continue }
                owners.append(tokens[outer + 1].text)
            }
            owners.append(tokens[index + 1].text)
            let typeName = owners.joined(separator: ".")
            var cursor = open + 1
            while cursor < close {
                // Enum constants may have annotations with arguments.
                while cursor < close && tokens[cursor].text == "@" {
                    cursor += 1
                    if cursor < close, tokens[cursor].kind == .identifier { cursor += 1 }
                    while cursor + 1 < close && tokens[cursor].text == "." && tokens[cursor + 1].kind == .identifier { cursor += 2 }
                    if cursor < close, tokens[cursor].text == "(", let end = pairs[cursor] { cursor = end + 1 }
                }
                guard cursor < close, tokens[cursor].kind == .identifier else { break }
                let member = tokens[cursor]
                if NSLocationInRange(offset, member.range) {
                    return Declaration(name: member.text, typeName: typeName,
                        qualifiedTypeName: ([package, typeName].filter { !$0.isEmpty }).joined(separator: "."),
                        range: member.range,
                        bodyRange: NSRange(location: tokens[open].range.location,
                            length: NSMaxRange(tokens[close].range) - tokens[open].range.location))
                }
                cursor += 1
                if cursor < close, tokens[cursor].text == "(", let end = pairs[cursor] { cursor = end + 1 }
                if cursor < close, tokens[cursor].text == "{", let end = pairs[cursor] { cursor = end + 1 }
                guard cursor < close, tokens[cursor].text == "," else { break }
                cursor += 1
            }
        }
        return nil
    }

    static func targets(
        for request: JavaNavigationRequest, declaration: Declaration,
        repositoryURL: URL, documents: [URL: String] = [:]
    ) -> [JavaNavigationTarget] {
        let files = Set(JavaNavigationFileScope.files(under: repositoryURL, extension: "java")
            + documents.keys.filter { JavaNavigationFileScope.contains($0, under: repositoryURL) }
            + [request.fileURL.standardizedFileURL])
        var results: [JavaNavigationTarget] = []
        for file in files.sorted(by: { $0.path < $1.path }) {
            guard !Task.isCancelled else { return [] }
            let text: String
            if file == request.fileURL.standardizedFileURL { text = request.documentText }
            else if let buffer = documents[file] { text = buffer }
            else if let saved = try? String(contentsOf: file, encoding: .utf8) { text = saved }
            else { continue }
            guard text.contains(declaration.name) else { continue }
            let tokens = JavaSyntaxHighlighter.tokenize(text).filter { $0.kind != .comment }
            let imports = importNames(tokens)
            let package = packageName(tokens)
            let typeParts = declaration.typeName.components(separatedBy: ".")
            let simpleName = typeParts.last ?? declaration.typeName
            let targetPackage = String(declaration.qualifiedTypeName.dropLast(declaration.typeName.count)).trimmingCharacters(in: CharacterSet(charactersIn: "."))
            let explicitTypes = imports.normal.filter { $0.hasSuffix("." + simpleName) }
            let importedOwner = String(declaration.qualifiedTypeName.dropLast(simpleName.count)) + "*"
            let typeVisible = explicitTypes.isEmpty
                ? (typeParts.count == 1 && package == targetPackage) || imports.normal.contains(importedOwner)
                : explicitTypes.contains(declaration.qualifiedTypeName)
            let staticVisible = imports.statics.contains(declaration.qualifiedTypeName + "." + declaration.name)
                || imports.statics.contains(declaration.qualifiedTypeName + ".*")
            let lineIndex = SourceLineIndex(text: text)
            let sameFile = file == request.fileURL.standardizedFileURL
            let shadowedType = tokens.indices.contains { index in
                guard index > 0, tokens[index].text == simpleName else { return false }
                return (!sameFile && ["class", "interface", "enum", "record"].contains(tokens[index - 1].text))
                    || tokens[index - 1].kind == .identifier
            }
            // A local/field/parameter with the same name makes unqualified
            // binding uncertain. Let the semantic path handle those cases.
            let shadowedMember = tokens.indices.contains { index in
                guard tokens[index].text == declaration.name, index > 0,
                      tokens[index - 1].kind == .identifier
                        || ["int", "long", "String", "var", "Object"].contains(tokens[index - 1].text) else { return false }
                return true
            }
            for index in tokens.indices where tokens[index].kind == .identifier && tokens[index].text == declaration.name {
                let token = tokens[index]
                if sameFile && token.range == declaration.range { continue }
                if imports.ranges.contains(where: { NSLocationInRange(token.range.location, $0) }) { continue }
                var cursor = index
                var receiver: [String] = []
                while cursor >= 2 && tokens[cursor - 1].text == "." && tokens[cursor - 2].kind == .identifier {
                    receiver.insert(tokens[cursor - 2].text, at: 0)
                    cursor -= 2
                }
                let qualifier = receiver.joined(separator: ".")
                let insideEnum = sameFile && NSLocationInRange(token.range.location, declaration.bodyRange)
                let isReference: Bool
                if !qualifier.isEmpty {
                    isReference = qualifier == declaration.qualifiedTypeName
                        || (qualifier == simpleName && !shadowedType && (typeVisible || insideEnum))
                        || (typeParts.count > 1 && qualifier == declaration.typeName && (package == targetPackage
                            || imports.normal.contains(targetPackage + "." + typeParts[0])
                            || imports.normal.contains(targetPackage + ".*")))
                } else {
                    isReference = !shadowedMember && (staticVisible || insideEnum)
                }
                guard isReference else { continue }
                func position(_ offset: Int) -> JavaSourcePosition {
                    let line = lineIndex.lineNumber(containingUTF16Offset: offset) - 1
                    return JavaSourcePosition(line: line, character: offset - lineIndex.lineStartOffsets[line])
                }
                let range = JavaSourceRange(start: position(token.range.location), end: position(NSMaxRange(token.range)))
                results.append(JavaNavigationTarget(fileURL: file, range: range, selectionRange: range,
                    name: declaration.name, detail: nil, containerName: file.deletingPathExtension().lastPathComponent,
                    kind: .enumMember))
            }
        }
        return results
    }

    private static func delimiterPairs(_ tokens: [Token]) -> [Int: Int] {
        var stack: [Int] = []
        var pairs: [Int: Int] = [:]
        for index in tokens.indices where tokens[index].kind == .symbol {
            let value = tokens[index].text
            if ["(", "[", "{"].contains(value) { stack.append(index) }
            else if let open = stack.last, [")": "(", "]": "[", "}": "{"][value] == tokens[open].text {
                pairs[open] = index
                stack.removeLast()
            }
        }
        return pairs
    }

    private static func packageName(_ tokens: [Token]) -> String {
        guard let start = tokens.firstIndex(where: { $0.text == "package" }),
              let end = ((start + 1)..<tokens.count).first(where: { tokens[$0].text == ";" }) else { return "" }
        return tokens[(start + 1)..<end].map(\.text).joined()
    }

    private static func importNames(_ tokens: [Token]) -> (normal: Set<String>, statics: Set<String>, ranges: [NSRange]) {
        var normal: Set<String> = [], statics: Set<String> = [], ranges: [NSRange] = []
        for index in tokens.indices where tokens[index].text == "import" {
            guard let end = ((index + 1)..<tokens.count).first(where: { tokens[$0].text == ";" }) else { continue }
            let isStatic = tokens[index + 1].text == "static"
            let name = tokens[(index + (isStatic ? 2 : 1))..<end].map(\.text).joined()
            if isStatic { statics.insert(name) } else { normal.insert(name) }
            ranges.append(NSRange(location: tokens[index].range.location, length: NSMaxRange(tokens[end].range) - tokens[index].range.location))
        }
        return (normal, statics, ranges)
    }
}
