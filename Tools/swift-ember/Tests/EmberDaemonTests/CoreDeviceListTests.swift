import Foundation
import Testing
@testable import EmberCLI

/// The shape current devicectl writes: `properties`, with the deprecated
/// per-area dictionaries still beside it.
private let current = Data("""
{"info":{"jsonVersion":5},"result":{"devices":[
 {"identifier":"AAAAAAAA-1111-5222-A333-444444444444",
  "properties":{
   "connection":{"state":"connected","transportType":"wired"},
   "hardware":{"udid":"00008120-000A0B0C0D0E0F10","reality":"physical","marketingName":"iPhone 14 Pro"},
   "software":{"osVersionNumber":"26.7.3"},
   "state":{"name":"Test Phone"}},
  "hardwareProperties":{"udid":"00008120-000A0B0C0D0E0F10","reality":"physical"},
  "connectionProperties":{"tunnelState":"disconnected"}},
 {"identifier":"BBBBBBBB-1111-5222-A333-444444444444",
  "properties":{
   "connection":{"state":"unavailable"},
   "hardware":{"udid":"00008110-000A0B0C0D0E0F11","reality":"physical","marketingName":"iPhone 13"},
   "state":{"name":"Drawer Phone"}}},
 {"identifier":"CCCCCCCC-1111-4222-A333-444444444444",
  "properties":{
   "connection":{"state":"connected"},
   "hardware":{"udid":"CCCCCCCC-1111-4222-A333-444444444444","reality":"simulated","marketingName":"iPhone 17"},
   "state":{"name":"iPhone 17"}}}
]}}
""".utf8)

/// The shape before `properties`: only the per-area dictionaries.
private let legacy = Data("""
{"result":{"devices":[
 {"identifier":"DDDDDDDD-1111-5222-A333-444444444444",
  "hardwareProperties":{"udid":"00008030-000A0B0C0D0E0F12","reality":"physical","marketingName":"iPhone 11"},
  "deviceProperties":{"name":"Old Phone","osVersionNumber":"18.6"},
  "connectionProperties":{"tunnelState":"connected"}}
]}}
""".utf8)

@Test func currentDevicectlJSONIsReadFromItsPropertiesDictionary() throws {
    let devices = try #require(CoreDevice.parse(current))
    #expect(devices.count == 3)
    #expect(devices[0] == CoreDevice(
        identifier: "AAAAAAAA-1111-5222-A333-444444444444", udid: "00008120-000A0B0C0D0E0F10",
        name: "Test Phone", model: "iPhone 14 Pro", osVersion: "26.7.3", physical: true, connected: true))
    #expect(devices[1].connected == false)
    #expect(devices[2].physical == false)
}

@Test func olderDevicectlJSONIsReadFromTheDeprecatedFields() throws {
    let device = try #require(CoreDevice.parse(legacy)?.first)
    #expect(device == CoreDevice(
        identifier: "DDDDDDDD-1111-5222-A333-444444444444", udid: "00008030-000A0B0C0D0E0F12",
        name: "Old Phone", model: "iPhone 11", osVersion: "18.6", physical: true, connected: true))
}

@Test func malformedOutputIsNoList() {
    #expect(CoreDevice.parse(Data("not json".utf8)) == nil)
    #expect(CoreDevice.parse(Data(#"{"result":{}}"#.utf8)) == nil)
}

/// The table `devicectl list devices` prints shows the UDID, so a CoreDevice
/// identifier was never found in it. Both are accepted now.
@Test(arguments: ["AAAAAAAA-1111-5222-A333-444444444444", "aaaaaaaa-1111-5222-a333-444444444444",
                  "00008120-000A0B0C0D0E0F10"])
func aConnectedPhonePassesByEitherIdentifier(requested: String) throws {
    let (detail, passed) = Doctor.physicalDeviceCheck(requested, devices: CoreDevice.parse(current))
    #expect(passed)
    #expect(detail == "Test Phone (iPhone 14 Pro, iOS 26.7.3) connected")
}

@Test func whatFailsSaysWhy() throws {
    let devices = CoreDevice.parse(current)
    let (unavailable, unavailablePassed) = Doctor.physicalDeviceCheck("00008110-000A0B0C0D0E0F11", devices: devices)
    #expect(!unavailablePassed)
    #expect(unavailable == "Drawer Phone (iPhone 13) is not connected; connect and unlock it")
    let (simulator, simulatorPassed) = Doctor.physicalDeviceCheck("CCCCCCCC-1111-4222-A333-444444444444", devices: devices)
    #expect(!simulatorPassed)
    #expect(simulator.contains("is not a physical device"))
    let (unknown, unknownPassed) = Doctor.physicalDeviceCheck("EEEE", devices: devices)
    #expect(!unknownPassed)
    #expect(unknown.hasPrefix("EEEE is not a device devicectl knows"))
    let (failed, failedPassed) = Doctor.physicalDeviceCheck("EEEE", devices: nil)
    #expect(!failedPassed)
    #expect(failed.hasPrefix("devicectl could not list devices"))
}
