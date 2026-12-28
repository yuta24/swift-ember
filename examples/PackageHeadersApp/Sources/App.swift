import SwiftUI

@main
struct PackageHeadersApp: App {
    var body: some Scene {
        WindowGroup {
            Text(Summary().text())
        }
    }
}
