import SwiftUI
import UntitledCore

package struct MusicFeatureView: View {
    @EnvironmentObject private var store: AppStore
    private let feature: MusicFeature

    package init(feature: MusicFeature) { self.feature = feature }

    package var body: some View {
        if let model = feature.workspace(in: store) {
            MusicWorkspace(model: model)
        }
    }
}

private struct MusicWorkspace: View {
    private enum Page: String, CaseIterable {
        case search = "搜索"
        case playlists = "歌单"
    }

    @Bindable var model: MusicModel
    @ViewState private var page = Page.search
    @ViewState private var selectedPlaylistID: UUID?
    @ViewState private var editingPlaylistID: UUID?
    @ViewState private var trackForNewPlaylist: MusicTrack?
    @ViewState private var playlistName = ""
    @ViewState private var showingNameEditor = false
    @ViewState private var playlistToDelete: MusicPlaylist?
    @ViewState private var confirmingDelete = false
    @ViewState private var libraryError: String?

    private var library: MusicLibrary { model.library }
    private var selectedPlaylist: MusicPlaylist? {
        library.playlists.first { $0.id == selectedPlaylistID } ?? library.playlists.first
    }

    var body: some View {
        FeaturePageScaffold {
            FeaturePageHeader(title: FeatureID.music.title, summary: FeatureID.music.subtitle, selection: $page)
        } content: {
            VStack(spacing: 0) {
                FeatureTabContent(page: page) { tab in
                    switch tab {
                    case .search: searchPage
                    case .playlists: playlistPage
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                if let libraryError {
                    HStack(spacing: 8) {
                        Label(libraryError, systemImage: "exclamationmark.circle")
                            .font(.callout)
                        Spacer(minLength: 8)
                        Button("关闭提示", systemImage: "xmark") { self.libraryError = nil }
                            .labelStyle(.iconOnly)
                            .buttonStyle(.borderless)
                    }
                    .padding(.horizontal, PanelLayout.contentInset)
                    .padding(.vertical, 8)
                }
                MusicPlayerBar(playback: model.playback)
            }
        }
        .alert(editingPlaylistID == nil ? "新建歌单" : "重命名歌单", isPresented: $showingNameEditor) {
            TextField("歌单名称", text: $playlistName)
            Button("取消", role: .cancel) {}
            Button("保存", action: savePlaylist)
        }
        .confirmationDialog("删除歌单？", isPresented: $confirmingDelete, titleVisibility: .visible, presenting: playlistToDelete) { list in
            Button("删除「\(list.name)」", role: .destructive) { updateLibrary { try library.delete(list.id) } }
        }
    }

    private var searchPage: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                TextField("搜索歌曲或艺人", text: $model.query)
                    .textFieldStyle(.roundedBorder)
                    .accessibilityIdentifier("music.search.query")
                    .onSubmit { model.search() }
                    .onChange(of: model.query) { _, query in
                        if query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { model.cancelSearch() }
                    }
                Button("搜索", systemImage: "magnifyingglass") { model.search() }
                    .disabled(model.query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                Link("Audius", destination: AudiusMusicSource.homePage)
                    .font(.callout)
                    .help("打开 Audius 音源网站")
            }

            switch model.searchState {
            case .idle:
                ContentUnavailableView("搜索音乐", systemImage: "magnifyingglass", description: Text("输入歌名或艺人，按回车搜索。"))
            case .searching:
                VStack(spacing: 12) {
                    ProgressView("正在搜索 Audius…")
                    Button("取消搜索", action: model.cancelSearch)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            case .results(let tracks):
                if tracks.isEmpty {
                    ContentUnavailableView("没有可播放的结果", systemImage: "music.note", description: Text("试试其他歌名或艺人。"))
                } else {
                    trackList(tracks)
                }
            case .failed(let message):
                ContentUnavailableView("搜索未完成", systemImage: "exclamationmark.circle", description: Text(message))
            }
        }
        .padding(.horizontal, PanelLayout.contentInset)
        .padding(.bottom, 10)
    }

    private var playlistPage: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                if !library.playlists.isEmpty {
                    Picker("歌单", selection: Binding(
                        get: { selectedPlaylist?.id },
                        set: { selectedPlaylistID = $0 }
                    )) {
                        ForEach(library.playlists) { list in Text(list.name).tag(Optional(list.id)) }
                    }
                    .labelsHidden()
                    .accessibilityLabel("选择歌单")
                    .frame(maxWidth: 210)
                }
                Button("新建歌单", systemImage: "plus") { editName() }
                    .disabled(library.loadFailed || library.playlists.count >= MusicLibrary.playlistLimit)
                Spacer(minLength: 0)
                if let list = selectedPlaylist, !library.loadFailed {
                    Button("播放全部", systemImage: "play.fill") {
                        if let first = list.tracks.first { model.playback.play(list.tracks, startingAt: first.id) }
                    }
                    .disabled(list.tracks.isEmpty)
                    Menu("歌单操作", systemImage: "ellipsis.circle") {
                        Button("重命名", systemImage: "pencil") { editName(list) }
                        Button("删除歌单", systemImage: "trash", role: .destructive) {
                            playlistToDelete = list
                            confirmingDelete = true
                        }
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .labelStyle(.iconOnly)
                    .fixedSize()
                }
            }

            if library.loadFailed {
                ContentUnavailableView {
                    Label("无法读取歌单", systemImage: "exclamationmark.circle")
                } description: {
                    Text("检查歌单文件或从备份恢复后重试。")
                } actions: {
                    Button("重新读取", action: library.reload)
                }
            } else if let list = selectedPlaylist {
                if list.tracks.isEmpty {
                    ContentUnavailableView("歌单还是空的", systemImage: "music.note.list", description: Text("在搜索结果里点「加入歌单」。"))
                } else {
                    trackList(list.tracks, in: list.id)
                }
            } else {
                ContentUnavailableView("还没有歌单", systemImage: "music.note.list", description: Text("新建歌单来收藏喜欢的音乐。"))
            }
        }
        .padding(.horizontal, PanelLayout.contentInset)
        .padding(.bottom, 10)
    }

    private func trackList(_ tracks: [MusicTrack], in playlistID: UUID? = nil) -> some View {
        let isCurrentQueue = model.playback.matchesQueue(tracks)
        return ScrollView {
            LazyVStack(spacing: 0) {
                ForEach(tracks) { track in
                    let isCurrent = isCurrentQueue && model.playback.track?.id == track.id
                    let isPlaying = isCurrent && model.playback.isTryingToPlay
                    HStack(spacing: 10) {
                        Button {
                            if isCurrent { model.playback.toggle() }
                            else { model.playback.play(tracks, startingAt: track.id) }
                        } label: {
                            HStack(spacing: 12) {
                                Image(systemName: isPlaying ? "pause.fill" : "play.fill")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(isPlaying ? Color.accentColor : .secondary)
                                    .frame(width: 22)
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(track.title).lineLimit(1)
                                    Text(track.artist).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                                }
                                Spacer(minLength: 8)
                                Text(track.duration > 0 ? musicTime(Double(track.duration)) : "–")
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(Text("\(isPlaying ? "暂停" : "播放") \(track.title)，\(track.artist)"))
                        trackMenu(track, playlistID: playlistID)
                    }
                    .padding(.horizontal, 6)
                    .frame(minHeight: 50)
                    if track.id != tracks.last?.id { Divider().opacity(0.5) }
                }
            }
            .padding(.trailing, 6)
        }
    }

    private func trackMenu(_ track: MusicTrack, playlistID: UUID?) -> some View {
        Menu("歌曲操作", systemImage: "ellipsis.circle") {
            Menu("加入歌单", systemImage: "plus") {
                ForEach(library.playlists) { list in
                    Button(list.name) { updateLibrary { try library.add(track, to: list.id) } }
                        .disabled(list.tracks.contains { $0.id == track.id })
                }
                Button("新建歌单…", systemImage: "plus") { editName(adding: track) }
                    .disabled(library.playlists.count >= MusicLibrary.playlistLimit)
            }
            .disabled(library.loadFailed)
            if let playlistID {
                Button("从歌单移除", systemImage: "minus.circle", role: .destructive) {
                    updateLibrary { try library.remove(track, from: playlistID) }
                }
            }
            if let source = track.sourcePage { Link("在 Audius 查看", destination: source) }
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .labelStyle(.iconOnly)
        .fixedSize()
        .help("加入歌单或查看来源")
        .accessibilityLabel("\(track.title) 的歌曲操作")
    }

    private func editName(_ list: MusicPlaylist? = nil, adding track: MusicTrack? = nil) {
        editingPlaylistID = list?.id
        playlistName = list?.name ?? ""
        trackForNewPlaylist = track
        showingNameEditor = true
    }

    private func savePlaylist() {
        updateLibrary {
            if let editingPlaylistID {
                try library.rename(editingPlaylistID, to: playlistName)
            } else {
                selectedPlaylistID = try library.create(named: playlistName, adding: trackForNewPlaylist)
            }
        }
    }

    private func updateLibrary(_ change: () throws -> Void) {
        do {
            try change()
            libraryError = nil
        } catch {
            libraryError = error.localizedDescription
        }
    }
}

private struct MusicPlayerBar: View {
    let playback: MusicPlayback
    @ViewState private var scrubPosition: Double?

    var body: some View {
        if let track = playback.track {
            VStack(spacing: 8) {
                HStack(spacing: 10) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(track.title).font(.callout.weight(.semibold)).lineLimit(1)
                        Text(status(for: track)).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                    Spacer(minLength: 10)
                    Button("上一首", systemImage: "backward.end.fill") { playback.skip(-1) }
                        .disabled(!playback.hasPrevious)
                    Button(playTitle, systemImage: playSymbol, action: playback.toggle)
                        .buttonStyle(.borderedProminent)
                    Button("下一首", systemImage: "forward.end.fill") { playback.skip(1) }
                        .disabled(!playback.hasNext)
                }
                .labelStyle(.iconOnly)
                HStack(spacing: 8) {
                    Text(musicTime(scrubPosition ?? playback.elapsed))
                    Slider(value: progress, in: 0...max(1, playback.duration), onEditingChanged: scrub) {
                        Text("播放进度")
                    }
                    .controlSize(.small)
                    .disabled(!playback.canSeek)
                    Text(musicTime(playback.duration))
                }
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
            }
            .padding(.horizontal, PanelLayout.contentInset)
            .padding(.vertical, 11)
            .background(.bar)
            .onChange(of: track.id) { _, _ in scrubPosition = nil }
        }
    }

    private func status(for track: MusicTrack) -> String {
        switch playback.phase {
        case .buffering: "正在缓冲…"
        case .failed: "暂时无法播放，可重试或播放下一首。"
        default: track.artist
        }
    }

    private var playTitle: String {
        if playback.phase == .failed { return "重试播放" }
        return playback.isTryingToPlay ? "暂停" : "播放"
    }

    private var playSymbol: String {
        if playback.phase == .failed { return "arrow.clockwise" }
        return playback.isTryingToPlay ? "pause.fill" : "play.fill"
    }

    private var progress: Binding<Double> {
        Binding {
            min(scrubPosition ?? playback.elapsed, max(1, playback.duration))
        } set: { value in
            if scrubPosition != nil { scrubPosition = value }
            else { playback.seek(to: value) }
        }
    }

    private func scrub(_ editing: Bool) {
        if editing {
            scrubPosition = playback.elapsed
        } else if let scrubPosition {
            playback.seek(to: scrubPosition)
            self.scrubPosition = nil
        }
    }
}

private func musicTime(_ value: Double) -> String {
    let seconds = Int(exactly: value.rounded(.down)) ?? 0
    return String(format: "%lld:%02lld", Int64(seconds / 60), Int64(seconds % 60))
}
