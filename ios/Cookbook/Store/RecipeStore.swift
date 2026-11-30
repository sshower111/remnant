import Foundation
import Observation

/// A favorite / cooked change made while the PC was out of reach, waiting to be sent.
nonisolated struct PendingMark: Codable {
    var favorite: Bool?
    var tried: Bool?
}

/// The cookbook list, opened recipes and the user's marks, shared by every screen.
///
/// Starts from the phone's saved copy (OfflineStore) and refreshes it from the PC; when the
/// PC can't be reached, the saved copy stays on screen and `offlineSince` says how old it is.
/// Links shared or pasted and marks changed meanwhile wait on the phone and are sent when the
/// PC answers again (`sendPending`).
@Observable
final class RecipeStore {
    enum Mark { case favorite, tried }

    /// nil until the first load finishes (or a saved copy exists).
    private(set) var recipes: [RecipeSummary]?
    /// Posts kept without a recipe yet ("Save for later": status `needs_recipe`), the 🔖 filter.
    private(set) var saved: [RecipeSummary] = []
    private(set) var error: String?
    /// Full recipes, by id: opened ones, plus every recipe fetched for offline in the background.
    private(set) var details: [Int: Recipe] = [:]
    /// When the saved copy on screen was last refreshed, while the PC is out of reach.
    private(set) var offlineSince: Date?
    /// A recipe opened from the Live Activity; its screen scrolls to the current step, then clears this.
    var stepToReveal: Int?
    /// Posts shared to the PC (share sheet, Check again) still being added, or finished in the
    /// last hour and not dismissed; shown above the feed.
    private(set) var ingestJobs: [IngestJob] = []
    private var dismissedJobs: Set<String> = []
    /// Set to check the jobs again right away instead of after the usual wait.
    private var checkJobsNow = false
    private var savedAt: Date?
    /// A pull-to-refresh is running (the feed shows the refreshing chef).
    private(set) var isRefreshing = false
    /// Links shared or pasted while the PC was out of reach, oldest first (shared with the
    /// share sheet through PendingLinks); shown above the feed until they're sent.
    private(set) var pendingLinks: [PendingLink] = []
    /// Favorite / cooked changes made while the PC was out of reach, by recipe id.
    private var pendingMarks: [Int: PendingMark] = [:] {
        didSet { UserDefaults.standard.set(try? JSONEncoder().encode(pendingMarks), forKey: Self.pendingMarksKey) }
    }
    private static let pendingMarksKey = "pendingMarks"
    private var isSendingPending = false

    init() {
        if let list = OfflineStore.loadList() {
            recipes = list.recipes
            savedAt = list.savedAt
        }
        saved = OfflineStore.loadList(named: "saved")?.recipes ?? []
        details = OfflineStore.loadRecipes()
        pendingLinks = PendingLinks.all()
        pendingMarks = UserDefaults.standard.data(forKey: Self.pendingMarksKey)
            .flatMap { try? JSONDecoder().decode([Int: PendingMark].self, from: $0) } ?? [:]
    }

    func load() async {
        do {
            let api = try APIClient.current()
            let fresh = try await api.recipes()
            // The PC answers: first send what waited on the phone while it was out of reach.
            let sent = await sendPending()
            let kept = (try? await api.recipes(status: "todo")) ?? saved
            recipes = fresh
            saved = kept
            // The list was read before the marks reached the PC; show them as they are now.
            for (id, change) in sent.merging(pendingMarks, uniquingKeysWith: { _, unsent in unsent }) {
                apply(change, to: id)
            }
            error = nil
            offlineSince = nil
            savedAt = .now
            if let recipes { OfflineStore.saveList(recipes) }
            OfflineStore.saveList(saved, named: "saved")
            OfflineStore.prune(keeping: Set((fresh + kept).map(\.id)))
            await saveChangedRecipes(fresh + kept)
        } catch {
            if recipes != nil {
                offlineSince = savedAt ?? .now  // keep the saved copy on screen
            } else {
                self.error = error.localizedDescription
            }
        }
    }

    /// Pull-to-refresh: `load`, with `isRefreshing` set meanwhile.
    func refresh() async {
        isRefreshing = true
        defer { isRefreshing = false }
        await load()
    }

    /// Follows shared posts while any is being added: checks every 8 s, and reloads the feed
    /// when one finishes. Runs for as long as the calling task (the feed's `.task`) lives.
    func watchIngestJobs() async {
        while !Task.isCancelled {
            var wait: Double = 30  // PC out of reach, or nothing running: check now and then
            pendingLinks = PendingLinks.all()  // the share sheet may have saved one meanwhile
            if let jobs = try? await APIClient.current().ingestJobs() {
                if !pendingLinks.isEmpty || !pendingMarks.isEmpty {
                    // Back in reach (home again, or the PC was switched on).
                    let waiting = pendingLinks.count
                    let sent = await sendPending()
                    if !sent.isEmpty { await load() }
                    if pendingLinks.count < waiting { continue }  // read the jobs again, new ones included
                }
                let wasActive = Set(ingestJobs.filter(\.isActive).map(\.id))
                let hourAgo = Date.now.addingTimeInterval(-3600)
                ingestJobs = jobs.filter { job in
                    !dismissedJobs.contains(job.id)
                        && (job.isActive || (job.finishedAt.flatMap(Self.parseDate) ?? .distantPast) > hourAgo)
                }
                if jobs.contains(where: { wasActive.contains($0.id) && !$0.isActive }) {
                    await load()  // a recipe just landed (or a saved post was checked again)
                    for job in jobs where wasActive.contains(job.id) && !job.isActive {
                        if let id = job.recipeId { try? await loadRecipe(id) }
                    }
                }
                if ingestJobs.contains(where: \.isActive) { wait = 8 }
            }
            checkJobsNow = false
            for _ in 0..<Int(wait) where !checkJobsNow && !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    func dismissJob(_ id: String) {
        dismissedJobs.insert(id)
        ingestJobs.removeAll { $0.id == id }
    }

    /// "Check again": the PC re-downloads and re-reads the post (the creator may have added
    /// the recipe since). The job shows above the feed like a share. Returns false when the PC
    /// was out of reach and the request waits on the phone instead.
    @discardableResult
    func checkAgain(_ recipe: Recipe) async throws -> Bool {
        try await addLink(recipe.video.url, refresh: true)
    }

    /// A reel link pasted in the app (the same as sharing it to Remnant): the PC adds it in the
    /// background and the job shows above the library. Returns false when the PC was out of
    /// reach: the link then waits on the phone (shown above the library) and goes later.
    @discardableResult
    func addLink(_ url: String, refresh: Bool = false) async throws -> Bool {
        do {
            show(try await APIClient.current().ingest(url, refresh: refresh))
            return true
        } catch let error as URLError {
            guard PendingLinks.add(url, refresh: refresh) else { throw error }
            pendingLinks = PendingLinks.all()
            return false
        }
    }

    /// The ✕ on a link waiting to be sent: forget it.
    func dismissPending(_ link: PendingLink) {
        PendingLinks.remove(link.url)
        pendingLinks = PendingLinks.all()
    }

    private func show(_ job: IngestJob) {
        ingestJobs.removeAll { $0.id == job.id }
        ingestJobs.insert(job, at: 0)
        checkJobsNow = true
    }

    /// Sends what waited on the phone while the PC was out of reach: marks first, then links
    /// (their jobs show above the feed). Stops as soon as the PC is out of reach again; what
    /// the PC refuses for good (a recipe gone, text without a link) is dropped. Returns the
    /// marks that were sent.
    private func sendPending() async -> [Int: PendingMark] {
        pendingLinks = PendingLinks.all()
        // The launch load and the job polling can both get here at once: send everything once.
        guard !isSendingPending, !pendingLinks.isEmpty || !pendingMarks.isEmpty,
              let api = try? APIClient.current() else { return [:] }
        isSendingPending = true
        defer { isSendingPending = false }
        var sent: [Int: PendingMark] = [:]
        for (id, change) in pendingMarks {
            do {
                _ = try await api.setMarks(recipeId: id, favorite: change.favorite, tried: change.tried)
                sent[id] = change
            } catch is URLError {
                return sent
            } catch {}  // the recipe is gone
            pendingMarks[id] = nil
        }
        for link in pendingLinks {
            do {
                show(try await api.ingest(link.url, refresh: link.refresh))
            } catch is URLError {
                break
            } catch APIError.http(let status, _) where (400..<500).contains(status) {
                // e.g. 422, no link in the text: it would never go through.
            } catch {
                break  // the server is having trouble: try again later
            }
            PendingLinks.remove(link.url)
        }
        pendingLinks = PendingLinks.all()
        return sent
    }

    /// Swipe-to-remove: gone from the feed at once, hidden on the PC (kept in its database, so
    /// it can be undone and the reel isn't downloaded again if shared). Put back if the PC refuses.
    func hide(_ id: Int) async -> Bool {
        let before = (recipes, saved)
        recipes?.removeAll { $0.id == id }
        saved.removeAll { $0.id == id }
        do {
            _ = try await APIClient.current().setHidden(recipeId: id, hidden: true)
            if let recipes { OfflineStore.saveList(recipes) }
            OfflineStore.saveList(saved, named: "saved")
            return true
        } catch {
            (recipes, saved) = before
            return false
        }
    }

    /// Undo for `hide`.
    func unhide(_ id: Int) async {
        _ = try? await APIClient.current().setHidden(recipeId: id, hidden: false)
        await load()
    }

    /// Keep a post without a recipe (`needs_recipe`, the 🔖 list) or hide it (`not_recipe`).
    func setStatus(_ status: String, for id: Int) async throws {
        _ = try await APIClient.current().setStatus(recipeId: id, status: status)
        await load()
        try? await loadRecipe(id)
    }

    private static func parseDate(_ text: String) -> Date? {
        try? Date(text, strategy: .iso8601)
    }

    /// Throws when the PC can't be reached; the saved copy (if any) stays in `details`.
    func loadRecipe(_ id: Int) async throws {
        let recipe = try await APIClient.current().recipe(id: id)
        details[id] = recipe
        if let change = pendingMarks[id] { apply(change, to: id) }  // not on the PC yet
        if let recipe = details[id] { OfflineStore.saveRecipe(recipe) }
    }

    /// Fetches, one at a time and quietly, the recipes this phone has no copy of, or an older
    /// one (re-parsed, given a recipe page or new short steps on the PC), so the whole
    /// cookbook, and ingredient search over it, works offline and up to date. Small JSON
    /// files; photos come with the feed.
    private func saveChangedRecipes(_ list: [RecipeSummary]) async {
        let changed = list.filter { summary in
            details[summary.id].map { $0.updatedAt != summary.updatedAt } ?? true
        }.map(\.id)
        guard !changed.isEmpty, let api = try? APIClient.current() else { return }
        for id in changed {
            do {
                let recipe = try await api.recipe(id: id)
                details[id] = recipe
                OfflineStore.saveRecipe(recipe)
            } catch is URLError {
                return  // the PC is out of reach (or the task was cancelled): try on the next load
            } catch {
                continue  // only this recipe failed (removed meanwhile, or didn't decode): go on
            }
        }
    }

    /// Flips a mark at once and puts it back if the server refuses. While the PC is out of
    /// reach the change is kept and sent later (`sendPending`).
    func toggle(_ mark: Mark, for id: Int) async {
        guard let current = value(of: mark, for: id) else { return }
        let value = !current
        set(mark, value, for: id)
        do {
            let marks = try await APIClient.current().setMarks(
                recipeId: id,
                favorite: mark == .favorite ? value : nil,
                tried: mark == .tried ? value : nil)
            set(.favorite, marks.favorite, for: id)
            set(.tried, marks.tried, for: id)
            if var change = pendingMarks[id] {  // an older offline change to this mark is outdated now
                switch mark {
                case .favorite: change.favorite = nil
                case .tried: change.tried = nil
                }
                pendingMarks[id] = change.favorite == nil && change.tried == nil ? nil : change
            }
            if let recipes { OfflineStore.saveList(recipes) }
            OfflineStore.saveList(saved, named: "saved")
            if let recipe = details[id] { OfflineStore.saveRecipe(recipe) }
        } catch is URLError {
            var change = pendingMarks[id] ?? PendingMark()
            switch mark {
            case .favorite: change.favorite = value
            case .tried: change.tried = value
            }
            pendingMarks[id] = change
            if let recipes { OfflineStore.saveList(recipes) }
            OfflineStore.saveList(saved, named: "saved")
            if let recipe = details[id] { OfflineStore.saveRecipe(recipe) }
        } catch {
            set(mark, current, for: id)  // refused (e.g. the recipe is gone)
        }
    }

    /// A mark change not on the PC yet, shown in the lists and the recipe, and saved with them.
    private func apply(_ change: PendingMark, to id: Int) {
        if let favorite = change.favorite { set(.favorite, favorite, for: id) }
        if let tried = change.tried { set(.tried, tried, for: id) }
        if let recipe = details[id] { OfflineStore.saveRecipe(recipe) }
    }

    func thumbnailURL(_ path: String?) -> URL? {
        (try? APIClient.current())?.absoluteURL(path)
    }

    private func value(of mark: Mark, for id: Int) -> Bool? {
        if let recipe = details[id] { return mark == .favorite ? recipe.favorite : recipe.tried }
        guard let recipe = (recipes ?? []).first(where: { $0.id == id }) ?? saved.first(where: { $0.id == id })
        else { return nil }
        return mark == .favorite ? recipe.favorite : recipe.tried
    }

    /// Keeps the lists and the opened recipe in step.
    private func set(_ mark: Mark, _ value: Bool, for id: Int) {
        func apply(_ summary: inout RecipeSummary) {
            switch mark {
            case .favorite: summary.favorite = value
            case .tried: summary.tried = value
            }
        }
        if let index = recipes?.firstIndex(where: { $0.id == id }) { apply(&recipes![index]) }
        if let index = saved.firstIndex(where: { $0.id == id }) { apply(&saved[index]) }
        switch mark {
        case .favorite: details[id]?.favorite = value
        case .tried: details[id]?.tried = value
        }
    }
}
