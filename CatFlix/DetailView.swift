import SwiftUI
import AVKit

struct DetailView: View {
    let item: VideoItem
    @EnvironmentObject var sourceManager: SourceManager
    @State private var detail: VodDetail?
    @State private var groups: [PlayGroup] = []
    @State private var isLoading = true
    @State private var errorMessage: String?
    @State private var selectedEpisode: PlayEpisode?
    @State private var showPlayer = false

    var body: some View {
        ScrollView {
            if isLoading && detail == nil {
                ProgressView().padding()
            } else if let errorMessage = errorMessage, detail == nil {
                Text(errorMessage).foregroundColor(.red).padding()
            } else if let detail = detail {
                VStack(alignment: .leading, spacing: 12) {
                    HStack(alignment: .top, spacing: 12) {
                        AsyncImage(url: URL(string: detail.vod_pic)) { phase in
                            if case .success(let img) = phase {
                                img.resizable().scaledToFill()
                            } else {
                                Color(.systemGray4)
                            }
                        }
                        .frame(width: 110, height: 160)
                        .clipped()
                        .cornerRadius(8)

                        VStack(alignment: .leading, spacing: 4) {
                            Text(detail.vod_name).font(.headline)
                            if let year = detail.vod_year, !year.isEmpty {
                                Text("年份：\(year)").font(.caption).foregroundColor(.secondary)
                            }
                            if let type = detail.type_name, !type.isEmpty {
                                Text("类型：\(type)").font(.caption).foregroundColor(.secondary)
                            }
                        }
                    }

                    if let content = detail.vod_content, !content.isEmpty {
                        Text(content).font(.footnote).foregroundColor(.secondary)
                    }

                    if !groups.isEmpty {
                        ForEach(groups) { group in
                            VStack(alignment: .leading, spacing: 6) {
                                Text(group.name).font(.subheadline).bold()
                                LazyVGrid(columns: [GridItem(.adaptive(minimum: 72))], spacing: 8) {
                                    ForEach(group.episodes) { ep in
                                        Button(action: { play(ep) }) {
                                            Text(ep.name)
                                                .font(.caption)
                                                .frame(maxWidth: .infinity)
                                                .padding(.vertical, 6)
                                                .background(Color(.systemGray5))
                                                .cornerRadius(8)
                                        }
                                    }
                                }
                            }
                        }
                    } else {
                        Text("该资源暂无播放地址").foregroundColor(.secondary).padding()
                    }
                }
                .padding()
            }
        }
        .navigationTitle(item.vod_name)
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { load() }
        .fullScreenCover(isPresented: $showPlayer) {
            playerSheet
        }
    }

    private var playerSheet: some View {
        ZStack {
            if let ep = selectedEpisode, let url = URL(string: ep.url) {
                PlayerView(url: url)
            }
            VStack {
                HStack {
                    Spacer()
                    Button(action: { showPlayer = false }) {
                        Image(systemName: "xmark.circle.fill")
                            .resizable()
                            .frame(width: 36, height: 36)
                            .foregroundColor(.white)
                            .background(Color.black.opacity(0.4))
                            .clipShape(Circle())
                    }
                    .padding()
                }
                Spacer()
            }
        }
        .background(Color.black)
        .ignoresSafeArea()
    }

    private func play(_ ep: PlayEpisode) {
        selectedEpisode = ep
        showPlayer = true
    }

    private func load() {
        guard let source = sourceManager.active else { return }
        Task {
            do {
                if let d = try await ApiService.fetchDetail(source: source, id: item.vod_id) {
                    let parsed = parsePlayUrl(d.vod_play_url ?? "")
                    await MainActor.run {
                        detail = d
                        groups = parsed
                        isLoading = false
                    }
                } else {
                    await MainActor.run {
                        isLoading = false
                        errorMessage = "未获取到详情"
                    }
                }
            } catch {
                await MainActor.run {
                    isLoading = false
                    errorMessage = "加载失败：\(error.localizedDescription)"
                }
            }
        }
    }
}
