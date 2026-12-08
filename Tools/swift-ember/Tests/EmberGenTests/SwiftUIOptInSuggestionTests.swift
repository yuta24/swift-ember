import Testing
@testable import EmberGen

private func suggestion(_ baseline: String, _ current: String) -> String? {
    let bodies = SwiftUIOptInSuggestion.refusedBodies(
        before: DeclarationIndexer.index(source: baseline),
        after: DeclarationIndexer.index(source: current))
    return SwiftUIOptInSuggestion.make(source: current, path: "Screen.swift", identities: bodies)
}

/// Applies an insertion-only diff produced above, so a test can check that the
/// advice really yields a body the classifier accepts.
private func apply(_ diff: String, to source: String) -> String {
    var lines = source.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
    if lines.last == "" { lines.removeLast() }
    var result: [String] = []
    var cursor = 0
    for line in diff.split(separator: "\n", omittingEmptySubsequences: false).map(String.init) {
        if line.hasPrefix("@@") {
            let old = line.split(separator: " ")[1].dropFirst().split(separator: ",")
            let start = Int(old[0])!, count = Int(old[1])!
            let firstLine = count == 0 ? start : start - 1
            while cursor < firstLine { result.append(lines[cursor]); cursor += 1 }
        } else if line.hasPrefix("+"), !line.hasPrefix("+++") {
            result.append(String(line.dropFirst()))
        } else if line.hasPrefix(" ") {
            result.append(lines[cursor]); cursor += 1
        }
    }
    while cursor < lines.count { result.append(lines[cursor]); cursor += 1 }
    return result.joined(separator: "\n") + "\n"
}

/// Whether the diff inserts the observer at any indentation.
private func addsObserver(_ text: String) -> Bool {
    text.split(separator: "\n").contains { $0.hasPrefix("+") && $0.contains("@ObserveEmber") }
}

private let unannotated = """
import SwiftUI

struct Screen: View {
    var title = "Hello"

    var body: some View {
        VStack {
            Text(title)
        }
    }
}

"""

@Test func anEditedUnannotatedBodyGetsTheThreeInsertions() throws {
    let current = unannotated.replacingOccurrences(of: "Text(title)", with: "Text(title).bold()")
    let text = try #require(suggestion(unannotated, current))
    #expect(text.contains("+import EmberSwiftUI"))
    #expect(text.contains("+    @ObserveEmber private var ember"))
    #expect(text.contains("+            .emberable()"))
    #expect(text.contains("rebuild once"))
}

@Test func followingTheSuggestionMakesTheNextBodyEditReload() throws {
    let current = unannotated.replacingOccurrences(of: "Text(title)", with: "Text(title).bold()")
    let text = try #require(suggestion(unannotated, current))
    let diff = String(text[text.range(of: "--- ")!.lowerBound...])
    let optedIn = apply(diff, to: current)

    // The opt-in itself changes layout, so the next build is the baseline; an
    // edit after it must be a hot patch.
    let edited = optedIn.replacingOccurrences(of: "Text(title).bold()", with: "Text(title).italic()")
    guard case .hotPatch = ChangeClassifier.classify(baseline: optedIn, current: edited) else {
        Issue.record("the suggested opt-in did not make the body reloadable:\n\(optedIn)")
        return
    }
}

@Test func severalBuilderStatementsAreWrappedInAGroup() throws {
    let baseline = """
    import SwiftUI
    import EmberSwiftUI

    struct Screen: View {
        @ObserveEmber private var ember

        var body: some View {
            Text("a")
            Text("b")
        }
    }
    """
    let current = baseline.replacingOccurrences(of: "Text(\"b\")", with: "Text(\"c\")")
    let text = try #require(suggestion(baseline, current))
    #expect(!text.contains("+import EmberSwiftUI"))
    #expect(!text.contains("@ObserveEmber private var ember\n+"))
    #expect(text.contains("+        Group {"))
    #expect(text.contains("+        }\n+        .emberable()"))

    let optedIn = apply(String(text[text.range(of: "--- ")!.lowerBound...]), to: current)
    let edited = optedIn.replacingOccurrences(of: "Text(\"c\")", with: "Text(\"d\")")
    guard case .hotPatch = ChangeClassifier.classify(baseline: optedIn, current: edited) else {
        Issue.record("the wrapped body was not reloadable:\n\(optedIn)")
        return
    }
}

@Test func onlyTheMissingObserverIsSuggestedWhenTheBoundaryIsThere() throws {
    let baseline = """
    import SwiftUI
    import EmberSwiftUI

    struct Screen: View {
        var body: some View {
            Text("a")
                .emberable()
        }
    }
    """
    let current = baseline.replacingOccurrences(of: "Text(\"a\")", with: "Text(\"b\")")
    let text = try #require(suggestion(baseline, current))
    #expect(text.contains("+    @ObserveEmber private var ember"))
    #expect(!text.contains("+import"))
    #expect(!text.contains("+            .emberable()"))
}

@Test func aBodyInAnExtensionOfATypeElsewhereIsDescribedInWords() throws {
    let baseline = """
    import SwiftUI

    extension Screen {
        var body: some View {
            Text("a")
        }
    }
    """
    let current = baseline.replacingOccurrences(of: "Text(\"a\")", with: "Text(\"b\")")
    let text = try #require(suggestion(baseline, current))
    #expect(text.contains("not in this file"))
    #expect(text.contains("+            .emberable()"))
}

@Test func aSingleLineBodyIsDescribedInWords() throws {
    let baseline = "import SwiftUI\nstruct Screen: View { var body: some View { Text(\"a\") } }\n"
    let current = baseline.replacingOccurrences(of: "Text(\"a\")", with: "Text(\"b\")")
    let text = try #require(suggestion(baseline, current))
    #expect(text.contains("Also: end the body with `.emberable()`"))
    // The type's braces share the line, so inserting after it would put the
    // property at file scope; that step is described rather than diffed.
    #expect(!addsObserver(text))
    #expect(text.contains("Also: add `@ObserveEmber private var ember` inside Screen"))
}

@Test func aTypeWhoseFirstMemberSharesTheBraceLineIsDescribedInWords() throws {
    let baseline = """
    import SwiftUI
    struct Screen: View { var title = "a"
        var body: some View {
            Text(title)
        }
    }
    """
    let current = baseline.replacingOccurrences(of: "Text(title)", with: "Text(title).bold()")
    let text = try #require(suggestion(baseline, current))
    #expect(!addsObserver(text))
    #expect(text.contains("inside Screen"))
    #expect(text.contains("+            .emberable()"))
}

@Test func anUnchangedBodyOrANonSwiftUIRefusalGetsNoSuggestion() {
    #expect(suggestion(unannotated, unannotated) == nil)
    let stored = unannotated.replacingOccurrences(
        of: "var title = \"Hello\"", with: "var title = \"Hello\"\n    var other = 1")
    #expect(suggestion(unannotated, stored) == nil)
}

@Test func theDiffCountsLinesTheWayPatchExpects() {
    let diff = SwiftUIOptInSuggestion.unifiedDiff(
        path: "F.swift", lines: ["a", "b", "c", "d", "e", "f", "g", "h"],
        insertions: [0: ["top"], 7: ["x"]])
    #expect(diff == """
        --- F.swift
        +++ F.swift
        @@ -1,2 +1,3 @@
        +top
         a
         b
        @@ -6,3 +7,4 @@
         f
         g
        +x
         h
        """)
}
