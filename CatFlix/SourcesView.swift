import SwiftUI

struct SourcesView: View {
    @EnvironmentObject var sourceManager: SourceManager
    @State private var showAdd = false
    @State private var jsonText = ""
    @State private var addError: String?

    var body: some View {
        NavigationView {
            List {
                ForEach(sourceManager.sources) { source in
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(source.name).font(.headline)
                            Text(source.api).font(.caption).foregroundColor(.secondary).lineLimit(1)
                            if source.isPreset {
                                Text("内置示例").font(.caption2).foregroundColor(.orange)
                            }
                        }
                        Spacer()
                        if sourceManager.activeKey == source.key {
                            Image(systemName: "checkmark.circle.fill").foregroundColor(.accentColor)
                        }
                    }
                    .contentShape(Rectangle())
                    .onTapGesture { sourceManager.setActive(source.key) }
                }
                .onDelete { offsets in
                    for index in offsets {
                        let s = sourceManager.sources[index]
                        sourceManager.removeSource(s)
                    }
                }
            }
            .navigationTitle("影视源")
            .toolbar {
                Button(action: { showAdd = true }) {
                    Image(systemName: "plus")
                }
            }
            .sheet(isPresented: $showAdd) {
                NavigationView {
                    Form {
                        Section(header: Text("粘贴猫源 JSON")) {
                            TextEditor(text: $jsonText)
                                .frame(minHeight: 200)
                        }
                        if let addError = addError {
                            Section { Text(addError).foregroundColor(.red) }
                        }
                        Section {
                            Button("添加") { addSource() }
                        }
                    }
                    .navigationTitle("新增猫源")
                    .toolbar {
                        Button("完成") { showAdd = false }
                    }
                }
            }
        }
        .navigationViewStyle(.stack)
    }

    private func addSource() {
        let trimmed = jsonText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { addError = "内容为空"; return }
        do {
            let data = Data(trimmed.utf8)
            let decoder = JSONDecoder()
            if let array = try? decoder.decode([MaoSource].self, from: data) {
                for s in array { sourceManager.addSource(s) }
                finishAdd()
            } else {
                let single = try decoder.decode(MaoSource.self, from: data)
                sourceManager.addSource(single)
                finishAdd()
            }
        } catch {
            addError = "解析失败：\(error.localizedDescription)\n格式示例：{\"key\":\"mysrc\",\"name\":\"我的源\",\"api\":\"https://域名/api.php/provide/vod\"}"
        }
    }

    private func finishAdd() {
        addError = nil
        jsonText = ""
        showAdd = false
    }
}
