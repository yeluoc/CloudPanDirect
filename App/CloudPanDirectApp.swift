import SwiftUI

@main
struct CloudPanDirectApp: App {
    init() {
        // v92：把 v90 存下的「跟随系统」迁移成「深色」，避免旧值让外观按钮无从对应。
        AppearancePreference.migrateLegacyValue()
    }

    var body: some Scene {
        WindowGroup {
            ContentView()
        }
    }
}