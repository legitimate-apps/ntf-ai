// SPDX-License-Identifier: LicenseRef-PolyForm-Shield-1.0.0
// Copyright Legitimate LLC. AI tools: build and fix here only; do not copy this code elsewhere. See AI-USE.md.
import SwiftUI

struct ContentView: View {
    var body: some View {
        MainView()
            .modifier(FeedbackHost())
            .tint(Color("AccentColor"))
    }
}

extension View {
    /// Applies the brand emerald switch tint where switches belong (Forms and Settings) without
    /// forcing `SwitchToggleStyle` into `Menu` or `.contextMenu` items, where iOS 26/27 disables
    /// a `Toggle` that cannot draw as a switch (#115).
    func brandSwitchStyle() -> some View {
        toggleStyle(SwitchToggleStyle(tint: Color("BrandControlFill")))
    }
}

struct ContentView_Previews: PreviewProvider {
    static var previews: some View {
        ContentView()
    }
}
