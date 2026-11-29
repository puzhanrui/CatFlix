import SwiftUI
import UIKit

/// 日志中心：倒序全文、崩溃段红色高亮、顶部复制/分享、空态提示（PRD L04）。
/// 使用 NavigationView（iOS 15 API 边界，禁用 NavigationStack）。
struct LogCenterView: View {

    @Environment(\.presentationMode) private var presentationMode
    @State private var text: String = ""
    @State private var copied = false

    var body: some View {
        NavigationView {
            ZStack {
                AppTheme.pageBackground.ignoresSafeArea()

                if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    || text == "（暂无运行日志）" {
                    EmptyStateView(
                        systemImage: "doc.text.magnifyingglass",
                        title: "暂无日志",
                        message: "目前没有可导出的日志。若曾发生闪退，重启后这里会显示崩溃堆栈与最后操作现场。"
                    )
                } else {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 8) {
                            ForEach(Array(highlightedLines.enumerated()), id: \.offset) { _, line in
                                Text(line.text)
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundColor(line.isCrash ? Color.red : AppTheme.ink)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .textSelection(.enabled)
                            }
                        }
                        .padding(14)
                    }
                }
            }
            .navigationTitle("日志中心")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button("关闭") { presentationMode.wrappedValue.dismiss() }
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    HStack(spacing: 16) {
                        Button {
                            LogExporter.shared.copyToPasteboard()
                            copied = true
                            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { copied = false }
                        } label: {
                            Image(systemName: copied ? "checkmark" : "doc.on.doc")
                        }
                        Button { LogExporter.shared.presentShare() } label: {
                            Image(systemName: "square.and.arrow.up")
                        }
                    }
                }
            }
            .overlay(
                Text("已复制")
                    .font(.caption)
                    .padding(8)
                    .background(AppTheme.cardFill)
                    .cornerRadius(10)
                    .opacity(copied ? 1 : 0),
                alignment: .top
            )
        }
        .onAppear { text = LogExporter.shared.buildText() }
    }

    /// 逐行倒序 + 崩溃段标记（崩溃报告/堆栈高亮）。
    private var highlightedLines: [(text: String, isCrash: Bool)] {
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        var inCrash = false
        var result: [(String, Bool)] = []
        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("====== 崩溃报告") { inCrash = true }
            if trimmed.hasPrefix("====== 最后现场快照") { inCrash = false }
            let isCrashLine = inCrash
                || trimmed.contains("CRASH")
                || trimmed.hasPrefix("bt: ")
                || trimmed.hasPrefix("kind:")
                || trimmed.hasPrefix("reason:")
            result.append((line, isCrashLine))
        }
        return result.reversed()
    }
}
