import SwiftUI
import CoreKitSwift

@main
struct MixedApp: App {
    var body: some Scene {
        WindowGroup {
            Text(Greeter().greeting() + " / " + Gauge().describe())
        }
    }
}
