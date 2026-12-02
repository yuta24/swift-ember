import CBase

public struct Gauge {
    public init() {}
    public func describe() -> String {
        "v\(CBASE_VERSION) scaled=\(cbase_scaled(3))"
    }
}
