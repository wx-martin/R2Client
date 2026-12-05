import SwiftUI

struct RootView: View {
    @EnvironmentObject private var model: AppModel
    @State private var selection = Tab.transfers

    enum Tab: Hashable {
        case transfers
        case browser
        case settings
    }

    var body: some View {
        TabView(selection: $selection) {
            TransferListView()
                .tabItem { Label("传输", systemImage: "arrow.up.arrow.down") }
                .tag(Tab.transfers)

            BrowserView()
                .tabItem { Label("文件", systemImage: "folder") }
                .tag(Tab.browser)

            SettingsView()
                .tabItem { Label("设置", systemImage: "gearshape") }
                .tag(Tab.settings)
        }
        .task { await model.bootstrap() }
        .onOpenURL { url in
            Task { await model.handleIncomingFile(url) }
        }
        .alert(
            "操作失败",
            isPresented: Binding(
                get: { model.lastError != nil },
                set: { if !$0 { model.lastError = nil } }
            )
        ) {
            Button("好", role: .cancel) {}
        } message: {
            Text(model.lastError ?? "")
        }
    }
}
