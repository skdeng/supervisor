import SwiftUI

/// The Mac app's accent: pink to cyan, top-leading to bottom-trailing.
enum Brand {
    static let pink = Color(red: 1.0, green: 0.29, blue: 0.62)
    static let cyan = Color(red: 0.16, green: 0.85, blue: 0.96)
    static let gradient = LinearGradient(colors: [pink, cyan], startPoint: .topLeading, endPoint: .bottomTrailing)
}
