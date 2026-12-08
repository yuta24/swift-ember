import Foundation
import SwiftParser
import SwiftSyntax

/// The concrete edit that would make a refused SwiftUI `body` reloadable.
///
/// The refusal reason already names the two opt-ins. This turns that sentence
/// into the lines to add, against the file as it is now, so the developer does
/// not have to work out where `@ObserveEmber` goes or which expression is the
/// outermost one. It is advice only: nothing here is applied, and following it
/// changes the View's layout, so the result is still a rebuild --- after which
/// every later body edit reloads.
///
/// It never widens what the classifier accepts. Where the edit cannot be
/// written as plain line insertions with confidence (an explicit `get`, a body
/// on the same line as its braces, a type declared in another file), the
/// remaining step is described in words instead of guessed.
public enum SwiftUIOptInSuggestion {
    /// Identities whose edit was refused for a reason the SwiftUI opt-in fixes.
    ///
    /// Mirrors the fingerprint comparison in `ChangeClassifier`: an unchanged
    /// unannotated body is not what the developer is asking about.
    public static func refusedBodies(before: FileIndex, after: FileIndex) -> [String] {
        let reasons: Set<String> = [
            DeclarationIndexer.swiftUIBodyReason,
            DeclarationIndexer.swiftUIObserverReason,
            DeclarationIndexer.swiftUIImportReason,
        ]
        return after.unsupported.values.filter { declaration in
            guard reasons.contains(declaration.reason) else { return false }
            guard let old = before.unsupported[declaration.identity] else {
                // Added, or changed kind. Either way the opt-in is the remedy
                // only for an existing body the developer edited.
                return false
            }
            return old.fingerprint != declaration.fingerprint
        }.map(\.identity).sorted()
    }

    /// A unified diff, preceded by a one-line explanation, or nil if
    /// `identities` names no `body` this file declares.
    public static func make(source: String, path: String, identities: [String]) -> String? {
        guard !identities.isEmpty else { return nil }
        let file = Parser.parse(source: source)
        let converter = SourceLocationConverter(fileName: path, tree: file)
        let lines = splitLines(source)
        let finder = Finder(converter: converter)
        finder.walk(file)

        var insertions: [Int: [String]] = [:]
        var notes: [String] = []
        var touched = false

        func insert(_ text: [String], after line: Int) {
            insertions[line, default: []].append(contentsOf: text)
        }

        if !finder.importsEmberSwiftUI {
            insert(["import EmberSwiftUI"], after: finder.lastImportLine ?? 0)
        }

        for identity in identities {
            guard let body = finder.bodies[identity] else { continue }
            touched = true

            if !finder.observedContexts.contains(body.context) {
                if let type = finder.types[body.context], type.braceEndsLine {
                    let indent = body.inType
                        ? indentation(of: lines, line: body.line)
                        : indentation(of: lines, line: type.line) + "    "
                    insert(["\(indent)@ObserveEmber private var ember"], after: type.braceLine)
                } else if finder.types[body.context] != nil {
                    // Inserting after the brace's line would land past a
                    // closing brace on that same line, outside the type.
                    notes.append("""
                        add `@ObserveEmber private var ember` inside \
                        \(body.context), after its opening brace; put the \
                        declaration's members on their own lines first
                        """)
                } else {
                    notes.append("""
                        add `@ObserveEmber private var ember` to the declaration of \
                        \(body.context); it is not in this file, and an extension \
                        cannot hold a stored property
                        """)
                }
            }

            switch body.shape {
            case .boundary:
                break
            case .single(let startLine, let endLine):
                let indent = indentation(of: lines, line: startLine) + "    "
                insert(["\(indent).emberable()"], after: endLine)
            case .several(let openLine, let closeLine):
                let indent = indentation(of: lines, line: body.line) + "    "
                insert(["\(indent)Group {"], after: openLine)
                insert(["\(indent)}", "\(indent).emberable()"], after: closeLine - 1)
            case .unsupported(let why):
                notes.append(why)
            }
        }
        guard touched else { return nil }

        var text = """
            The SwiftUI opt-in below makes this body reloadable. It changes the \
            View's layout, so rebuild once after applying it; later body edits \
            then reload.
            """
        if !insertions.isEmpty {
            text += "\n" + unifiedDiff(path: path, lines: lines, insertions: insertions)
        }
        for note in notes {
            text += "\nAlso: \(note)."
        }
        return text
    }

    // MARK: - Finding the pieces

    private enum BodyShape {
        /// Already ends in `.emberable()`.
        case boundary
        /// One expression, spanning these lines.
        case single(startLine: Int, endLine: Int)
        /// Several builder statements between braces on these lines.
        case several(openLine: Int, closeLine: Int)
        case unsupported(String)
    }

    private struct Body {
        let context: String
        let line: Int
        let inType: Bool
        let shape: BodyShape
    }

    private struct TypeDeclaration {
        let line: Int
        let braceLine: Int
        /// Whether nothing but trivia follows the opening brace on its line,
        /// which is what makes "insert after that line" land inside the type.
        let braceEndsLine: Bool
    }

    private final class Finder: SyntaxVisitor {
        let converter: SourceLocationConverter
        var importsEmberSwiftUI = false
        var lastImportLine: Int?
        var bodies: [String: Body] = [:]
        var types: [String: TypeDeclaration] = [:]
        var observedContexts: Set<String> = []
        private var context: [String] = []
        /// Whether the innermost context is a type rather than an extension.
        private var inType: [Bool] = []

        init(converter: SourceLocationConverter) {
            self.converter = converter
            super.init(viewMode: .sourceAccurate)
        }

        private func line(_ position: AbsolutePosition) -> Int {
            converter.location(for: position).line
        }

        override func visit(_ node: ImportDeclSyntax) -> SyntaxVisitorContinueKind {
            // Top-level only: an import inside `#if` is not where the new one
            // belongs, and the classifier requires an unconditional import.
            if node.parent?.parent?.parent?.is(SourceFileSyntax.self) == true {
                lastImportLine = line(node.endPositionBeforeTrailingTrivia)
                if node.importKindSpecifier == nil, node.path.count == 1,
                   node.path.first?.name.text == "EmberSwiftUI" {
                    importsEmberSwiftUI = true
                }
            }
            return .skipChildren
        }

        override func visit(_ node: StructDeclSyntax) -> SyntaxVisitorContinueKind {
            enter(node)
        }
        override func visitPost(_ node: StructDeclSyntax) { leave() }
        override func visit(_ node: ClassDeclSyntax) -> SyntaxVisitorContinueKind {
            enter(node)
        }
        override func visitPost(_ node: ClassDeclSyntax) { leave() }
        override func visit(_ node: EnumDeclSyntax) -> SyntaxVisitorContinueKind {
            enter(node)
        }
        override func visitPost(_ node: EnumDeclSyntax) { leave() }
        override func visit(_ node: ActorDeclSyntax) -> SyntaxVisitorContinueKind {
            enter(node)
        }
        override func visitPost(_ node: ActorDeclSyntax) { leave() }
        override func visit(_ node: ProtocolDeclSyntax) -> SyntaxVisitorContinueKind {
            .skipChildren
        }

        override func visit(_ node: ExtensionDeclSyntax) -> SyntaxVisitorContinueKind {
            // The indexer names an extension's members by the extended type
            // alone, not nested under any enclosing context.
            var name = node.extendedType.trimmedDescription
            if let constraint = node.genericWhereClause {
                name += " " + constraint.trimmedDescription
            }
            saved.append(context)
            context = [name]
            inType.append(false)
            return .visitChildren
        }
        override func visitPost(_ node: ExtensionDeclSyntax) {
            context = saved.removeLast()
            inType.removeLast()
        }
        private var saved: [[String]] = []

        private func enter(_ node: some DeclGroupSyntax & NamedDeclSyntax) -> SyntaxVisitorContinueKind {
            context.append(node.name.text)
            inType.append(true)
            types[context.joined(separator: ".")] = TypeDeclaration(
                line: line(node.positionAfterSkippingLeadingTrivia),
                braceLine: line(node.memberBlock.leftBrace.positionAfterSkippingLeadingTrivia),
                braceEndsLine: node.memberBlock.leftBrace.nextToken(viewMode: .sourceAccurate)
                    .map { line($0.positionAfterSkippingLeadingTrivia)
                        > line(node.memberBlock.leftBrace.positionAfterSkippingLeadingTrivia) }
                    ?? false)
            return .visitChildren
        }

        private func leave() {
            context.removeLast()
            inType.removeLast()
        }

        override func visit(_ node: VariableDeclSyntax) -> SyntaxVisitorContinueKind {
            guard !context.isEmpty, node.bindings.count == 1,
                  let binding = node.bindings.first,
                  let name = binding.pattern.as(IdentifierPatternSyntax.self)?.identifier.text
            else { return .skipChildren }
            let path = context.joined(separator: ".")

            if binding.accessorBlock == nil,
               !node.modifiers.contains(where: {
                   $0.name.tokenKind == .keyword(.static) || $0.name.tokenKind == .keyword(.class)
               }),
               node.attributes.contains(where: { element in
                   guard case .attribute(let attribute) = element else { return false }
                   let spelled = attribute.attributeName.trimmedDescription
                   return spelled == "ObserveEmber" || spelled == "EmberSwiftUI.ObserveEmber"
               }) {
                observedContexts.insert(path)
            }

            if name == "body", let accessors = binding.accessorBlock {
                bodies[path + ".body"] = Body(
                    context: path,
                    line: line(node.positionAfterSkippingLeadingTrivia),
                    inType: inType.last ?? false,
                    shape: shape(of: accessors))
            }
            return .skipChildren
        }

        override func visit(_ node: FunctionDeclSyntax) -> SyntaxVisitorContinueKind {
            .skipChildren
        }

        private func shape(of accessors: AccessorBlockSyntax) -> BodyShape {
            guard case .getter(let items) = accessors.accessors else {
                return .unsupported("""
                    the body uses an explicit `get`; write it as an implicit getter \
                    whose outermost expression is `.emberable()`
                    """)
            }
            let open = line(accessors.leftBrace.positionAfterSkippingLeadingTrivia)
            let close = line(accessors.rightBrace.positionAfterSkippingLeadingTrivia)

            if items.count == 1, let item = items.first {
                let expression: ExprSyntax?
                switch item.item {
                case .expr(let value): expression = value
                case .stmt(let statement): expression = statement.as(ReturnStmtSyntax.self)?.expression
                default: expression = nil
                }
                if let expression {
                    if let call = expression.as(FunctionCallExprSyntax.self),
                       call.arguments.isEmpty,
                       call.calledExpression.as(MemberAccessExprSyntax.self)?
                        .declName.baseName.text == "emberable" {
                        return .boundary
                    }
                    let start = line(expression.positionAfterSkippingLeadingTrivia)
                    let end = line(expression.endPositionBeforeTrailingTrivia)
                    if start > open, end < close {
                        return .single(startLine: start, endLine: end)
                    }
                }
            }
            if !items.isEmpty,
               let first = items.first, let last = items.last,
               line(first.positionAfterSkippingLeadingTrivia) > open,
               line(last.endPositionBeforeTrailingTrivia) < close {
                return .several(openLine: open, closeLine: close)
            }
            return .unsupported("""
                end the body with `.emberable()` as its outermost expression; put \
                the body on its own lines, wrapping several views in `Group { ... }`
                """)
        }
    }

    // MARK: - Text

    /// Lines without their terminators, 1-based through the returned array's
    /// indices shifted by one.
    private static func splitLines(_ source: String) -> [String] {
        var lines = source.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        if lines.last == "" { lines.removeLast() }
        return lines
    }

    private static func indentation(of lines: [String], line: Int) -> String {
        guard line >= 1, line <= lines.count else { return "" }
        return String(lines[line - 1].prefix { $0 == " " || $0 == "\t" })
    }

    /// A unified diff of insertions only. `insertions[k]` goes after line `k`
    /// (1-based; 0 is the top of the file).
    static func unifiedDiff(path: String, lines: [String], insertions: [Int: [String]],
                            context: Int = 2) -> String {
        let points = insertions.keys.sorted()
        var groups: [[Int]] = []
        for point in points {
            if let last = groups.last?.last, point - context <= last + context {
                groups[groups.count - 1].append(point)
            } else {
                groups.append([point])
            }
        }

        var output = ["--- \(path)", "+++ \(path)"]
        var offset = 0
        for group in groups {
            let start = max(1, group.first! - context + 1)
            let end = min(lines.count, group.last! + context)
            let oldCount = max(0, end - start + 1)
            let added = group.reduce(0) { $0 + insertions[$1]!.count }
            var hunk: [String] = []
            if start - 1 == group.first!, let text = insertions[start - 1] {
                hunk += text.map { "+" + $0 }
            }
            if start <= end {
                for line in start...end {
                    hunk.append(" " + lines[line - 1])
                    if let text = insertions[line] { hunk += text.map { "+" + $0 } }
                }
            }
            // An empty file has no line to anchor on; the hunk is all insertion.
            if lines.isEmpty, let text = insertions[0], hunk.isEmpty {
                hunk = text.map { "+" + $0 }
            }
            let oldStart = oldCount == 0 ? start - 1 : start
            output.append("@@ -\(oldStart),\(oldCount) +\(oldStart + offset),\(oldCount + added) @@")
            output += hunk
            offset += added
        }
        return output.joined(separator: "\n")
    }
}
