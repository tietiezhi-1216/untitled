import SwiftUI
import UniformTypeIdentifiers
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
        case history = "历史"
        case favorites = "收藏"
        case sources = "音源"
    }

    private enum SearchKind: String, CaseIterable { case songs = "歌曲", playlists = "歌单" }

    @Bindable var model: MusicModel
    @ViewState private var page = Page.search
    @ViewState private var searchKind = SearchKind.songs
    @ViewState private var playlist: MusicPlaylist?
    @ViewState private var loadingPlaylist = false
    @ViewState private var importKind: MusicSourceEntry.Kind?
    @ViewState private var removing: MusicSourceEntry?
    @ViewState private var confirmingClear = false

    private var library: MusicLibrary { model.library }

    var body: some View {
        FeaturePageScaffold {
            FeaturePageHeader(title: FeatureID.music.title, summary: FeatureID.music.subtitle, selection: $page)
        } content: {
            VStack(spacing: 0) {
                FeatureTabContent(page: page) { tab in
                    VStack(alignment: .leading, spacing: 12) {
                        switch tab {
                        case .search: searchPage
                        case .history: historyPage
                        case .favorites:
                            if library.favorites.isEmpty {
                                ContentUnavailableView("还没有收藏", systemImage: "star")
                                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                            } else {
                                trackList(library.favorites)
                            }
                        case .sources: sourcesPage
                        }
                    }
                    .padding(.horizontal, PanelLayout.contentInset)
                    .padding(.bottom, 10)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                }
                MusicPlayerBar(playback: model.playback)
            }
        }
        .sheet(item: $importKind) { kind in
            MusicImportSheet(kind: kind) { url, name in model.add(kind, url: url, name: name) }
        }
        .alert("音乐", isPresented: Binding(get: { model.message != nil }, set: { if !$0 { model.message = nil } })) {
            Button("好", role: .cancel) { model.message = nil }
        } message: { Text(model.message ?? "") }
        .confirmationDialog("移除这个音源？", isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
                            titleVisibility: .visible, presenting: removing) { source in
            Button("移除「\(source.name)」", role: .destructive) {
                playlist = nil
                model.remove(source)
            }
        }
        .confirmationDialog("清空播放历史？", isPresented: $confirmingClear, titleVisibility: .visible) {
            Button("清空历史", role: .destructive) { model.perform { try library.clearHistory() } }
        }
    }

    @ViewBuilder private var searchPage: some View {
        if let playlist {
            HStack {
                Button("返回搜索", systemImage: "chevron.left") {
                    self.playlist = nil
                    loadingPlaylist = false
                }
                Text(playlist.name).font(.headline).lineLimit(1)
                Spacer()
                if let first = playlist.tracks.first {
                    Button("播放全部", systemImage: "play.fill") { model.playback.play(playlist.tracks, startingAt: first.id) }
                }
            }
            if loadingPlaylist {
                ProgressView("正在加载歌单…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if playlist.tracks.isEmpty {
                ContentUnavailableView("歌单里没有歌曲", systemImage: "music.note.list")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                trackList(playlist.tracks)
            }
        } else {
            HStack(spacing: 10) {
                TextField("搜索歌曲、艺人或歌单", text: $model.query)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit { model.search() }
                    .onChange(of: model.query) { _, query in
                        if MusicCatalog.trimmed(query) == nil { model.cancelSearch() }
                    }
                if searchKind == .songs {
                    Picker("平台", selection: $model.searchScope) {
                        ForEach(MusicSearchScope.allCases) { scope in
                            Text(scope.title).tag(scope)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 78)
                    .onChange(of: model.searchScope) { _, _ in
                        if MusicCatalog.trimmed(model.query) != nil { model.search() }
                    }
                }
                Button("搜索", systemImage: "magnifyingglass", action: model.search)
                    .disabled(MusicCatalog.trimmed(model.query) == nil)
                Picker("搜索类型", selection: $searchKind) {
                    ForEach(SearchKind.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 118)
            }
            searchResults
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    @ViewBuilder private var searchResults: some View {
        switch model.searchState {
        case .idle:
            ContentUnavailableView("搜索音乐", systemImage: "magnifyingglass", description: Text("输入关键词，按回车搜索。"))
        case .searching:
            ProgressView("正在搜索…")
        case .results(let matches):
            if searchKind == .songs, !matches.songs.isEmpty {
                trackList(matches.songs)
            } else if searchKind == .playlists, !matches.playlists.isEmpty {
                List(matches.playlists) { item in
                    Button {
                        playlist = item
                        if item.id.hasPrefix("online:") {
                            loadingPlaylist = true
                            let targetID = item.id
                            Task {
                                let loaded = await model.loadPlaylist(item)
                                if playlist?.id == targetID {
                                    playlist = loaded
                                    loadingPlaylist = false
                                }
                            }
                        }
                    } label: {
                        HStack {
                            Label(item.name, systemImage: "music.note.list")
                            Spacer()
                            Text("\(item.trackCount ?? item.tracks.count) 首").foregroundStyle(.secondary)
                            Image(systemName: "chevron.right").font(.caption)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .padding(.vertical, 5)
                }
                .listStyle(.plain)
                .scrollContentBackground(.hidden)
            } else {
                ContentUnavailableView("没有匹配的\(searchKind.rawValue)", systemImage: "magnifyingglass")
            }
        case .failed(let message):
            ContentUnavailableView("搜索未完成", systemImage: "exclamationmark.circle", description: Text(message))
        }
    }

    private var historyPage: some View {
        VStack(alignment: .leading, spacing: 10) {
            if library.history.isEmpty {
                ContentUnavailableView("还没有播放历史", systemImage: "clock.arrow.circlepath")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                Button("清空历史", systemImage: "trash") { confirmingClear = true }
                trackList(library.history)
            }
        }
    }

    private var sourcesPage: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Button("添加音源", systemImage: "plus") { importKind = .script }
                    .disabled(model.importing || library.loadFailed)
                Button("添加曲库", systemImage: "music.note.list") { importKind = .catalog }
                    .disabled(model.importing || library.loadFailed)
                Spacer(minLength: 0)
                if model.importing {
                    ProgressView().controlSize(.small).accessibilityLabel("正在添加")
                    Button("取消添加", action: model.cancelImport)
                } else {
                    Picker("优先音质", selection: Binding(
                        get: { library.preferredQuality },
                        set: { model.setPreferredQuality($0) }
                    )) {
                        ForEach(MusicQuality.allCases) { quality in
                            Text(quality.title).tag(quality)
                        }
                    }
                    .frame(width: 170)
                }
            }
            if library.loadFailed {
                ContentUnavailableView {
                    Label("无法读取音乐资料", systemImage: "exclamationmark.circle")
                } description: {
                    Text("检查音乐资料文件后重试。")
                } actions: {
                    Button("重新读取", action: library.reload)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if library.sources.isEmpty {
                ContentUnavailableView("还没有音源", systemImage: "waveform", description: Text("添加洛雪 JS 音源并单选启用；可按需添加本地曲库。"))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                let selectedID = library.selectedScript?.id
                List {
                    if !library.scriptSources.isEmpty {
                        Section("洛雪音源（单选）") {
                            ForEach(library.scriptSources) { source in
                                let active = source.id == selectedID
                                HStack(spacing: 10) {
                                    Button {
                                        model.selectScript(source)
                                    } label: {
                                        HStack(spacing: 10) {
                                            Image(systemName: active ? "checkmark.circle.fill" : "circle")
                                                .foregroundStyle(active ? Color.accentColor : Color.secondary)
                                                .frame(width: 22)
                                            VStack(alignment: .leading, spacing: 3) {
                                                HStack(spacing: 6) {
                                                    Text(source.name).lineLimit(1)
                                                    if let version = source.version, !version.isEmpty {
                                                        Text(version).font(.caption).foregroundStyle(.secondary)
                                                    }
                                                    if active {
                                                        Text(model.activeSourceState.label)
                                                            .font(.caption)
                                                            .foregroundStyle(activeStateColor)
                                                    }
                                                }
                                                Text(sourceSubtitle(for: source))
                                                    .font(.caption)
                                                    .foregroundStyle(.secondary)
                                                    .lineLimit(1)
                                            }
                                            Spacer(minLength: 8)
                                        }
                                        .contentShape(Rectangle())
                                    }
                                    .buttonStyle(.plain)
                                    Button("移除音源", systemImage: "trash") { removing = source }
                                        .labelStyle(.iconOnly)
                                        .buttonStyle(.borderless)
                                        .help("移除「\(source.name)」")
                                }
                                .padding(.vertical, 5)
                            }
                        }
                    }
                    if !library.catalogSources.isEmpty {
                        Section("本地曲库") {
                            ForEach(library.catalogSources) { source in
                                HStack(spacing: 10) {
                                    Image(systemName: "music.note.list").frame(width: 22).foregroundStyle(.secondary)
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text(source.name).lineLimit(1)
                                        Text("曲库").font(.caption).foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    Button("移除曲库", systemImage: "trash") { removing = source }
                                        .labelStyle(.iconOnly)
                                        .buttonStyle(.borderless)
                                        .help("移除「\(source.name)」")
                                }
                                .padding(.vertical, 5)
                            }
                        }
                    }
                }
                .listStyle(.plain)
                .scrollContentBackground(.hidden)
            }
        }
    }

    private var activeStateColor: Color {
        switch model.activeSourceState {
        case .ready: .green
        case .failed: .red
        default: .secondary
        }
    }

    private func sourceSubtitle(for source: MusicSourceEntry) -> String {
        let ordered = MusicPlatform.allCases.filter { source.platforms[$0.rawValue] != nil }.map(\.label)
        var parts: [String] = []
        if !ordered.isEmpty { parts.append(ordered.joined(separator: " / ")) }
        if let author = source.author, !author.isEmpty { parts.append(author) }
        return parts.isEmpty ? source.kind.title : parts.joined(separator: " · ")
    }

    private func trackList(_ tracks: [MusicTrack]) -> some View {
        let sameQueue = model.playback.matchesQueue(tracks)
        let favorites = library.favoriteIDs
        return List(tracks) { track in
            let current = sameQueue && model.playback.track?.id == track.id
            let playing = current && model.playback.isTryingToPlay
            let favorite = favorites.contains(track.id)
            HStack(spacing: 12) {
                Button {
                    if current { model.playback.toggle() }
                    else { model.playback.play(tracks, startingAt: track.id) }
                } label: {
                    HStack(spacing: 10) {
                        Image(systemName: playing ? "pause.fill" : "play.fill").frame(width: 22)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(track.title).lineLimit(1)
                            HStack(spacing: 6) {
                                if let badge = MusicPlatform.displayName(for: track.platform) {
                                    Text(badge)
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                                Text(track.artist).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                            }
                        }
                        Spacer(minLength: 8)
                        if track.duration > 0 {
                            Text(musicTime(Double(track.duration))).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("\(playing ? "暂停" : "播放") \(track.title)")
                Button(favorite ? "取消收藏" : "收藏", systemImage: favorite ? "star.fill" : "star") {
                    model.perform { try library.toggleFavorite(track) }
                }
                .labelStyle(.iconOnly)
                .buttonStyle(.borderless)
            }
            .padding(.vertical, 6)
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
    }
}

private struct MusicImportSheet: View {
    let kind: MusicSourceEntry.Kind
    let accept: (URL, String) -> Void
    @Environment(\.dismiss) private var dismiss
    @ViewState private var name = ""
    @ViewState private var address = ""
    @ViewState private var choosingFile = false
    @ViewState private var problem: String?

    private var remoteURL: URL? {
        guard let text = MusicCatalog.trimmed(address), let url = URL(string: text), MusicCatalog.isHTTPS(url) else { return nil }
        return url
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(kind == .script ? "添加洛雪音源" : "添加曲库").font(.title3.weight(.semibold))
            Text(kind == .script ? "选择洛雪 JS 文件，或粘贴脚本的 HTTPS 链接。" : "选择洛雪歌单备份或曲库 JSON，也可以粘贴文件的 HTTPS 链接。")
                .font(.callout).foregroundStyle(.secondary)
            TextField("名称（可选）", text: $name)
            TextField("HTTPS 链接", text: $address)
            if let problem { Text(problem).foregroundStyle(.secondary).font(.callout) }
            HStack {
                Button("选择文件…") { choosingFile = true }
                Spacer()
                Button("取消", role: .cancel) { dismiss() }
                Button("添加") { if let remoteURL { finish(remoteURL) } }.disabled(remoteURL == nil)
                    .keyboardShortcut(.defaultAction)
            }
        }
        .textFieldStyle(.roundedBorder)
        .padding(20)
        .frame(width: 430)
        .fileImporter(isPresented: $choosingFile, allowedContentTypes: kind == .script
                      ? [UTType(filenameExtension: "js") ?? .data] : [.json, UTType(filenameExtension: "lxmc") ?? .data]) { result in
            switch result {
            case .success(let url): finish(url)
            case .failure(let error): problem = error.localizedDescription
            }
        }
    }

    private func finish(_ url: URL) {
        accept(url, name)
        dismiss()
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
                        Text(status(for: track)).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                    }
                    Spacer(minLength: 10)
                    Button(playback.mode.title, systemImage: playback.mode.symbol) { playback.cycleMode() }
                        .buttonStyle(.borderless)
                        .help(playback.mode.title)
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
        case .buffering: return "正在准备播放…"
        case .failed: return playback.failureMessage ?? "暂时无法播放，请重试。"
        default:
            if let note = playback.statusNote, !note.isEmpty {
                return track.artist.isEmpty ? note : "\(track.artist) · \(note)"
            }
            return track.artist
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
