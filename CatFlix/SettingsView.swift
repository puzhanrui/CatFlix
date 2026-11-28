import SwiftUI

struct SettingsView: View {
    @EnvironmentObject var sourceManager: SourceManager

    var body: some View {
        NavigationView {
            List {
                Section(header: Text("当前源")) {
                    Text(sourceManager.active?.name ?? "未设置")
                    Text(sourceManager.active?.api ?? "").font(.caption).foregroundColor(.secondary)
                }
                Section(header: Text("关于")) {
                    HStack { Text("版本"); Spacer(); Text("1.0") }
                    HStack { Text("部署目标"); Spacer(); Text("iOS 15.0") }
                    HStack { Text("播放器"); Spacer(); Text("系统 AVPlayer") }
                }
                Section(header: Text("说明")) {
                    Text("本应用为 iOS 15 兼容的猫源播放器，使用原生 SwiftUI 构建，未依赖任何 iOS 16 专属 API（如 NavigationStack / Grid / AnyLayout）。猫源 JSON 需为苹果CMS v10 接口格式。").font(.footnote).foregroundColor(.secondary)
                }
            }
            .navigationTitle("设置")
        }
        .navigationViewStyle(.stack)
    }
}
