import SwiftUI

/// One review: stars, title, when and for which version, and the text.
struct ReviewRow: View {
    let review: AppReview
    var lineLimit: Int? = 4
    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                HStack(spacing: 2) {
                    ForEach(1...5, id: \.self) { star in
                        Image(systemName: star <= review.rating ? "star.fill" : "star")
                            .font(.caption2).foregroundStyle(.orange)
                    }
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(AppText.text("\(review.rating) 星"))
                Spacer(minLength: 8)
                Text(verbatim: [review.date?.formatted(date: .abbreviated, time: .omitted) ?? "", review.author]
                    .filter { !$0.isEmpty }.joined(separator: " · "))
                    .font(.caption.monospacedDigit()).foregroundStyle(.secondary).lineLimit(1)
            }
            if !review.title.isEmpty { Text(verbatim: review.title).font(.subheadline.weight(.semibold)) }
            Text(verbatim: review.body).font(.subheadline).foregroundStyle(.primary)
                .lineLimit(lineLimit).fixedSize(horizontal: false, vertical: true)
            if !review.version.isEmpty {
                Text("版本 \(review.version)").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 4)
        .textSelection(.enabled)
    }
}

/// The detail page's card: the three newest reviews and a link to the rest.
struct ReviewsCard: View {
    private enum LoadState: Equatable {
        case loading, loaded, failed
    }

    @EnvironmentObject private var store: ToolStore
    let app: StoreApp
    @State private var reviews: [AppReview] = []
    @State private var state: LoadState = .loading
    @State private var loadedKey = ""
    @State private var retryToken = 0

    private var requestKey: String {
        "\(app.id)|\(store.settings.store.country.uppercased())"
    }

    var body: some View {
        CardSection {
            if state == .loading && reviews.isEmpty {
                HStack(spacing: 10) { ProgressView(); Text("正在读取评论…").font(.subheadline).foregroundStyle(.secondary) }
            } else if state == .failed && reviews.isEmpty {
                InlineIssue(message: AppText.text("暂时无法读取评论")) {
                    retryToken &+= 1
                }
            } else if reviews.isEmpty {
                Text("这个地区暂时没有评论。").font(.subheadline).foregroundStyle(.secondary)
            } else {
                ForEach(reviews.prefix(3)) { ReviewRow(review: $0, lineLimit: 4) }
            }
            NavigationLink { ReviewsView(app: app, country: store.settings.store.country) } label: {
                HStack {
                    Label("全部评论", systemImage: "text.bubble")
                    Spacer()
                    DisclosureChevron()
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(CardRowButtonStyle())
            .accessibilityIdentifier("detail.reviews")
        } header: {
            Text("评论").font(.title3.weight(.bold)).foregroundStyle(.primary).textCase(nil)
        }
        .task(id: "\(requestKey)|\(retryToken)") {
            let key = requestKey
            let country = store.settings.store.country
            if retryToken == 0, let cached = ReviewService.cachedReviews(appID: app.id, country: country, page: 1) {
                reviews = cached
                loadedKey = key
                state = .loaded
                return
            }
            if loadedKey != key {
                reviews = []
                state = .loading
            } else if state == .failed {
                state = .loading
            }
            do {
                let fetched = try await ReviewService.reviews(
                    appID: app.id,
                    country: country,
                    page: 1,
                    allowCache: retryToken == 0
                )
                // Ignore task cancellations when LazyVStack recycles off-screen rows so
                // previously loaded reviews never flash into "no reviews".
                guard !Task.isCancelled, key == requestKey else { return }
                reviews = fetched
                loadedKey = key
                state = .loaded
            } catch is CancellationError {
                return
            } catch {
                let ns = error as NSError
                if Task.isCancelled || (ns.domain == NSURLErrorDomain && ns.code == NSURLErrorCancelled) {
                    return
                }
                guard key == requestKey else { return }
                if reviews.isEmpty {
                    state = .failed
                }
            }
        }
    }
}

/// All recent reviews in one storefront, fifty at a time.
struct ReviewsView: View {
    @EnvironmentObject private var store: ToolStore
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let app: StoreApp
    @State var country: String
    @State private var reviews: [AppReview] = []
    @State private var page = 0
    @State private var finished = false
    @State private var loading = false
    @State private var issue: String?
    @State private var rating = 0
    @State private var isNarrowWidth = false
    @State private var loadTask: Task<Void, Never>?
    @State private var generation = 0

    private var regions: [String] {
        var list = [store.settings.store.country.uppercased()]
        for code in store.settings.priceRegions.map({ $0.uppercased() }) where !list.contains(code) { list.append(code) }
        if !list.contains(country.uppercased()) { list.insert(country.uppercased(), at: 0) }
        return list
    }

    var body: some View {
        let shown = rating == 0 ? reviews : reviews.filter { $0.rating == rating }
        List {
            Section {
                if dynamicTypeSize.isAccessibilitySize || isNarrowWidth {
                    Picker("评分", selection: $rating) {
                        Text("全部").tag(0)
                        ForEach((1...5).reversed(), id: \.self) { Text(verbatim: "\($0) ★").monospacedDigit().tag($0) }
                    }
                    .pickerStyle(.menu)
                } else {
                    Picker("评分", selection: $rating) {
                        Text("全部").tag(0)
                        ForEach((1...5).reversed(), id: \.self) { Text(verbatim: "\($0) ★").monospacedDigit().tag($0) }
                    }
                    .pickerStyle(.segmented)
                    .listRowBackground(Color.clear)
                    .listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 4, trailing: 0))
                }
            }
            if let issue, reviews.isEmpty {
                Section { InlineIssue(message: issue) { UX.tapLight(); startLoadMore() } }
            }
            if !shown.isEmpty {
                Section {
                    ForEach(shown) { review in
                        ReviewRow(review: review, lineLimit: nil)
                    }
                }
            } else if !reviews.isEmpty && rating > 0 {
                Section {
                    EmptyState(
                        title: "暂无匹配评价",
                        message: finished
                            ? "已加载的 \(reviews.count) 条评论中没有 \(rating) 星评价。"
                            : "已加载的 \(reviews.count) 条评论中暂无 \(rating) 星评价，可继续加载更多或查看全部。",
                        symbol: "star",
                        actionTitle: finished ? "查看全部" : "继续加载更多",
                        action: {
                            UX.feedback()
                            if finished {
                                withAnimation(UX.Motion.interactive(reduceMotion)) { rating = 0 }
                            } else {
                                startLoadMore()
                            }
                        }
                    )
                    if !finished {
                        Button("查看全部评分") {
                            UX.feedback()
                            withAnimation(UX.Motion.interactive(reduceMotion)) { rating = 0 }
                        }
                        .frame(maxWidth: .infinity)
                    }
                }
            }
            if let issue, !reviews.isEmpty {
                Section {
                    InlineIssue(message: issue) { UX.tapLight(); startLoadMore() }
                }
            }
            if !finished && (issue == nil || !reviews.isEmpty) {
                Section {
                    Button { UX.feedback(); startLoadMore() } label: {
                        HStack { Spacer(); if loading { ProgressView() } else { Text("加载更多") }; Spacer() }
                    }
                    .disabled(loading)
                    .onAppear { if reviews.isEmpty && issue == nil { startLoadMore() } }
                }
            } else if reviews.isEmpty && issue == nil {
                Section {
                    EmptyState(
                        title: "暂无评论",
                        message: "当前地区（\(StoreRegions.name(country.uppercased()))）暂时没有评论，可在右上角切换其他地区。",
                        symbol: "text.bubble"
                    )
                }
            }
        }
        .compatibleOnChange(of: rating) { _ in UX.feedback() }
        .refreshable {
            await reloadCurrentRegion()
        }
        .onDisappear {
            loadTask?.cancel()
            loadTask = nil
        }
        .toolPage()
        .compatibleOnGeometryChange(for: Bool.self) { $0.size.width > 1 && $0.size.width < 360 } action: { narrow in
            if isNarrowWidth != narrow { isNarrowWidth = narrow }
        }.navigationTitle("评论").navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .compatibleTopBarTrailing) {
                Menu {
                    ForEach(regions, id: \.self) { code in
                        Button { switchTo(code) } label: {
                            if code == country.uppercased() { Label(StoreRegions.flag(code) + " " + StoreRegions.name(code), systemImage: "checkmark") }
                            else { Text(StoreRegions.flag(code) + " " + StoreRegions.name(code)) }
                        }
                    }
                } label: {
                    Text(verbatim: StoreRegions.flag(country.uppercased())).font(.title3)
                }
                .accessibilityLabel(AppText.text("评论地区：\(StoreRegions.name(country.uppercased()))"))
            }
        }
    }

    private func switchTo(_ code: String) {
        guard code != country.uppercased() else { return }
        UX.feedback()
        loadTask?.cancel()
        loadTask = nil
        generation &+= 1
        loading = false
        country = code; reviews = []; page = 0; finished = false; issue = nil
        startLoadMore()
    }

    private func reloadCurrentRegion() async {
        loadTask?.cancel()
        loadTask = nil
        generation &+= 1
        loading = false
        let expectedGeneration = generation
        let requested = country
        loading = true
        defer {
            if generation == expectedGeneration { loading = false }
        }
        do {
            let batch = try await ReviewService.reviews(appID: app.id, country: requested, page: 1, allowCache: false)
            guard !Task.isCancelled, generation == expectedGeneration, requested == country else { return }
            reviews = batch
            page = 1
            finished = batch.isEmpty || 1 >= ReviewService.lastPage
            issue = nil
        } catch {
            guard !Task.isCancelled, !isCancellation(error), generation == expectedGeneration, requested == country else { return }
            issue = error.localizedDescription
            UX.warning()
        }
    }

    private func startLoadMore() {
        guard !loading, !finished else { return }
        let expectedGeneration = generation
        let next = page + 1
        let requested = country
        loading = true
        loadTask = Task {
            defer {
                if generation == expectedGeneration {
                    loading = false
                    loadTask = nil
                }
            }
            do {
                let batch = try await ReviewService.reviews(appID: app.id, country: requested, page: next)
                guard !Task.isCancelled, generation == expectedGeneration, requested == country else { return }
                let known = Set(reviews.map(\.id))
                reviews += batch.filter { !known.contains($0.id) }
                page = next
                finished = batch.isEmpty || next >= ReviewService.lastPage
                issue = nil
            } catch {
                guard !Task.isCancelled, !isCancellation(error), generation == expectedGeneration, requested == country else { return }
                issue = error.localizedDescription
            }
        }
    }
}
