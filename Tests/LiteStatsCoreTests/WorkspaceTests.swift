import Foundation
import Testing
@testable import LiteStatsCore

@Suite("Workspace")
struct WorkspaceTests {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private var storage: URL { root.appendingPathComponent("Store") }

    @Test func shelfOnlyRemovesAcceptedReferences() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try WorkspaceStore(directory: storage)
        let doc = root.appendingPathComponent("File A.txt")
        let folder = root.appendingPathComponent("Folder")
        try "hello".write(to: doc, atomically: true, encoding: .utf8)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        try store.stage([doc, folder, doc])
        #expect(store.files.count == 2)
        let reopened = try WorkspaceStore(directory: storage)
        let file = try #require(reopened.files.first)
        #expect(file.resolve()?.lastPathComponent == doc.lastPathComponent)
        try reopened.finishDrag([file.id], accepted: false)
        #expect(reopened.files.count == 2)
        try reopened.finishDrag([file.id], accepted: true)
        let last = try WorkspaceStore(directory: storage)
        #expect(last.files.map(\.name) == ["Folder"])
        #expect(try String(contentsOf: doc, encoding: .utf8) == "hello")
        try FileManager.default.removeItem(at: folder)
        #expect(last.files.first?.resolve() == nil)
        #expect(last.files.count == 1)
    }

    @Test func incomingSnapshotSurvivesSourceDeletionRestartAndCancelledDrop() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try WorkspaceStore(directory: storage)
        let video = root.appendingPathComponent("演示 #1.mp4")
        let bytes = Data([1, 7, 8, 9])
        try bytes.write(to: video)
        try store.stage([video, video])
        try store.stage([video])
        #expect(store.files.count == 1)
        let ref = try #require(store.files.first)
        let staged = try #require(ref.resolve())
        #expect(ref.hasSnapshot && staged.lastPathComponent == video.lastPathComponent)
        #expect(staged.standardizedFileURL != video.standardizedFileURL)
        try FileManager.default.removeItem(at: video)
        let reopened = try WorkspaceStore(directory: storage)
        try reopened.finishDrag([ref.id], accepted: false)
        let recovered = try #require(reopened.files.first?.resolve())
        #expect(try Data(contentsOf: recovered) == bytes)
        try reopened.finishDrag([ref.id], accepted: true)
        #expect(reopened.files.isEmpty)
        // 接收程序晚于松手读取，不能提前删除。
        #expect(try Data(contentsOf: recovered) == bytes)
        ShelfCache(store: storage).discard(ref.id)
    }

    @Test func sameNamedFilesRemainIndependentAndClearPreservesOriginals() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try WorkspaceStore(directory: storage)
        let first = root.appendingPathComponent("demo.yaml")
        let second = storage.appendingPathComponent("demo.yaml")
        try Data([1]).write(to: first)
        try Data([2]).write(to: second)
        try store.stage([first, second])
        let copies = store.files.compactMap { $0.resolve() }
        #expect(copies.count == 2 && Set(copies).count == 2)
        #expect(try copies.map { try Data(contentsOf: $0) } == [Data([1]), Data([2])])
        try store.removeFiles(Set(store.files.map(\.id)))
        #expect(copies.allSatisfy { !FileManager.default.fileExists(atPath: $0.path) })
        #expect(try Data(contentsOf: first) == Data([1]))
        #expect(try Data(contentsOf: second) == Data([2]))
    }

    @Test func cacheEvictionFallsBackToOriginalAndMissingInputRollsBack() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try WorkspaceStore(directory: storage)
        let source = root.appendingPathComponent("document.txt")
        try Data([1]).write(to: source)
        #expect(throws: (any Error).self) { try store.stage([source, root.appendingPathComponent("missing")]) }
        #expect(store.files.isEmpty)
        try store.stage([source])
        let file = try #require(store.files.first)
        let cached = try #require(file.resolve())
        try FileManager.default.removeItem(at: cached)
        #expect(file.resolve()?.standardizedFileURL == source.standardizedFileURL)
        try store.removeFiles([file.id])
        #expect(FileManager.default.fileExists(atPath: source.path))
    }

    @Test func failedBatchIsAtomic() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try WorkspaceStore(directory: storage)
        #expect(throws: (any Error).self) { try store.stage([root, root.appendingPathComponent("missing")]) }
        #expect(store.files.isEmpty)
    }

    @Test func recentLimitFavoriteDedupAndClearing() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try WorkspaceStore(directory: storage)
        let code = "func greet() {\n    print(\"Hello\")\n}\n"
        try store.addText(code)
        let id = try #require(store.clips.first?.id)
        try store.toggleFavorite(id)
        for i in 0..<106 { try store.addText("Sample \(i)") }
        let next = try WorkspaceStore(directory: storage)
        #expect(next.clips.count == 101)
        #expect(next.clips.last?.favorite == true)
        try next.addText(code)
        #expect(next.clips.count == 101 && next.clips.first?.id == id)
        #expect(next.clips.first?.kind == .code)
        try next.addText("https://example.org/")
        #expect(next.clips.first?.kind == .link)
        try next.clearClips(keepFavorites: true)
        let remaining = try #require(next.clips.first)
        #expect(next.clips.count == 1 && remaining.favorite)
        #expect(try next.content(remaining) == Data(code.utf8))
        try next.clearClips(keepFavorites: false)
        #expect(try WorkspaceStore(directory: storage).clips.isEmpty)
        #expect(try !FileManager.default.contentsOfDirectory(atPath: storage.path).contains(where: { $0.hasSuffix(".clip") }))
    }

    @Test func imagesAndFilesAreIndependentFromShelf() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try WorkspaceStore(directory: storage)
        try store.stage([root])
        try store.addFiles([root])
        try store.addImage(Data([0,1,2,3]), type: "public.png")
        let reopened = try WorkspaceStore(directory: storage)
        let image = try #require(reopened.clips.first)
        #expect(image.kind == .image && image.imageType == "public.png")
        #expect(try reopened.content(image) == Data([0,1,2,3]))
        #expect(reopened.clips.last?.files.first?.resolve() != nil)
        #expect(throws: WorkspaceStore.Failure.tooLarge) { try reopened.addText(String(repeating: "a", count: WorkspaceStore.maxText+1)) }
        try reopened.clearClips(keepFavorites: false)
        #expect(reopened.files.count == 1 && reopened.clips.isEmpty)
    }
}

@Suite("FanPlan")
struct FanPlanTests {
    let fan = FanReading(index: 0, rpm: 4500, minRPM: 2317, maxRPM: 7826, targetRPM: 5000)

    @Test func fixedAndBoost() {
        var plan = FanPlan()
        #expect(plan.target(for: fan, temperature: 45, pressure: .nominal) == nil)
        plan.mode = .boost
        #expect(plan.target(for: fan, temperature: 45, pressure: .nominal)! >= 5000)
        plan.mode = .fixed
        plan.fixedRPM = 3200
        #expect(plan.target(for: fan, temperature: 50, pressure: .nominal) == 3200)
        plan.fixedRPM = 0
        #expect(plan.target(for: fan, temperature: 50, pressure: .nominal) == 2317)
        plan.fixedRPM = 12000
        #expect(plan.target(for: fan, temperature: 50, pressure: .nominal) == 7826)
    }

    @Test func threeModesAndGuardrails() {
        #expect(FanPlan.Mode.allCases == [.automatic, .boost, .fixed])
        var plan = FanPlan()
        plan.mode = .fixed
        #expect(plan.target(for: fan, temperature: 85, pressure: .nominal) == 3500)
        #expect(plan.target(for: fan, temperature: 90, pressure: .nominal) == nil)
        #expect(plan.target(for: fan, temperature: 67, pressure: .serious) == nil)
        #expect(plan.target(for: fan, temperature: nil, pressure: .nominal) == nil)
    }
}
