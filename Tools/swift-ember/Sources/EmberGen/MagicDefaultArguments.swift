import Foundation
import SwiftParser
import SwiftSyntax

/// A function whose default arguments include a source-location literal.
///
/// `func log(_ m: String, function: String = #function)` evaluates its
/// default at each call site. A call that leaves the argument out of a
/// patched body therefore expands inside the patch: `#function` becomes the
/// generated replacement's name and `#fileID` the patch's own file. The
/// literal is nowhere in the edited body, so the body check in
/// `DeclarationIndexer` cannot see it. This is what can.
public struct MagicDefaultCallee: Hashable, Sendable {
    public struct Parameter: Hashable, Sendable {
        /// The argument label, or nil for `_`.
        public let label: String?
        /// The literal in its default, such as `#function`; nil if none.
        public let literal: String?
    }

    /// What a call spells: the function's base name, or the type's name for
    /// an initializer.
    public let name: String
    public let parameters: [Parameter]
    /// For the diagnostic: `log(_:function:)`.
    public let displayName: String
}

/// A call in a body the patch emits that leaves a source-location default to
/// be expanded there.
public struct MagicDefaultCall: Sendable, Equatable {
    public let caller: String
    public let callee: String
    public let label: String?
    public let literal: String
}

public enum MagicDefaultArguments {
    /// The declarations in `source` with a source-location literal in a
    /// default argument.
    ///
    /// Callers should skip sources for which `mayDeclareCallees` is false:
    /// most files have no such default, and parsing every file of a large
    /// project on each save would be the slowest part of the loop.
    public static func callees(in source: String) -> [MagicDefaultCallee] {
        guard mayDeclareCallees(source) else { return [] }
        let finder = CalleeFinder(viewMode: .sourceAccurate)
        finder.walk(Parser.parse(source: source))
        return finder.found
    }

    /// A cheap textual test that rules a file out without parsing it. Never
    /// false for a file that declares a callee.
    public static func mayDeclareCallees(_ source: String) -> Bool {
        MagicLiteralFinder.names.contains { source.contains("#" + $0) }
    }

    /// The first call, in any declaration the patch will emit, that omits a
    /// source-location default of one of `callees`.
    ///
    /// Syntactic and deliberately over-approximate: a call is matched by name
    /// alone, so a same-named function without such a default is treated as
    /// if it had one. That refusal costs a rebuild; missing a real one costs a
    /// log line that silently names the wrong function.
    public static func firstOffendingCall(
        in declarations: [PatchableDeclaration], callees: [MagicDefaultCallee]
    ) -> MagicDefaultCall? {
        guard !callees.isEmpty else { return nil }
        let byName = Dictionary(grouping: callees, by: \.name)
        for declaration in declarations {
            let finder = CallFinder(byName: byName, viewMode: .sourceAccurate)
            finder.walk(emitted(declaration.node))
            if let found = finder.found {
                return MagicDefaultCall(
                    caller: declaration.displayName, callee: found.callee.displayName,
                    label: found.parameter.label, literal: found.parameter.literal ?? "")
            }
        }
        return nil
    }

    /// The part of a declaration whose calls run inside the patch: the body
    /// or accessors. A default argument in its own signature is evaluated at
    /// the original call sites, which are in the running binary.
    private static func emitted(_ node: DeclSyntax) -> Syntax {
        if let function = node.as(FunctionDeclSyntax.self), let body = function.body {
            return Syntax(body)
        }
        if let variable = node.as(VariableDeclSyntax.self),
           let accessors = variable.bindings.first?.accessorBlock {
            return Syntax(accessors)
        }
        return Syntax(node)
    }

    // MARK: - Declarations

    private final class CalleeFinder: SyntaxVisitor {
        var found: [MagicDefaultCallee] = []
        private var types: [String] = []

        override func visit(_ node: FunctionDeclSyntax) -> SyntaxVisitorContinueKind {
            record(name: node.name.text, clause: node.signature.parameterClause)
            return .skipChildren
        }

        override func visit(_ node: InitializerDeclSyntax) -> SyntaxVisitorContinueKind {
            // Under the type's name only, which `Logger(...)` and
            // `Logger.init(...)` both spell. Under `init` as well, it matched
            // every `.init(...)` in every patched body --- a SwiftUI
            // `.padding(.init(...))` refused for an unrelated error type's
            // `line:` default. `.init(...)`, `Self(...)`, `self.init` and
            // `super.init` name no type syntax can see, and are not checked.
            if let type = types.last, !type.isEmpty {
                record(name: type, clause: node.signature.parameterClause, initializer: true)
            }
            return .skipChildren
        }

        override func visit(_ node: StructDeclSyntax) -> SyntaxVisitorContinueKind { enter(node.name.text) }
        override func visitPost(_ node: StructDeclSyntax) { types.removeLast() }
        override func visit(_ node: ClassDeclSyntax) -> SyntaxVisitorContinueKind { enter(node.name.text) }
        override func visitPost(_ node: ClassDeclSyntax) { types.removeLast() }
        override func visit(_ node: EnumDeclSyntax) -> SyntaxVisitorContinueKind { enter(node.name.text) }
        override func visitPost(_ node: EnumDeclSyntax) { types.removeLast() }
        override func visit(_ node: ActorDeclSyntax) -> SyntaxVisitorContinueKind { enter(node.name.text) }
        override func visitPost(_ node: ActorDeclSyntax) { types.removeLast() }
        override func visit(_ node: ExtensionDeclSyntax) -> SyntaxVisitorContinueKind {
            // What a call spells: `Box` for `extension Box<Int>` and for
            // `extension Outer.Box`. Sugar such as `[String]` has no such name
            // and records nothing.
            enter(Self.baseName(of: node.extendedType) ?? "")
        }
        override func visitPost(_ node: ExtensionDeclSyntax) { types.removeLast() }

        static func baseName(of type: TypeSyntax) -> String? {
            if let identifier = type.as(IdentifierTypeSyntax.self) { return identifier.name.text }
            if let member = type.as(MemberTypeSyntax.self) { return member.name.text }
            return nil
        }

        private func enter(_ name: String) -> SyntaxVisitorContinueKind {
            types.append(name)
            return .visitChildren
        }

        private func record(name: String, clause: FunctionParameterClauseSyntax,
                            initializer: Bool = false) {
            var hasLiteral = false
            let parameters = clause.parameters.map { parameter -> MagicDefaultCallee.Parameter in
                let label = parameter.firstName.tokenKind == .wildcard ? nil : parameter.firstName.text
                var literal: String?
                if let value = parameter.defaultValue?.value {
                    let finder = MagicLiteralFinder(viewMode: .sourceAccurate)
                    finder.walk(value)
                    literal = finder.found
                }
                if literal != nil { hasLiteral = true }
                return .init(label: label, literal: literal)
            }
            guard hasLiteral else { return }
            let labels = parameters.map { ($0.label ?? "_") + ":" }.joined()
            let base = initializer ? (types.last.map { "\($0).init" } ?? "init") : name
            found.append(MagicDefaultCallee(
                name: name, parameters: parameters, displayName: "\(base)(\(labels))"))
        }
    }

    // MARK: - Calls

    private final class CallFinder: SyntaxVisitor {
        let byName: [String: [MagicDefaultCallee]]
        var found: (callee: MagicDefaultCallee, parameter: MagicDefaultCallee.Parameter)?

        init(byName: [String: [MagicDefaultCallee]], viewMode: SyntaxTreeViewMode) {
            self.byName = byName
            super.init(viewMode: viewMode)
        }

        override func visit(_ node: FunctionCallExprSyntax) -> SyntaxVisitorContinueKind {
            guard found == nil else { return .skipChildren }
            guard let name = Self.calledName(node.calledExpression),
                  let candidates = byName[name] else { return .visitChildren }

            let labels = node.arguments.map { $0.label?.text }
            for callee in candidates {
                for (position, parameter) in callee.parameters.enumerated() where parameter.literal != nil {
                    let passed: Bool
                    if let label = parameter.label {
                        passed = labels.contains(label)
                            || node.additionalTrailingClosures.contains { $0.label.text == label }
                    } else {
                        // Unlabelled: passed only if the parenthesised
                        // arguments reach its position. Trailing closures do
                        // not count: they fill the closure parameters at the
                        // end, never an earlier `_ label: String = #function`.
                        passed = labels.count > position
                    }
                    if !passed {
                        found = (callee, parameter)
                        return .skipChildren
                    }
                }
            }
            return .visitChildren
        }

        /// `log(...)`, `Log.log(...)`, `logger.log(...)`, `Logger(...)`,
        /// `Logger.init(...)`, and generic `make<T>(...)`.
        static func calledName(_ expression: ExprSyntax) -> String? {
            if let reference = expression.as(DeclReferenceExprSyntax.self) {
                return reference.baseName.text
            }
            if let member = expression.as(MemberAccessExprSyntax.self) {
                guard member.declName.baseName.tokenKind == .keyword(.`init`) else {
                    return member.declName.baseName.text
                }
                // `Logger.init(...)` is the type's initializer, and so are
                // `Outer.Logger.init(...)` and `Box<Int>.init(...)`; `.init`,
                // `self.init` and `super.init` name no type here.
                return member.base.flatMap(typeName)
            }
            if let specialized = expression.as(GenericSpecializationExprSyntax.self) {
                return calledName(specialized.expression)
            }
            return nil
        }

        /// The type a `.init` is called on, by the name its declaration
        /// records: `Box`, `Outer.Box`, `Box<Int>`. Nil for `self`, `super`
        /// and `Self`, which are keywords rather than identifiers.
        static func typeName(_ expression: ExprSyntax) -> String? {
            if let reference = expression.as(DeclReferenceExprSyntax.self) {
                guard case .identifier = reference.baseName.tokenKind else { return nil }
                return reference.baseName.text
            }
            if let member = expression.as(MemberAccessExprSyntax.self) {
                guard case .identifier = member.declName.baseName.tokenKind else { return nil }
                return member.declName.baseName.text
            }
            if let specialized = expression.as(GenericSpecializationExprSyntax.self) {
                return typeName(specialized.expression)
            }
            return nil
        }
    }
}
