import Foundation

/// One device from `devicectl list devices --json-output`.
///
/// Read from JSON rather than the table: the table's identifier column shows
/// the UDID on current Xcode, so searching it for a CoreDevice identifier --
/// what `--device` asks for -- failed `doctor` for a connected iPhone.
struct CoreDevice: Equatable {
    let identifier: String
    let udid: String?
    let name: String?
    let model: String?
    let osVersion: String?
    let physical: Bool
    let connected: Bool

    /// `--device` takes either name devicectl knows the device by.
    func matches(_ requested: String) -> Bool {
        identifier.caseInsensitiveCompare(requested) == .orderedSame
            || udid?.caseInsensitiveCompare(requested) == .orderedSame
    }

    var summary: String {
        var text = name ?? identifier
        let details = [model, osVersion.map { "iOS \($0)" }].compactMap { $0 }
        if !details.isEmpty { text += " (\(details.joined(separator: ", ")))" }
        return text
    }

    /// Reads the `properties` dictionary current devicectl writes, and the
    /// fields it deprecated in its favour for the Xcode releases before it.
    static func parse(_ data: Data) -> [CoreDevice]? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let result = root["result"] as? [String: Any],
              let devices = result["devices"] as? [[String: Any]] else { return nil }
        return devices.compactMap { device in
            guard let identifier = device["identifier"] as? String else { return nil }
            let properties = device["properties"] as? [String: Any] ?? [:]
            let hardware = properties["hardware"] as? [String: Any]
                ?? device["hardwareProperties"] as? [String: Any] ?? [:]
            let state = properties["state"] as? [String: Any] ?? [:]
            let software = properties["software"] as? [String: Any] ?? [:]
            let legacy = device["deviceProperties"] as? [String: Any] ?? [:]
            let connected: Bool
            if let connection = properties["connection"] as? [String: Any],
               let value = connection["state"] as? String {
                connected = value == "connected"
            } else {
                let connection = device["connectionProperties"] as? [String: Any] ?? [:]
                connected = connection["tunnelState"] as? String == "connected"
            }
            return CoreDevice(
                identifier: identifier,
                udid: hardware["udid"] as? String,
                name: state["name"] as? String ?? legacy["name"] as? String,
                model: hardware["marketingName"] as? String,
                osVersion: software["osVersionNumber"] as? String ?? legacy["osVersionNumber"] as? String,
                physical: hardware["reality"] as? String == "physical",
                connected: connected)
        }
    }

    /// The devices CoreDevice knows, or nil when devicectl could not say.
    static func list() -> [CoreDevice]? {
        let output = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("ember-devicectl-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: output) }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
        process.arguments = ["devicectl", "list", "devices", "--json-output", output.path]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return nil }
        process.waitUntilExit()
        guard let data = try? Data(contentsOf: output) else { return nil }
        return parse(data)
    }
}
