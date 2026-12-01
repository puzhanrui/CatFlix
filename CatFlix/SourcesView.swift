import SwiftUI

struct SourcesView: View {
    @EnvironmentObject var sourceManager: SourceManager
    @Environment(\.presentationMode) private var presentationMode

    @State private var showAdd = false
    @State private var addMode = 0
    @State private var jsonText = ""
    @State private var urlText = ""
    @State private var addError: String?
    @State private var isBusy = false

    private let modes = ["粘贴 JSON", "单个地址", "订阅地址"]

    var body: some View {
        ZStack(alignment: .top) {
            AppTheme.pageBackground
                .ignoresSafeArea()

            VStack(spacing: 0) {
                header
                list
            }
            .padding(.top, 54)
        }
        .sheet(isPresented: $showAdd) {
            addSheet
        }
    }

    private var header: some View {
        HStack {
            Button {
                presentationMode.wrappedValue.dismiss()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundColor(AppTheme.ink)
                    .frame(width: 40, height: 40)
                    .background(AppTheme.cardFill)
                    .clipShape(Circle())
            }
            .buttonStyle(PlainButtonStyle())

            VStack(alignment: .leading, spacing: 2) {
                Text("播放源")
                    .font(.headline)
                    .foregroundColor(AppTheme.ink)
                Text("点击切换，自定义源可点垃圾箱删除")
                    .font(.caption2)
                    .foregroundColor(AppTheme.secondary)
            }

            Spacer()

            Button {
                addError = nil
                showAdd = true
            } label: {
                Image(systemName: "plus")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundColor(.white)
                    .frame(width: 40, height: 40)
                    .background(AppTheme.coolGradient())
                    .clipShape(Circle())
            }
            .buttonStyle(PlainButtonStyle())
        }
        .padding(.horizontal, 18)
        .padding(.bottom, 12)
    }

    private var list: some View {
        ScrollView(.vertical, showsIndicators: false) {
            LazyVStack(spacing: 10) {
                ForEach(sourceManager.sources) { source in
                    HStack(spacing: 12) {
                        Image(systemName: source.isJSSource ? "doc.text" : "link")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundColor(source.isJSSource ? AppTheme.pink : AppTheme.accent)
                            .frame(width: 36, height: 36)
                            .background(
                                (source.isJSSource ? AppTheme.pink : AppTheme.accent)
                                    .opacity(0.12)
                            )
                            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))

                        VStack(alignment: .leading, spacing: 3) {
                            Text(source.name)
                                .font(.subheadline.weight(.semibold))
                                .foregroundColor(AppTheme.ink)
                                .lineLimit(1)
                            Text(source.api)
                                .font(.caption2)
                                .foregroundColor(AppTheme.secondary)
                                .lineLimit(1)
                        }

                        Spacer()

                        if !source.isPreset {
                            Button {
                                sourceManager.removeSource(source)
                            } label: {
                                Image(systemName: "trash")
                                    .font(.caption)
                                    .foregroundColor(AppTheme.secondary)
                                    .frame(width: 30, height: 30)
                                    .background(AppTheme.chipFill)
                                    .clipShape(Circle())
                            }
                            .buttonStyle(PlainButtonStyle())
                        }

                        if sourceManager.activeKey == source.key {
                            Image(systemName: "checkmark.circle.fill")
                                .foregroundColor(AppTheme.green)
                        }
                    }
                    .padding(14)
                    .background(
                        RoundedRectangle(cornerRadius: 18, style: .continuous)
                            .fill(AppTheme.cardFill)
                    )
                    .contentShape(Rectangle())
                    .onTapGesture {
                        // 配置站点不参与激活（与 HomeView.sourceRow 同一判定），
                        // 它的入口在首页顶部源菜单里点击后打开配置 WebView。
                        guard !source.isConfigSite else { return }
                        sourceManager.setActive(source.key)
                        JSManager.shared.clearCache()
                    }
                }

                Text("猫源格式：苹果CMS v10 接口，或 CatVod/drpy JS 脚本（.js / .js.md5）。")
                    .font(.caption2)
                    .foregroundColor(AppTheme.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 36)
                    .padding(.top, 8)
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 30)
        }
    }

    private var addSheet: some View {
        ZStack(alignment: .top) {
            AppTheme.pageBackground
                .ignoresSafeArea()

            VStack(spacing: 14) {
                HStack {
                    Text("添加播放源")
                        .font(.headline)
                        .foregroundColor(AppTheme.ink)
                    Spacer()
                    Button {
                        showAdd = false
                    } label: {
                        Image(systemName: "xmark")
                            .foregroundColor(AppTheme.secondary)
                    }
                }

                Picker("方式", selection: $addMode) {
                    ForEach(Array(modes.enumerated()), id: \.offset) { index, mode in
                        Text(mode).tag(index)
                    }
                }
                .pickerStyle(SegmentedPickerStyle())

                VStack(alignment: .leading, spacing: 8) {
                    switch addMode {
                    case 0:
                        Text("粘贴猫源 JSON（单个对象或数组）")
                            .font(.caption)
                            .foregroundColor(AppTheme.secondary)
                        TextEditor(text: $jsonText)
                            .frame(minHeight: 180)
                            .padding(10)
                            .background(AppTheme.chipFill)
                            .cornerRadius(14)
                    case 1:
                        Text("输入 .js / .js.md5 或 api.php/provide/vod 地址")
                            .font(.caption)
                            .foregroundColor(AppTheme.secondary)
                        TextField("https://...", text: $urlText)
                            .textFieldStyle(RoundedBorderTextFieldStyle())
                            .autocapitalization(.none)
                            .disableAutocorrection(true)
                    default:
                        Text("输入返回猫源 JSON 数组的订阅地址")
                            .font(.caption)
                            .foregroundColor(AppTheme.secondary)
                        TextField("https://.../cat.json", text: $urlText)
                            .textFieldStyle(RoundedBorderTextFieldStyle())
                            .autocapitalization(.none)
                            .disableAutocorrection(true)
                    }

                    if let error = addError {
                        Text(error)
                            .font(.caption)
                            .foregroundColor(.red)
                    }
                }

                Button {
                    Task { await submit() }
                } label: {
                    HStack {
                        if isBusy { ProgressView().tint(.white) }
                        Text(isBusy ? "处理中…" : "添加")
                            .font(.subheadline.weight(.semibold))
                    }
                    .foregroundColor(.white)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 13)
                    .background(AppTheme.coolGradient())
                    .cornerRadius(18)
                }
                .buttonStyle(PlainButtonStyle())
                .disabled(isBusy)

                Spacer()
            }
            .padding(20)
            .padding(.top, 24)
        }
    }

    private func submit() async {
        addError = nil
        isBusy = true
        defer { isBusy = false }

        do {
            switch addMode {
            case 0:
                let sources = try SourceManager.parseSources(from: jsonText)
                guard !sources.isEmpty else {
                    addError = "没有解析到有效猫源"
                    return
                }
                apply(sources)
            case 1:
                guard let source = SourceManager.source(fromAPIURL: urlText) else {
                    addError = "无法识别这个地址，请确认是 .js / .js.md5 或苹果CMS 接口"
                    return
                }
                apply([source])
            default:
                let sources = try await SourceManager.fetchSubscription(from: urlText)
                guard !sources.isEmpty else {
                    addError = "订阅里没有猫源"
                    return
                }
                apply(sources)
            }
        } catch {
            addError = error.localizedDescription
        }
    }

    private func apply(_ sources: [MaoSource]) {
        for source in sources {
            sourceManager.addSource(source)
        }
        if sourceManager.activeKey.isEmpty {
            sourceManager.setActive(sources.first?.key ?? "")
        }
        jsonText = ""
        urlText = ""
        addError = nil
        showAdd = false
    }
}
