import Testing
@testable import EmberGen

private let logger = """
enum Log {
    static func debug(_ message: String, function: String = #function, line: Int = #line) {}
    static func plain(_ message: String, level: Int = 0) {}
}

struct Tracer {
    init(_ name: String, file: String = #fileID) {}
}

func trace(_ value: Int, _ where: String = #function) {}

func measure<T>(_ label: String = #function, _ work: () -> T) -> T { work() }

struct Box<Value> {}
extension Box<Int> {
    init(_ v: Int, line: Int = #line) {}
}

func makeID(_ function: String = #function) -> String { function }
"""

private func plan(_ baseline: String, _ current: String) throws -> PatchPlan {
    guard case .hotPatch(let plan) = ChangeClassifier.classify(baseline: baseline, current: current) else {
        throw ClassificationFailed()
    }
    return plan
}

private struct ClassificationFailed: Error {}

private func offence(in body: String, callees: String = logger) throws -> MagicDefaultCall? {
    let baseline = "struct Screen {\n    func render() {\n        print(1)\n    }\n}\n"
    let current = baseline.replacingOccurrences(of: "print(1)", with: body)
    let declarations = try plan(baseline, current).replacements
    return MagicDefaultArguments.firstOffendingCall(
        in: declarations, callees: MagicDefaultArguments.callees(in: callees))
}

@Test func calleesAreTheDeclarationsWithALiteralInADefault() {
    let names = MagicDefaultArguments.callees(in: logger).map(\.displayName).sorted()
    #expect(names == ["Box.init(_:line:)", "Tracer.init(_:file:)", "debug(_:function:line:)",
                      "makeID(_:)", "measure(_:_:)", "trace(_:_:)"])
    // An initializer is recorded under its type only, never as `init`.
    #expect(MagicDefaultArguments.callees(in: logger).map(\.name).sorted()
        == ["Box", "Tracer", "debug", "makeID", "measure", "trace"])
}

@Test func aSourceWithoutAnyMagicLiteralIsNotParsed() {
    #expect(!MagicDefaultArguments.mayDeclareCallees("func f(x: Int = 0) {}"))
    #expect(MagicDefaultArguments.mayDeclareCallees("func f(x: Int = #line) {}"))
}

@Test func aCallThatLeavesTheDefaultToThePatchIsFound() throws {
    let call = try #require(try offence(in: "Log.debug(\"rendering\")"))
    #expect(call.caller.contains("render"))
    #expect(call.callee == "debug(_:function:line:)")
    #expect(call.label == "function")
    #expect(call.literal == "#function")
}

@Test func passingEveryMagicArgumentIsSafe() throws {
    #expect(try offence(in: "Log.debug(\"r\", function: \"render()\", line: 3)") == nil)
    // One of two still left to the patch is enough to refuse.
    #expect(try offence(in: "Log.debug(\"r\", function: \"render()\")")?.label == "line")
}

@Test func aFunctionWithoutAMagicDefaultIsIgnored() throws {
    #expect(try offence(in: "Log.plain(\"r\")") == nil)
}

@Test func unlabelledAndInitializerDefaultsAreFound() throws {
    #expect(try offence(in: "trace(1)")?.callee == "trace(_:_:)")
    #expect(try offence(in: "trace(1, \"render()\")") == nil)
    #expect(try offence(in: "_ = Tracer(\"t\")")?.literal == "#fileID")
    #expect(try offence(in: "_ = Tracer.init(\"t\")")?.literal == "#fileID")
}

@Test func aCallNestedInAClosureIsStillEmittedByThePatch() throws {
    #expect(try offence(in: "[1].forEach { _ in Log.debug(\"x\") }") != nil)
}

@Test func aBodyWrittenWithTheLiteralItselfIsStillTheIndexersRefusal() {
    // The existing check, for contrast: the literal in the body never reaches
    // a plan at all.
    let baseline = "struct S {\n    func f() -> String {\n        \"a\"\n    }\n}\n"
    let current = baseline.replacingOccurrences(of: "\"a\"", with: "#function")
    guard case .rebuildRequired = ChangeClassifier.classify(baseline: baseline, current: current) else {
        Issue.record("a body literal must be refused by the indexer")
        return
    }
}

@Test func aTrailingClosureDoesNotFillAnEarlierUnlabelledDefault() throws {
    #expect(try offence(in: "_ = measure { 1 }")?.callee == "measure(_:_:)")
    #expect(try offence(in: "_ = measure(\"render\") { 1 }") == nil)
}

@Test func anUnrelatedInitIsNotMatchedByAnotherTypesDefault() throws {
    // Recorded as `init`, these were refused for Tracer's `file:` default.
    #expect(try offence(in: "let i: Int = .init(3); _ = i") == nil)
    #expect(try offence(in: "_ = String.init(3)") == nil)
}

@Test func anInitializerInAGenericExtensionIsFoundByItsTypeName() throws {
    #expect(try offence(in: "_ = Box(3)")?.callee == "Box.init(_:line:)")
    #expect(try offence(in: "_ = Box.init(3, line: 1)") == nil)
}

@Test func aDefaultInThePatchedSignatureIsNotThePatchs() throws {
    // `makeID()` here runs at render's original call sites, in the binary.
    let baseline = "struct S {\n    func render(id: String = makeID()) -> Int {\n        1\n    }\n}\n"
    let current = baseline.replacingOccurrences(of: "        1\n", with: "        2\n")
    let declarations = try plan(baseline, current).replacements
    #expect(MagicDefaultArguments.firstOffendingCall(
        in: declarations, callees: MagicDefaultArguments.callees(in: logger)) == nil)
}

@Test func aQualifiedOrSpecializedInitializerCallIsFound() throws {
    #expect(try offence(in: "_ = Box<Int>.init(3)")?.callee == "Box.init(_:line:)")
    #expect(try offence(in: "_ = Box<Int>(3)")?.callee == "Box.init(_:line:)")
    #expect(try offence(in: "_ = App.Box.init(3)")?.callee == "Box.init(_:line:)")
    #expect(try offence(in: "_ = App.Tracer(\"t\")")?.literal == "#fileID")
    // Still not a type: these name whichever initializer the context picks.
    #expect(try offence(in: "let b: Box<Int> = .init(3); _ = b") == nil)
}
