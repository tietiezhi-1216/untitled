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
    private enum HistoryKind: String, CaseIterable { case songs = "歌曲", playlists = "歌单" }
    private enum PlaylistOrigin { case search, history }

    @Bindable var model: MusicModel
    @ViewState private var page = Page.search
    @ViewState private var searchKind = SearchKind.songs
    @ViewState private var historyKind = HistoryKind.songs
    @ViewState private var searchPlaylist: MusicPlaylist?
    @ViewState private var loadingSearchPlaylist = false
    @ViewState private var searchPlaylistTask: Task<Void, Never>?
    @ViewState private var historyPlaylist: MusicPlaylist?
    @ViewState private var loadingHistoryPlaylist = false
    @ViewState private var historyPlaylistTask: Task<Void, Never>?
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
                    VStack(alignment: .leading, spacing: 10) {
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
                closePlaylist(in: .search)
                closePlaylist(in: .history)
                model.remove(source)
            }
        }
        .confirmationDialog(historyKind == .songs ? "清空歌曲播放历史？" : "清空歌单浏览历史？",
                            isPresented: $confirmingClear, titleVisibility: .visible) {
            Button(historyKind == .songs ? "清空歌曲历史" : "清空歌单历史", role: .destructive) {
                if historyKind == .songs {
                    model.perform { try library.clearHistory() }
                } else {
                    closePlaylist(in: .history)
                    model.perform { try library.clearPlaylistHistory() }
                }
            }
        }
        .onDisappear {
            searchPlaylistTask?.cancel()
            historyPlaylistTask?.cancel()
        }
    }

    @ViewBuilder private var searchPage: some View {
        if let playlist = searchPlaylist {
            playlistDetailView(playlist, loading: loadingSearchPlaylist, backTitle: "返回搜索") {
                closePlaylist(in: .search)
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
                    .panelGlassButton(capsule: true)
                    .disabled(MusicCatalog.trimmed(model.query) == nil)
                Picker("搜索类型", selection: $searchKind) {
                    ForEach(SearchKind.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 118)
            }
            .padding(.horizontal, PanelLayout.contentInset)
            searchResults
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    @ViewBuilder private var searchResults: some View {
        switch model.searchState {
        case .idle:
            discoverView
        case .searching:
            ProgressView("正在搜索…")
        case .results(let matches):
            if searchKind == .songs, !matches.songs.isEmpty {
                trackList(matches.songs)
            } else if searchKind == .playlists, !matches.playlists.isEmpty {
                PanelGalleryScroll(leadingInset: PanelLayout.contentInset, trailingInset: PanelLayout.contentInset) {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(Array(matches.playlists.enumerated()), id: \.element.id) { index, item in
                            MusicPlaylistRow(item: item) {
                                openPlaylist(item, in: .search)
                            }
                            if index + 1 < matches.playlists.count {
                                Divider().opacity(0.35).padding(.horizontal, 10)
                            }
                        }
                    }
                    .padding(.bottom, 8)
                }
            } else {
                ContentUnavailableView("没有匹配的\(searchKind.rawValue)", systemImage: "magnifyingglass")
            }
        case .failed(let message):
            ContentUnavailableView("搜索未完成", systemImage: "exclamationmark.circle", description: Text(message))
        }
    }

    private var discoverView: some View {
        let gridColumns = [
            GridItem(.flexible(), spacing: 10),
            GridItem(.flexible(), spacing: 10),
        ]
        return PanelGalleryScroll(leadingInset: PanelLayout.contentInset, trailingInset: PanelLayout.contentInset) {
            VStack(alignment: .leading, spacing: 18) {
                if !model.toplists.isEmpty {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack(spacing: 8) {
                            Text("官方榜单")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.secondary)
                                .accessibilityAddTraits(.isHeader)
                            Spacer()
                            if !model.loadingDiscover {
                                Button("刷新推荐", systemImage: "arrow.clockwise", action: model.reloadDiscover)
                                    .labelStyle(.iconOnly)
                                    .buttonStyle(.borderless)
                                    .foregroundStyle(.secondary)
                                    .help("刷新榜单与推荐歌单")
                            }
                        }
                        LazyVGrid(columns: gridColumns, spacing: 10) {
                            ForEach(Array(model.toplists.enumerated()), id: \.element.id) { index, chart in
                                MusicChartCard(index: index, item: chart) {
                                    openPlaylist(chart, in: .search)
                                }
                            }
                        }
                    }
                }

                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 8) {
                        Text("推荐歌单")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .accessibilityAddTraits(.isHeader)
                        Spacer()
                        if model.loadingDiscover {
                            ProgressView()
                                .controlSize(.small)
                                .accessibilityLabel("正在加载推荐歌单")
                        } else if model.toplists.isEmpty {
                            Button("刷新推荐", systemImage: "arrow.clockwise", action: model.reloadDiscover)
                                .labelStyle(.iconOnly)
                                .buttonStyle(.borderless)
                                .foregroundStyle(.secondary)
                                .help("刷新推荐歌单")
                        }
                    }

                    MusicChipFlowLayout(horizontalSpacing: 6, verticalSpacing: 6) {
                        ForEach(MusicPlaylistCategory.allCases) { category in
                            MusicCategoryChip(
                                title: category.title,
                                selected: model.selectedPlaylistCategory == category
                            ) {
                                model.selectPlaylistCategory(category)
                            }
                        }
                    }

                    if model.loadingDiscover && model.recommendedPlaylists.isEmpty {
                        HStack {
                            Spacer()
                            ProgressView("正在加载推荐歌单…")
                            Spacer()
                        }
                        .padding(.vertical, 36)
                    } else if model.discoverFailed && model.recommendedPlaylists.isEmpty {
                        VStack(spacing: 10) {
                            Text("暂时无法加载推荐歌单")
                                .font(.callout)
                                .foregroundStyle(.secondary)
                            Button("重新加载", systemImage: "arrow.clockwise", action: model.reloadDiscover)
                                .panelGlassButton(capsule: true)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 32)
                    } else if model.recommendedPlaylists.isEmpty {
                        Text("暂无推荐歌单，可直接输入关键词搜索。")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 28)
                    } else {
                        LazyVGrid(columns: gridColumns, spacing: 10) {
                            ForEach(model.recommendedPlaylists) { item in
                                MusicDiscoverPlaylistCard(item: item) {
                                    openPlaylist(item, in: .search)
                                }
                            }
                        }
                    }
                }
            }
            .padding(.top, 4)
            .padding(.bottom, 12)
        }
        .task { model.loadDiscoverIfNeeded() }
    }

    @ViewBuilder private var historyPage: some View {
        if historyKind == .playlists, let playlist = historyPlaylist {
            playlistDetailView(playlist, loading: loadingHistoryPlaylist, backTitle: "返回历史") {
                closePlaylist(in: .history)
            }
        } else {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 10) {
                    Picker("历史类型", selection: $historyKind) {
                        ForEach(HistoryKind.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(width: 136)
                    Spacer()
                    if (historyKind == .songs && !library.history.isEmpty)
                        || (historyKind == .playlists && !library.playlistHistory.isEmpty) {
                        Button("清空历史", systemImage: "trash") { confirmingClear = true }
                            .panelGlassButton(capsule: true)
                    }
                }
                .padding(.horizontal, PanelLayout.contentInset)

                switch historyKind {
                case .songs:
                    if library.history.isEmpty {
                        ContentUnavailableView("还没有播放历史", systemImage: "clock.arrow.circlepath")
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else {
                        trackList(library.history)
                    }
                case .playlists:
                    if library.playlistHistory.isEmpty {
                        ContentUnavailableView(
                            "还没有歌单历史",
                            systemImage: "music.note.list",
                            description: Text("打开或播放过的歌单会自动记录在这里。")
                        )
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else {
                        PanelGalleryScroll(leadingInset: PanelLayout.contentInset, trailingInset: PanelLayout.contentInset) {
                            LazyVStack(alignment: .leading, spacing: 0) {
                                ForEach(Array(library.playlistHistory.enumerated()), id: \.element.id) { index, entry in
                                    MusicPlaylistRow(item: entry.asPlaylist) {
                                        openPlaylist(entry.asPlaylist, in: .history)
                                    }
                                    if index + 1 < library.playlistHistory.count {
                                        Divider().opacity(0.35).padding(.horizontal, 10)
                                    }
                                }
                            }
                            .padding(.bottom, 8)
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func playlistDetailView(
        _ playlist: MusicPlaylist,
        loading: Bool,
        backTitle: String,
        onBack: @escaping () -> Void
    ) -> some View {
        HStack(spacing: 10) {
            Button(backTitle, systemImage: "chevron.left", action: onBack)
                .panelGlassButton(capsule: true)
            Text(playlist.name).font(.headline).lineLimit(1)
            Spacer(minLength: 8)
            if let first = playlist.tracks.first {
                Button("播放全部", systemImage: "play.fill") { model.playback.play(playlist.tracks, startingAt: first.id) }
                    .panelGlassButton(capsule: true)
            }
        }
        .padding(.horizontal, PanelLayout.contentInset)
        if loading {
            ProgressView("正在加载歌单…")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if playlist.tracks.isEmpty {
            ContentUnavailableView("歌单里没有歌曲", systemImage: "music.note.list")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            trackList(playlist.tracks)
        }
    }

    private func openPlaylist(_ item: MusicPlaylist, in origin: PlaylistOrigin) {
        model.recordPlaylistOpened(item)
        let targetID = item.id
        switch origin {
        case .search:
            searchPlaylistTask?.cancel()
            searchPlaylist = item
            if item.tracks.isEmpty {
                loadingSearchPlaylist = true
                searchPlaylistTask = Task {
                    let loaded = await model.loadPlaylist(item)
                    guard !Task.isCancelled, searchPlaylist?.id == targetID else { return }
                    searchPlaylist = loaded
                    loadingSearchPlaylist = false
                    model.recordPlaylistOpened(loaded)
                }
            } else {
                loadingSearchPlaylist = false
            }
        case .history:
            historyPlaylistTask?.cancel()
            historyPlaylist = item
            if item.tracks.isEmpty {
                loadingHistoryPlaylist = true
                historyPlaylistTask = Task {
                    let loaded = await model.loadPlaylist(item)
                    guard !Task.isCancelled, historyPlaylist?.id == targetID else { return }
                    historyPlaylist = loaded
                    loadingHistoryPlaylist = false
                    model.recordPlaylistOpened(loaded)
                }
            } else {
                loadingHistoryPlaylist = false
            }
        }
    }

    private func closePlaylist(in origin: PlaylistOrigin) {
        switch origin {
        case .search:
            searchPlaylistTask?.cancel()
            searchPlaylistTask = nil
            searchPlaylist = nil
            loadingSearchPlaylist = false
        case .history:
            historyPlaylistTask?.cancel()
            historyPlaylistTask = nil
            historyPlaylist = nil
            loadingHistoryPlaylist = false
        }
    }

    private var sourcesPage: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Button("添加音源", systemImage: "plus") { importKind = .script }
                    .panelGlassButton(capsule: true)
                    .disabled(model.importing || library.loadFailed)
                Button("添加曲库", systemImage: "music.note.list") { importKind = .catalog }
                    .panelGlassButton(capsule: true)
                    .disabled(model.importing || library.loadFailed)
                Spacer(minLength: 0)
                if model.importing {
                    ProgressView().controlSize(.small).accessibilityLabel("正在添加")
                    Button("取消添加", action: model.cancelImport)
                        .panelGlassButton(capsule: true)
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
            .padding(.horizontal, PanelLayout.contentInset)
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
                PanelGalleryScroll(leadingInset: PanelLayout.contentInset, trailingInset: PanelLayout.contentInset) {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        if !library.scriptSources.isEmpty {
                            sectionHeading("洛雪音源（单选）")
                            ForEach(Array(library.scriptSources.enumerated()), id: \.element.id) { index, source in
                                let active = source.id == selectedID
                                MusicSourceRow(
                                    source: source,
                                    active: active,
                                    stateLabel: active ? model.activeSourceState.label : nil,
                                    stateColor: activeStateColor,
                                    subtitle: sourceSubtitle(for: source),
                                    onSelect: { model.selectScript(source) },
                                    onRemove: { removing = source }
                                )
                                if index + 1 < library.scriptSources.count {
                                    Divider().opacity(0.35).padding(.horizontal, 10)
                                }
                            }
                        }
                        if !library.catalogSources.isEmpty {
                            sectionHeading("本地曲库")
                                .padding(.top, library.scriptSources.isEmpty ? 0 : 14)
                            ForEach(Array(library.catalogSources.enumerated()), id: \.element.id) { index, source in
                                MusicCatalogRow(source: source, onRemove: { removing = source })
                                if index + 1 < library.catalogSources.count {
                                    Divider().opacity(0.35).padding(.horizontal, 10)
                                }
                            }
                        }
                    }
                    .padding(.bottom, 8)
                }
            }
        }
    }

    private func sectionHeading(_ title: String) -> some View {
        Text(title)
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 10)
            .padding(.top, 4)
            .padding(.bottom, 6)
            .accessibilityAddTraits(.isHeader)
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
        return PanelGalleryScroll(leadingInset: PanelLayout.contentInset, trailingInset: PanelLayout.contentInset) {
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(Array(tracks.enumerated()), id: \.element.id) { index, track in
                    let current = sameQueue && model.playback.track?.id == track.id
                    let playing = current && model.playback.isTryingToPlay
                    let favorite = favorites.contains(track.id)
                    MusicTrackRow(
                        track: track,
                        current: current,
                        playing: playing,
                        favorite: favorite,
                        onPlay: {
                            if current { model.playback.toggle() }
                            else { model.playback.play(tracks, startingAt: track.id) }
                        },
                        onToggleFavorite: {
                            model.perform { try library.toggleFavorite(track) }
                        }
                    )
                    if index + 1 < tracks.count {
                        Divider().opacity(0.35).padding(.horizontal, 10)
                    }
                }
            }
            .padding(.bottom, 8)
        }
    }
}

private struct MusicTrackRow: View {
    let track: MusicTrack
    let current: Bool
    let playing: Bool
    let favorite: Bool
    let onPlay: () -> Void
    let onToggleFavorite: () -> Void
    @ViewState private var hovered = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)
        HStack(spacing: 10) {
            Button(action: onPlay) {
                HStack(spacing: 10) {
                    Image(systemName: playing ? "pause.fill" : "play.fill")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(current ? Color.accentColor : Color.secondary)
                        .frame(width: 22)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(track.title)
                            .font(.body.weight(current ? .semibold : .regular))
                            .foregroundStyle(current ? Color.accentColor : Color.primary)
                            .lineLimit(1)
                        HStack(spacing: 6) {
                            if let badge = MusicPlatform.displayName(for: track.platform) {
                                Text(badge)
                                    .font(.caption2.weight(.medium))
                                    .foregroundStyle(.secondary)
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 1)
                                    .background(.primary.opacity(0.09), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
                            }
                            Text(track.artist)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                    Spacer(minLength: 8)
                    if track.duration > 0 {
                        Text(musicTime(Double(track.duration)))
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("\(playing ? "暂停" : "播放") \(track.title)")

            Button(favorite ? "取消收藏" : "收藏", systemImage: favorite ? "star.fill" : "star", action: onToggleFavorite)
                .labelStyle(.iconOnly)
                .buttonStyle(.borderless)
                .foregroundStyle(favorite ? Color.orange : Color.secondary)
                .frame(width: 26, height: 26)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(rowFill, in: shape)
        .onHover { hovered = $0 }
    }

    private var rowFill: Color {
        if current { return Color.accentColor.opacity(0.14) }
        if hovered { return Color.primary.opacity(0.065) }
        return .clear
    }
}

private struct MusicPlaylistRow: View {
    let item: MusicPlaylist
    let action: () -> Void
    @ViewState private var hovered = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)
        Button(action: action) {
            HStack(spacing: 10) {
                Image(systemName: "music.note.list")
                    .foregroundStyle(.secondary)
                    .frame(width: 22)
                VStack(alignment: .leading, spacing: 2) {
                    Text(item.name).lineLimit(1)
                    if let subtitle = item.subtitle, !subtitle.isEmpty {
                        Text(subtitle)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 8)
                if let count = item.trackCount ?? (item.tracks.isEmpty ? nil : item.tracks.count) {
                    Text("\(count) 首")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                Image(systemName: "chevron.right")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 9)
            .contentShape(Rectangle())
            .background(hovered ? Color.primary.opacity(0.065) : .clear, in: shape)
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
    }
}

private struct MusicChartCard: View {
    let index: Int
    let item: MusicPlaylist
    let action: () -> Void
    @Environment(\.colorSchemeContrast) private var contrast
    @ViewState private var hovered = false

    private var accent: (symbol: String, tint: Color) {
        switch index % 4 {
        case 0: ("flame.fill", .orange)
        case 1: ("sparkles", .blue)
        case 2: ("music.mic", .purple)
        default: ("chart.bar.fill", .pink)
        }
    }

    private var metaText: String {
        var parts: [String] = []
        if let subtitle = item.subtitle, !subtitle.isEmpty { parts.append(subtitle) }
        if let count = item.trackCount, count > 0 { parts.append("\(count) 首") }
        return parts.joined(separator: " · ")
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
        Button(action: action) {
            HStack(spacing: 10) {
                PanelSymbolBadge(symbol: accent.symbol, tint: accent.tint, size: 34)
                VStack(alignment: .leading, spacing: 2) {
                    Text(item.name)
                        .font(.callout.weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    if !metaText.isEmpty {
                        Text(metaText)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 4)
                Image(systemName: "chevron.right")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .contentShape(shape)
            .background(Color.primary.opacity(hovered ? 0.11 : 0.055), in: shape)
            .overlay {
                shape.strokeBorder(
                    Color.primary.opacity(contrast == .increased ? 0.28 : (hovered ? 0.18 : 0.09)),
                    lineWidth: 0.75
                )
                .allowsHitTesting(false)
            }
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
    }
}

private struct MusicCategoryChip: View {
    let title: String
    let selected: Bool
    let action: () -> Void
    @Environment(\.colorSchemeContrast) private var contrast
    @ViewState private var hovered = false

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.caption.weight(selected ? .semibold : .regular))
                .foregroundStyle(selected ? Color.accentColor : Color.primary)
                .padding(.horizontal, 11)
                .padding(.vertical, 5)
                .background(fillColor, in: Capsule())
                .overlay {
                    Capsule()
                        .strokeBorder(borderColor, lineWidth: 0.75)
                        .allowsHitTesting(false)
                }
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
    }

    private var fillColor: Color {
        if selected { return Color.accentColor.opacity(hovered ? 0.24 : 0.18) }
        return Color.primary.opacity(hovered ? 0.12 : 0.06)
    }

    private var borderColor: Color {
        if selected { return Color.accentColor.opacity(0.42) }
        return Color.primary.opacity(contrast == .increased ? 0.25 : 0.09)
    }
}

private struct MusicDiscoverPlaylistCard: View {
    let item: MusicPlaylist
    let action: () -> Void
    @Environment(\.colorSchemeContrast) private var contrast
    @ViewState private var hovered = false

    private var metaText: String {
        var parts: [String] = []
        if let count = item.trackCount, count > 0 { parts.append("\(count) 首") }
        if let plays = item.playCount, plays > 0 {
            let text = MusicCatalog.formatPlayCount(plays)
            if !text.isEmpty { parts.append("\(text) 播放") }
        }
        if parts.isEmpty, let subtitle = item.subtitle, !subtitle.isEmpty {
            parts.append(subtitle)
        }
        return parts.joined(separator: " · ")
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
        Button(action: action) {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: "music.note.list")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(.secondary)
                    .frame(width: 28, height: 28)
                    .background(Color.primary.opacity(0.08), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                VStack(alignment: .leading, spacing: 4) {
                    Text(item.name)
                        .font(.callout.weight(.medium))
                        .foregroundStyle(.primary)
                        .multilineTextAlignment(.leading)
                        .lineLimit(2)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    if !metaText.isEmpty {
                        Text(metaText)
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity, minHeight: 68, alignment: .topLeading)
            .contentShape(shape)
            .background(Color.primary.opacity(hovered ? 0.11 : 0.055), in: shape)
            .overlay {
                shape.strokeBorder(
                    Color.primary.opacity(contrast == .increased ? 0.28 : (hovered ? 0.18 : 0.09)),
                    lineWidth: 0.75
                )
                .allowsHitTesting(false)
            }
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
    }
}

private struct MusicChipFlowLayout: Layout {
    var horizontalSpacing: CGFloat = 6
    var verticalSpacing: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxWidth = proposal.width ?? .infinity
        var rowWidth: CGFloat = 0
        var rowHeight: CGFloat = 0
        var totalWidth: CGFloat = 0
        var totalHeight: CGFloat = 0

        for view in subviews {
            let size = view.sizeThatFits(.unspecified)
            if rowWidth > 0 && rowWidth + horizontalSpacing + size.width > maxWidth {
                totalWidth = max(totalWidth, rowWidth)
                totalHeight += rowHeight + verticalSpacing
                rowWidth = size.width
                rowHeight = size.height
            } else {
                rowWidth = rowWidth == 0 ? size.width : rowWidth + horizontalSpacing + size.width
                rowHeight = max(rowHeight, size.height)
            }
        }
        totalWidth = max(totalWidth, rowWidth)
        totalHeight += rowHeight
        return CGSize(width: proposal.width ?? totalWidth, height: totalHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX
        var y = bounds.minY
        var rowHeight: CGFloat = 0

        for view in subviews {
            let size = view.sizeThatFits(.unspecified)
            if x > bounds.minX && x + size.width > bounds.maxX {
                x = bounds.minX
                y += rowHeight + verticalSpacing
                rowHeight = 0
            }
            view.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(size))
            x += size.width + horizontalSpacing
            rowHeight = max(rowHeight, size.height)
        }
    }
}

private struct MusicSourceRow: View {
    let source: MusicSourceEntry
    let active: Bool
    let stateLabel: String?
    let stateColor: Color
    let subtitle: String
    let onSelect: () -> Void
    let onRemove: () -> Void
    @ViewState private var hovered = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)
        HStack(spacing: 10) {
            Button(action: onSelect) {
                HStack(spacing: 10) {
                    Image(systemName: active ? "checkmark.circle.fill" : "circle")
                        .foregroundStyle(active ? Color.accentColor : Color.secondary)
                        .frame(width: 22)
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 6) {
                            Text(source.name)
                                .font(.body.weight(active ? .medium : .regular))
                                .lineLimit(1)
                            if let version = source.version, !version.isEmpty {
                                Text(version)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            if let stateLabel {
                                Text(stateLabel)
                                    .font(.caption)
                                    .foregroundStyle(stateColor)
                            }
                        }
                        Text(subtitle)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 8)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Button("移除音源", systemImage: "trash", action: onRemove)
                .labelStyle(.iconOnly)
                .buttonStyle(.borderless)
                .foregroundStyle(.secondary)
                .frame(width: 26, height: 26)
                .help("移除「\(source.name)」")
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(rowFill, in: shape)
        .onHover { hovered = $0 }
    }

    private var rowFill: Color {
        if active { return Color.accentColor.opacity(0.12) }
        if hovered { return Color.primary.opacity(0.065) }
        return .clear
    }
}

private struct MusicCatalogRow: View {
    let source: MusicSourceEntry
    let onRemove: () -> Void
    @ViewState private var hovered = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)
        HStack(spacing: 10) {
            Image(systemName: "music.note.list")
                .frame(width: 22)
                .foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 3) {
                Text(source.name).lineLimit(1)
                Text("曲库").font(.caption).foregroundStyle(.secondary)
            }
            Spacer(minLength: 8)
            Button("移除曲库", systemImage: "trash", action: onRemove)
                .labelStyle(.iconOnly)
                .buttonStyle(.borderless)
                .foregroundStyle(.secondary)
                .frame(width: 26, height: 26)
                .help("移除「\(source.name)」")
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(hovered ? Color.primary.opacity(0.065) : .clear, in: shape)
        .onHover { hovered = $0 }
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
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast
    @ViewState private var scrubPosition: Double?

    var body: some View {
        if let track = playback.track {
            let shape = RoundedRectangle(cornerRadius: PanelLayout.floatingRailCornerRadius, style: .continuous)
            floatingSurface(in: shape) {
                VStack(spacing: 8) {
                    HStack(spacing: 10) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(track.title)
                                .font(.callout.weight(.semibold))
                                .lineLimit(1)
                            Text(status(for: track))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        Spacer(minLength: 10)
                        HStack(spacing: 6) {
                            Button(playback.mode.title, systemImage: playback.mode.symbol) { playback.cycleMode() }
                                .buttonStyle(.borderless)
                                .foregroundStyle(.secondary)
                                .frame(width: 28, height: 28)
                                .help(playback.mode.title)
                            Button("上一首", systemImage: "backward.end.fill") { playback.skip(-1) }
                                .buttonStyle(.borderless)
                                .frame(width: 28, height: 28)
                                .disabled(!playback.hasPrevious)
                            Button(playTitle, systemImage: playSymbol, action: playback.toggle)
                                .panelGlassButton(prominent: true, circular: true)
                            Button("下一首", systemImage: "forward.end.fill") { playback.skip(1) }
                                .buttonStyle(.borderless)
                                .frame(width: 28, height: 28)
                                .disabled(!playback.hasNext)
                        }
                        .labelStyle(.iconOnly)
                    }
                    HStack(spacing: 10) {
                        Text(musicTime(scrubPosition ?? playback.elapsed))
                            .frame(minWidth: 34, alignment: .trailing)
                        Slider(value: progress, in: 0...max(1, playback.duration), onEditingChanged: scrub) {
                            EmptyView()
                        }
                        .labelsHidden()
                        .controlSize(.small)
                        .disabled(!playback.canSeek)
                        .accessibilityLabel("播放进度")
                        Text(musicTime(playback.duration))
                            .frame(minWidth: 34, alignment: .leading)
                    }
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 11)
            }
            .padding(.horizontal, 16)
            .padding(.top, 6)
            .padding(.bottom, 12)
            .onChange(of: track.id) { _, _ in scrubPosition = nil }
        }
    }

    @ViewBuilder
    private func floatingSurface<Content: View>(in shape: RoundedRectangle, @ViewBuilder content: () -> Content) -> some View {
        #if compiler(>=6.2)
        if !reduceTransparency, #available(macOS 26, *) {
            content()
                .glassEffect(.regular, in: shape)
        } else {
            fallbackSurface(in: shape, content: content)
        }
        #else
        fallbackSurface(in: shape, content: content)
        #endif
    }

    private func fallbackSurface<Content: View>(in shape: RoundedRectangle, @ViewBuilder content: () -> Content) -> some View {
        content()
            .background {
                if reduceTransparency {
                    shape.fill(Color(nsColor: .windowBackgroundColor))
                } else {
                    shape.fill(.regularMaterial)
                }
            }
            .overlay {
                shape.strokeBorder(.primary.opacity(contrast == .increased ? 0.28 : 0.12))
                    .allowsHitTesting(false)
            }
            .shadow(color: .black.opacity(0.18), radius: 10, y: 4)
    }

    private func status(for track: MusicTrack) -> String {
        switch playback.phase {
        case .buffering: return playback.bufferingStatus ?? "正在准备播放…"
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
