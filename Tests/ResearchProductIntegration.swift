import AppKit
import Foundation
import CryptoKit
import PDFKit
import Darwin

#if !RESEARCH_PRODUCT_INTEGRATION
#error("Use scripts/test_product.sh: this test requires isolated data and in-memory defaults.")
#endif

/// Test-only isolation of preferences. All persistence/import/index adapters below
/// are the real product adapters and the real DiskLibraryRepository.
final class UserDefaults {
    static let standard = UserDefaults(domain: "fixture.standard")
    static let didChangeNotification = Notification.Name("ResearchProductFixtureDefaultsChanged")
    private static let lock = NSLock()
    private static var values: [String: [String: Any]] = [:]
    private let domain: String
    private init(domain: String) { self.domain = domain }
    convenience init?(suiteName: String?) {
        guard suiteName == "com.academic-achievement.manager.test.Research" else { return nil }
        self.init(domain: suiteName!)
    }
    func object(forKey key: String) -> Any? {
        Self.lock.lock(); defer { Self.lock.unlock() }
        return Self.values[domain]?[key]
    }
    func string(forKey key: String) -> String? { object(forKey: key) as? String }
    func bool(forKey key: String) -> Bool { object(forKey: key) as? Bool ?? false }
    func integer(forKey key: String) -> Int { object(forKey: key) as? Int ?? 0 }
    func set(_ value: Any?, forKey key: String) {
        Self.lock.lock(); defer { Self.lock.unlock() }
        Self.values[domain, default: [:]][key] = value
    }
    func removeObject(forKey key: String) { set(nil, forKey: key) }
}

@MainActor
@main
struct ResearchProductIntegration {
    struct Failure: Error, CustomStringConvertible { let description: String }
    enum Injected: Error { case database, checkpoint }

    /// The only substituted behavior is one explicitly requested write failure;
    /// successful reads/writes always run through the production disk repository.
    final class FaultingDiskRepository: LibraryRepository {
        let disk = DiskLibraryRepository()
        var failNextSave = false
        var libraryURL: URL { disk.libraryURL }
        var applicationSupportURL: URL { disk.applicationSupportURL }
        var currentVersion: Int { disk.currentVersion }
        var migrationThresholds: [Int] { disk.migrationThresholds }
        func loadLibrary(migratingWith migrate: (inout PersistedLibrary, Int) -> Void) -> LibraryLoadResult {
            disk.loadLibrary(migratingWith: migrate)
        }
        func saveLibrary(_ library: PersistedLibrary) throws {
            if failNextSave { failNextSave = false; throw Injected.database }
            try disk.saveLibrary(library)
        }
    }
    static var root: URL!
    static func require(_ value: @autoclosure () throws -> Bool, _ description: String) throws {
        guard try value() else { throw Failure(description: description) }
    }
    static func unwrap<T>(_ value: T?, _ description: String) throws -> T {
        guard let value else { throw Failure(description: description) }; return value
    }
    static func rejects(_ description: String, _ operation: () async throws -> Void) async throws {
        do { try await operation() } catch { return }
        throw Failure(description: description)
    }
    static func source(_ name: String, text: String) throws -> URL {
        let url = root.appendingPathComponent("Inputs", isDirectory: true).appendingPathComponent(name)
        try GaoActionFileAccess.writePrivateData(Data(text.utf8), to: url)
        return url
    }
    static func makeStore() throws -> (PaperStore, FaultingDiskRepository) {
        let repository = FaultingDiskRepository()
        // This seed is essential: absent library.json would legitimately trigger
        // the production legacy PaperSignal migration on the user's computer.
        try repository.disk.initializeNewLibraryAfterUserConfirmation()
        try repository.disk.saveLibrary(PersistedLibrary(version: LibrarySchema.currentVersion))
        let store = PaperStore(repository: repository)
        try require(!store.libraryLoadFailed, "Isolated disk library did not load")
        try require(store.managedDocuments.isEmpty && store.documentFolders.isEmpty, "Fixture did not start empty")
        return (store, repository)
    }
    static func folder(_ store: PaperStore) throws -> DocumentFolder {
        let id = try unwrap(store.createDocumentFolder(kind: .importantLiterature, name: "Product integration fixture"), "Cannot create fixture folder")
        return try unwrap(store.documentFolders.first(where: { $0.id == id }), "Fixture folder missing")
    }
    static func importOriginal(_ store: PaperStore, folder: DocumentFolder, text: String = "original scientific fixture") async throws -> ManagedDocument {
        let url = try source("original.txt", text: text)
        let count = try await store.importDocuments(from: [url], into: folder.id)
        try require(count == 1, "Original import did not commit exactly one document")
        return try unwrap(store.managedDocuments.first(where: { $0.folderID == folder.id }), "Original document missing")
    }
    static func durable(_ store: PaperStore) throws -> PersistedLibrary {
        let repository = DiskLibraryRepository()
        let data = try GaoActionFileAccess.readPrivateData(at: repository.libraryURL, maximumBytes: 16 * 1_048_576)
        let saved = try repository.decoder.decode(PersistedLibrary.self, from: data)
        try require(Set(saved.managedDocuments.map(\.id)).count == saved.managedDocuments.count, "Durable duplicate document IDs")
        try require(saved.managedDocuments.map(\.id).sorted() == store.managedDocuments.map(\.id).sorted(), "Memory and disk document IDs diverged")
        for document in saved.managedDocuments {
            let fingerprint = try GaoActionFileAccess.fingerprint(at: store.managedDocumentURL(document))
            try require(fingerprint.byteCount == document.byteCount, "Managed attachment byte count differs from record")
        }
        return saved
    }
    static func freshImport() async throws {
        let (store, _) = try makeStore(); let target = try folder(store)
        let first = try source("one.txt", text: "first experiment fixture needle-alpha")
        let second = try source("two.txt", text: "second experiment fixture needle-beta")
        let imported = try await store.importDocuments(from: [first, second], into: target.id)
        try require(imported == 2, "Batch import count incorrect")
        try require(store.managedDocuments.count == 2, "Batch records missing")
        for document in store.managedDocuments {
            try require(document.contentIndexedAt != nil && !(document.contentText ?? "").isEmpty, "Product text extraction/index not persisted")
            try require(store.documentProvenance(for: document.id) != nil, "Product provenance missing")
        }
        try require(store.documents(in: target.id, search: "needle-alpha").count == 1, "Existing library full-text search did not find imported document")
        _ = try durable(store)
    }
    static func newAttachment() async throws {
        let (store, _) = try makeStore(); let target = try folder(store)
        let original = try await importOriginal(store, folder: target)
        let originalURL = store.managedDocumentURL(original)
        let originalSHA = try GaoActionFileAccess.fingerprint(at: originalURL).sha256
        _ = try store.documentLibrary.exchangeClient.prepareExternalEdit(documentID: original.id, originalURL: originalURL, originalVersion: original.updatedAt)
        let edited = try source("edited.txt", text: "original scientific fixture") // Same bytes must still allow explicit new attachment.
        try await store.importEditedDocumentCopy(for: original, from: edited, asNewVersion: false)
        try require(store.managedDocuments.count == 2, "Explicit new attachment was deduplicated or added twice")
        try require(Set(store.managedDocuments.map(\.id)).count == 2, "New attachment created a duplicate ID")
        try require(try GaoActionFileAccess.fingerprint(at: originalURL).sha256 == originalSHA, "New attachment changed original bytes")
        let added = try unwrap(store.managedDocuments.first(where: { $0.id != original.id }), "New attachment record absent")
        try require(added.storedName != original.storedName, "New attachment reused original managed path")
        let relation = try unwrap(store.documentRevision(for: added.id), "New attachment relation missing")
        try require(relation.originalDocumentID == original.id, "New attachment relation points to wrong original")
        _ = try durable(store)
        let ids = store.managedDocuments.map(\.id).sorted()
        // Retrying the same completed edit session may return no-op or a clear
        // already-imported rejection; either way it must have no second side effect.
        do { try await store.importEditedDocumentCopy(for: original, from: edited, asNewVersion: false) } catch {}
        try require(store.managedDocuments.map(\.id).sorted() == ids, "Edited-copy retry repeated side effects")
    }
    static func newVersion() async throws {
        let (store, _) = try makeStore(); let target = try folder(store)
        let original = try await importOriginal(store, folder: target)
        let originalURL = store.managedDocumentURL(original)
        let originalSHA = try GaoActionFileAccess.fingerprint(at: originalURL).sha256
        _ = try store.documentLibrary.exchangeClient.prepareExternalEdit(documentID: original.id, originalURL: originalURL, originalVersion: original.updatedAt)
        let edited = try source("new-version.txt", text: "revised scientific fixture replacement-needle")
        try await store.importEditedDocumentCopy(for: original, from: edited, asNewVersion: true)
        let updated = try unwrap(store.managedDocuments.first(where: { $0.id == original.id }), "Updated record absent")
        try require(store.managedDocuments.count == 1, "New version changed document cardinality")
        try require(updated.storedName != original.storedName, "New version reused original attachment path")
        try require(try GaoActionFileAccess.fingerprint(at: originalURL).sha256 == originalSHA, "Old managed version was not preserved")
        try require(updated.contentText?.contains("replacement-needle") == true, "New version index was overwritten with stale record state")
        try require(store.documentRevision(for: original.id)?.originalSHA256 == originalSHA, "Revision lacks prior digest")
        let snapshotRoot = ResearchExchangePaths.root.appendingPathComponent("Snapshots")
        try require(!FileManager.default.fileExists(atPath: snapshotRoot.path), "Edited version created a recovery snapshot")
        _ = try durable(store)
    }
    static func repeatedRequest() async throws {
        let (store, _) = try makeStore(); let target = try folder(store)
        let file = try source("request.txt", text: "stable retry fixture")
        let item = GaoActionItem(id: "input", relativePath: "payload/input.txt", uti: "public.utf8-plain-text", byteCount: 0, sha256: String(repeating: "0", count: 64))
        let manifest = GaoActionManifest(sourceBundleID: ResearchExchangePaths.bundleID, targetBundleID: ResearchExchangePaths.bundleID, action: "research.importDocuments", items: [item])
        let packageURL = try GaoActionPackageWriter().write(manifest: manifest, files: [item.id: file], outgoingRoot: root.appendingPathComponent("Sender"))
        let package = try GaoActionPackageValidator(expectedTargetBundleID: ResearchExchangePaths.bundleID).stagePackage(at: packageURL, stagingRoot: root.appendingPathComponent("Incoming"))
        let first = try await store.documentLibrary.importStagedDocuments(package, into: target)
        let retry = try await store.documentLibrary.importStagedDocuments(package, into: target)
        try require(first.documentIDs == retry.documentIDs && retry.replayed, "Same request did not replay durable original outcome")
        try require(store.managedDocuments.count == 1, "Same request added duplicate records")
        _ = try durable(store)
    }
    static func incomingContext(_ store: PaperStore, id: String = UUID().uuidString,
                                text: String = "public incoming fixture", parameters: [String: GaoJSONValue] = [:],
                                uppercaseSHA: Bool = false) throws -> PendingPackageReviewContext {
        let file = try source(UUID().uuidString + ".txt", text: text)
        let item = GaoActionItem(id: "incoming-source", relativePath: "payload/source.txt", uti: "public.utf8-plain-text", byteCount: 0, sha256: String(repeating: "0", count: 64))
        let request = GaoActionManifest(requestID: id, sourceBundleID: "com.gaoseries.GaoWenJian",
                                        targetBundleID: ResearchExchangePaths.bundleID, action: "research.importDocuments",
                                        items: [item], parameters: parameters)
        let packageURL = try GaoActionPackageWriter().write(manifest: request, files: [item.id: file],
                                                            outgoingRoot: root.appendingPathComponent("Sender-" + UUID().uuidString))
        if uppercaseSHA {
            let manifestURL = packageURL.appendingPathComponent("manifest.json")
            var manifest = try JSONDecoder().decode(GaoActionManifest.self, from: GaoActionFileAccess.readPrivateData(at: manifestURL))
            manifest.items[0].sha256 = manifest.items[0].sha256.uppercased()
            try GaoActionFileAccess.writePrivateData(JSONEncoder().encode(manifest), to: manifestURL)
        }
        let raw = try GaoActionFileAccess.readPrivateData(at: packageURL.appendingPathComponent("manifest.json"))
        let package = try GaoActionPackageValidator(expectedTargetBundleID: ResearchExchangePaths.bundleID)
            .stagePackage(at: packageURL, stagingRoot: root.appendingPathComponent("Incoming"))
        try require(package.manifestSHA256 == SHA256.hash(data: raw).map { String(format: "%02x", $0) }.joined(), "Receiver manifest digest is not exact validated bytes")
        return .init(packageURL: packageURL, validatedPackage: package, targetFolderID: "")
    }
    static func incomingHandoff() async throws {
        let (store, _) = try makeStore(); let target = try folder(store)
        let context = try incomingContext(store, uppercaseSHA: true)
        try await rejects("Unapproved incoming request changed library") {
            _ = try await store.documentLibrary.approveIncomingDocuments(context, targetFolderID: target.id, userApproved: false)
        }
        try require(store.managedDocuments.isEmpty, "Unapproved request created records")
        store.handleIncomingPackage(at: context.packageURL)
        let pendingID = store.pendingPackageReview?.id
        let other = try incomingContext(store)
        store.handleIncomingPackage(at: other.packageURL)
        try require(store.pendingPackageReview?.id == pendingID, "Second incoming request displaced current review")
        let receipt = try await store.documentLibrary.approveIncomingDocuments(context, targetFolderID: target.id, userApproved: true)
        try require(receipt.state == "completed" && store.managedDocuments.count == 1, "Approved incoming request not committed")
        try require(store.managedDocuments.first?.contentIndexedAt != nil, "Completed receipt preceded indexing")
        let again = try await store.documentLibrary.approveIncomingDocuments(context, targetFolderID: target.id, userApproved: true)
        try require(again.outcome == receipt.outcome && store.managedDocuments.count == 1, "Incoming replay imported twice")
        try require(try store.documentLibrary.cancelIncomingDocuments(context).state == "completed", "Cancellation replaced completed outcome")
        let otherFolder = try unwrap(store.createDocumentFolder(kind: .importantLiterature, name: "Second incoming target"), "Second folder missing")
        try await rejects("Same incoming UUID changed bound target") {
            _ = try await store.documentLibrary.approveIncomingDocuments(context, targetFolderID: otherFolder, userApproved: true)
        }
        let changed = try incomingContext(store, id: receipt.id, text: "changed sender content")
        try await rejects("Changed manifest reused incoming UUID") {
            _ = try await store.documentLibrary.approveIncomingDocuments(changed, targetFolderID: target.id, userApproved: true)
        }
        let resultURL = try store.documentLibrary.prepareIncomingResult(requestID: receipt.id)
        let result = try GaoActionPackageValidator(expectedTargetBundleID: "com.gaoseries.GaoWenJian")
            .stagePackage(at: resultURL, stagingRoot: root.appendingPathComponent("SenderResultReview"))
        try require(result.manifest.status == "completed" && result.manifest.inReplyTo == receipt.id &&
                    result.manifest.items.isEmpty && result.manifest.references.isEmpty && result.manifest.parameters.isEmpty &&
                    result.manifest.errorCode == nil, "Result manifest is not a minimal attachment-free business receipt")
        let provenance = try unwrap(result.manifest.provenance, "Result provenance missing")
        try require(provenance["requestManifestSHA256"] == .string(context.validatedPackage.manifestSHA256) &&
                    provenance["workflowState"] == .string("imported"), "Result not bound to validated request bytes")
        try require(provenance["sources"] == .array([.object(["sourceItemID": .string("incoming-source"),
                    "sourceSHA256": .string(context.validatedPackage.manifest.items[0].sha256), "status": .string("imported")])]), "Result source bindings missing")
        let resultData = try GaoActionFileAccess.readPrivateData(at: resultURL.appendingPathComponent("manifest.json"))
        try require(!String(decoding: resultData, as: UTF8.self).contains(root.path), "Outgoing receipt leaked private fixture paths")
        let secondResult = try store.documentLibrary.prepareIncomingResult(requestID: receipt.id)
        try require(secondResult != resultURL && store.managedDocuments.count == 1, "Resending receipt repeated business import")
        let cancelledContext = try incomingContext(store)
        let closed = try store.documentLibrary.incomingHandoffs.register(cancelledContext.validatedPackage)
        try require(closed.state == "pending", "Closing an unapproved request was treated as cancellation")
        let cancelled = try store.documentLibrary.cancelIncomingReceipt(requestID: closed.id)
        try require(cancelled.state == "cancelled", "Explicit refusal did not persist cancelled")
        try require(try store.documentLibrary.cancelIncomingDocuments(cancelledContext).state == "cancelled", "Cancel replay changed terminal decision")
        let refusedImport = try await store.documentLibrary.approveIncomingDocuments(cancelledContext, targetFolderID: target.id, userApproved: true)
        try require(refusedImport.state == "cancelled" && store.managedDocuments.count == 1, "Cancelled request later imported")
        let cancelledResult = try store.documentLibrary.prepareIncomingResult(requestID: closed.id)
        let checkedCancel = try GaoActionPackageValidator(expectedTargetBundleID: "com.gaoseries.GaoWenJian")
            .stagePackage(at: cancelledResult, stagingRoot: root.appendingPathComponent("CancelResult"))
        try require(checkedCancel.manifest.status == "cancelled" && checkedCancel.manifest.provenance?["saved"] == .bool(false), "History cancellation lost machine receipt")
        let unsupported = try incomingContext(store, parameters: ["targetRecordID": .string("unsupported-record")])
        try await rejects("Unsupported business target silently imported") {
            _ = try await store.documentLibrary.approveIncomingDocuments(unsupported, targetFolderID: target.id, userApproved: true)
        }
        try require(store.managedDocuments.count == 1, "Unsupported record target changed library")
        _ = try durable(store)
    }
    static func incomingReceiptRecovery(indexInterrupted: Bool = false) async throws {
        let (store, _) = try makeStore(); let target = try folder(store)
        let context = try incomingContext(store)
        if indexInterrupted {
            store.documentLibrary.importFailureInjector = { if $0 == .beforeIndex { throw ResearchImportJournal.SimulatedCrash() } }
        } else { store.documentLibrary.incomingReceiptCompletionFailureInjector = { throw Injected.checkpoint } }
        try await rejects("Expected receipt-save interruption did not occur") {
            _ = try await store.documentLibrary.approveIncomingDocuments(context, targetFolderID: target.id, userApproved: true)
        }
        try require(store.managedDocuments.count == 1, "Receipt interruption lost committed import")
        try require(try store.documentLibrary.incomingHandoffs.load(context.validatedPackage.manifest.requestID)?.state == "pending", "Unwritten receipt claimed completed")
        store.documentLibrary.incomingReceiptCompletionFailureInjector = nil
        if indexInterrupted {
            let pendingURL = try store.documentLibrary.prepareIncomingResult(requestID: context.validatedPackage.manifest.requestID)
            let pending = try GaoActionPackageValidator(expectedTargetBundleID: "com.gaoseries.GaoWenJian")
                .stagePackage(at: pendingURL, stagingRoot: root.appendingPathComponent("PendingResult"))
            try require(pending.manifest.status == "pending" && pending.manifest.provenance?["saved"] == .bool(false),
                        "Interrupted index was falsely reported completed")
            try await rejects("Unfinished committed transaction was relabelled cancelled") {
                _ = try store.documentLibrary.cancelIncomingDocuments(context)
            }
            store.documentLibrary.importFailureInjector = nil
            store.documentLibrary.importJournal = nil
            _ = try await store.documentLibrary.resumeIncomingHandoffs()
        }
        // Fresh lightweight receiver instances recover the authoritative completed job.
        store.documentLibrary.importJournal = nil
        let result = try store.documentLibrary.prepareIncomingResult(requestID: context.validatedPackage.manifest.requestID)
        let checked = try GaoActionPackageValidator(expectedTargetBundleID: "com.gaoseries.GaoWenJian")
            .stagePackage(at: result, stagingRoot: root.appendingPathComponent("RecoveredResult"))
        try require(checked.manifest.status == "completed", "Journal did not repair missing completed receipt")
        _ = try await store.documentLibrary.approveIncomingDocuments(context, targetFolderID: target.id, userApproved: true)
        try require(store.managedDocuments.count == 1, "Receipt recovery imported a second attachment")
        _ = try durable(store)
    }
    static func ocrReviewMetadata() async throws {
        let (store, _) = try makeStore(); let target = try folder(store)
        // Owned image bytes avoid PDFKit's process/UI registration in a CLI sandbox.
        let png = try unwrap(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+aP6kAAAAASUVORK5CYII="), "PNG fixture absent")
        let input = root.appendingPathComponent("Inputs/review.png")
        try GaoActionFileAccess.writePrivateData(png, to: input)
        _ = try await store.importDocuments(from: [input], into: target.id)
        let original = try unwrap(store.managedDocuments.first, "Review original absent")
        // This case tests the receiver review model. UTType's dynamic extension
        // lookup requires services absent in this CLI sandbox, so seed the exact
        // private source session with a validated fixed-UTI request instead of
        // claiming that provider discovery/request GUI was exercised here.
        let sourceURL = store.managedDocumentURL(original)
        let fingerprint = try GaoActionFileAccess.fingerprint(at: sourceURL)
        let item = GaoActionItem(id: "review-input", relativePath: "payload/review.png", uti: "public.png",
                                 byteCount: fingerprint.byteCount, sha256: fingerprint.sha256)
        let parameters: [String: GaoJSONValue] = ["outputs": .array([.string("text"), .string("json")])]
        let template = GaoActionManifest(sourceBundleID: ResearchExchangePaths.bundleID, targetBundleID: ResearchExternalAction.ocrFiles.providerBundleID,
                                         action: "ocr.files", items: [item], parameters: parameters)
        let packageURL = try GaoActionPackageWriter().write(manifest: template, files: [item.id: sourceURL],
                                                            outgoingRoot: ResearchExchangePaths.root.appendingPathComponent("Outgoing"))
        let written = try JSONDecoder().decode(GaoActionManifest.self, from: GaoActionFileAccess.readPrivateData(at: packageURL.appendingPathComponent("manifest.json")))
        let fixtureSession = ResearchExchangeSession(requestID: written.requestID, providerBundleID: written.targetBundleID, action: .ocrFiles,
            requestNonce: written.nonce, packageURL: packageURL.absoluteString, createdAt: Date(),
            sources: [.init(itemID: item.id, documentID: original.id, originalFileURL: sourceURL.standardizedFileURL.absoluteString,
                            sha256: fingerprint.sha256, byteCount: fingerprint.byteCount, identity: fingerprint.identity)],
            state: "prepared", resultIDs: [], importedEditedSHA256: nil)
        try GaoActionFileAccess.writePrivateData(JSONEncoder().encode(fixtureSession),
            to: ResearchExchangePaths.root.appendingPathComponent("Sessions/" + written.requestID + ".json"))
        let request = ResearchPreparedExchange(packageURL: packageURL, requestID: written.requestID, action: .ocrFiles, parameters: parameters)
        let binding = try unwrap(store.documentLibrary.exchangeClient.loadSession(request.requestID).sources.first, "Review source absent")
        let text = try source("review.txt", text: "recognized full text")
        let jsonURL = root.appendingPathComponent("Inputs/review.json")
        func json(_ sourceSHA: String) throws -> Data {
            try JSONSerialization.data(withJSONObject: ["schemaVersion": 1,
                "sources": [["id": "review-source", "sha256": binding.sha256]],
                "pages": [["sourceID": "review-source", "originalSHA256": sourceSHA, "pageNumber": 1,
                           "status": "completed", "lines": [["readingOrder": 1, "text": "actual page text for review"]]],
                          ["sourceID": "review-source", "originalSHA256": sourceSHA, "pageNumber": 2,
                           "status": "failed", "lines": []]]])
        }
        try GaoActionFileAccess.writePrivateData(json(binding.sha256), to: jsonURL)
        let provenance: [String: GaoJSONValue] = ["engine": .string("fixture OCR"), "engineVersion": .string("1"),
            "sources": .array([.object(["sourceID": .string("review-source"), "sourceItemID": .string(binding.itemID),
                "sourceSHA256": .string(binding.sha256), "outputItemIDs": .array([.string("output-0"), .string("output-1")]),
                "pages": .array([.object(["pageNumber": .number(1), "status": .string("completed")]),
                                 .object(["pageNumber": .number(2), "status": .string("failed")])])])]),
            "outputs": .array([0, 1].map { .object(["resultItemID": .string("output-\($0)"), "sourceItemID": .string(binding.itemID),
                "sourceID": .string("review-source"), "sourceSHA256": .string(binding.sha256)]) })]
        let package = try providerResult(request: request, action: .ocrFiles, files: [text, jsonURL], status: "partial", provenance: provenance)
        let review = try store.documentLibrary.receiveExchangeResultForReview(at: package)
        try require(review.result.package.manifest.status == "partial" && review.canApply && review.requiresExplicitReview, "Partial review lost approval gate")
        try require(review.result.ocrOutputs.allSatisfy { $0.sourceDocumentID == original.id && $0.sourceSHA256 == binding.sha256 && !$0.warnings.isEmpty }, "Review lost original mapping or missing metadata warnings")
        try require(review.ocrReviewPages.count == 2 && review.ocrReviewPages.values.allSatisfy {
            $0.first(where: { $0.pageNumber == 1 })?.text == "actual page text for review" && $0.first(where: { $0.pageNumber == 2 })?.status == "failed"
        }, "Review hid actual page text or failure state")
        try require(store.managedDocuments.count == 1, "Review silently imported OCR derivatives")
        try GaoActionFileAccess.writePrivateData(json(String(repeating: "f", count: 64)), to: jsonURL)
        let badPackage = try providerResult(request: request, action: .ocrFiles, files: [text, jsonURL], status: "partial", provenance: provenance)
        let invalidReview = try store.documentLibrary.receiveExchangeResultForReview(at: badPackage)
        try require(!invalidReview.canApply && !invalidReview.ocrReviewErrors.isEmpty, "Invalid JSON page provenance remained approvable")
        _ = try durable(store)
    }
    static func targetGone() async throws {
        let (store, _) = try makeStore(); let target = try folder(store)
        let file = try source("gone.txt", text: "target removed before commit")
        store.documentLibrary.importFailureInjector = { point in
            if point == .beforeDatabaseCommit {
                store.documentFolders.removeAll(where: { $0.id == target.id })
                try store.saveThrowing()
            }
        }
        try await rejects("Deleted target was recreated by stale import envelope") { _ = try await store.importDocuments(from: [file], into: target.id) }
        try require(!store.documentFolders.contains(where: { $0.id == target.id }) && store.managedDocuments.isEmpty, "Deleted target or orphan record was committed")
        _ = try durable(store)
    }
    static func versionCAS() async throws {
        let (store, _) = try makeStore(); let target = try folder(store)
        let original = try await importOriginal(store, folder: target)
        let originalURL = store.managedDocumentURL(original)
        let originalSHA = try GaoActionFileAccess.fingerprint(at: originalURL).sha256
        _ = try store.documentLibrary.exchangeClient.prepareExternalEdit(documentID: original.id, originalURL: originalURL, originalVersion: original.updatedAt)
        let edited = try source("conflicted.txt", text: "must not commit stale edit")
        store.documentLibrary.importJournal = nil
        store.documentLibrary.importFailureInjector = { point in
            if point == .beforeDatabaseCommit, let index = store.managedDocuments.firstIndex(where: { $0.id == original.id }) {
                store.managedDocuments[index].updatedAt = original.updatedAt.addingTimeInterval(10)
                store.managedDocuments[index].tags = ["concurrent update"]
                try store.saveThrowing()
            }
        }
        try await rejects("Stale revision silently replaced concurrent record") { try await store.importEditedDocumentCopy(for: original, from: edited, asNewVersion: true) }
        let current = try unwrap(store.managedDocuments.first(where: { $0.id == original.id }), "CAS conflict removed original record")
        try require(current.storedName == original.storedName && current.tags == ["concurrent update"], "CAS rollback discarded concurrent state")
        try require(try GaoActionFileAccess.fingerprint(at: originalURL).sha256 == originalSHA, "CAS conflict changed original bytes")
        _ = try durable(store)
    }
    static func recovery(_ name: String) async throws {
        let (store, repository) = try makeStore(); let target = try folder(store)
        let file = try source("recovery.txt", text: "recover durable product index needle")
        if name == "database-recovery" { repository.failNextSave = true }
        else {
            let point: ResearchImportJournal.FaultPoint = name == "attachment-recovery" ? .beforeAttachmentCommit(0) : .beforeIndex
            store.documentLibrary.importFailureInjector = { if $0 == point { throw ResearchImportJournal.SimulatedCrash() } }
        }
        try await rejects("Injected product failure did not interrupt import") { _ = try await store.importDocuments(from: [file], into: target.id) }
        store.documentLibrary.importFailureInjector = nil; store.documentLibrary.importJournal = nil
        // Reload the actual persisted library into a fresh product store, rather
        // than treating the interrupted in-memory adapter as a restart.
        let restarted = PaperStore(repository: FaultingDiskRepository())
        try require(!restarted.libraryLoadFailed, "Restart could not load the real disk library")
        let journal = try restarted.documentLibrary.transactionJournal()
        let results = await journal.recoverPending()
        try require(!results.isEmpty && results.allSatisfy({ $0.errorCode == nil }), "Product journal recovery did not complete")
        try require(restarted.managedDocuments.count == 1, "Product recovery lost or duplicated document")
        try require(restarted.managedDocuments[0].contentText?.contains("product index needle") == true, "Recovery did not persist real extracted index")
        let saved = try durable(restarted)
        try require(saved.managedDocuments[0].contentIndexedAt != nil, "Recovered index timestamp was not durable")
        let initialText = restarted.managedDocuments[0].contentText
        try await restarted.documentLibrary.indexImportedDocuments(documentIDs: [restarted.managedDocuments[0].id])
        try require(restarted.managedDocuments[0].contentText == initialText, "Repeated product indexing changed complete text")
        let again = await journal.recoverPending()
        try require(again.allSatisfy({ $0.errorCode == nil }) && restarted.managedDocuments.count == 1, "Completed recovery replayed side effects")
        try require(restarted.managedDocuments[0].contentText == initialText, "Repeated recovery increased indexed text")
    }
    static func providerResult(request: ResearchPreparedExchange, action: ResearchExternalAction,
                               files: [URL] = [], references: [GaoActionReference] = [],
                               status: String = "completed", provenance: [String: GaoJSONValue]) throws -> URL {
        let items = files.enumerated().map { index, url in
            GaoActionItem(id: "output-\(index)", relativePath: "payload/output-\(index).\(url.pathExtension)",
                          uti: ["txt": "public.utf8-plain-text", "json": "public.json", "pdf": "com.adobe.pdf"][url.pathExtension] ?? "public.data",
                          byteCount: 0, sha256: String(repeating: "0", count: 64))
        }
        let manifest = GaoActionManifest(kind: "result", sourceBundleID: action.providerBundleID,
                                         targetBundleID: ResearchExchangePaths.bundleID, action: action.rawValue,
                                         items: items, references: references, inReplyTo: request.requestID,
                                         status: status, provenance: provenance)
        return try GaoActionPackageWriter().write(manifest: manifest,
            files: Dictionary(uniqueKeysWithValues: zip(items.map(\.id), files)),
            outgoingRoot: root.appendingPathComponent("ProviderOutgoing"))
    }
    static func selectionResult() async throws {
        let (store, _) = try makeStore(); let target = try folder(store)
        let client = store.documentLibrary.exchangeClient
        let request = try client.prepareFileSelection(allowedUTIs: ["public.utf8-plain-text"], multiple: true, targetFolderID: target.id)
        let selected = try source("selected.txt", text: "provider selected scientific document")
        let reference = try GaoActionReference.capture(at: selected, kind: "file")
        let package = try providerResult(request: request, action: .chooseFiles, references: [reference], provenance: ["workflowState": .string("selected")])
        let review = try store.documentLibrary.receiveExchangeResultForReview(at: package)
        try require(store.managedDocuments.isEmpty, "Receiving a result performed an unapproved import")
        try await rejects("Provider result bypassed required approval") {
            _ = try await store.documentLibrary.applyExchangeResult(review, userApproved: false)
        }
        try require(store.managedDocuments.isEmpty, "Rejected approval mutated library records")
        store.documentLibrary.importFailureInjector = { if $0 == .beforeIndex { throw ResearchImportJournal.SimulatedCrash() } }
        try await rejects("Selection interruption did not stop before business receipt") {
            _ = try await store.documentLibrary.applyExchangeResult(review, userApproved: true)
        }
        let interruptedSession = try client.loadSession(request.requestID)
        try require(interruptedSession.appliedResults?[review.id] == nil, "Interrupted selection falsely recorded business completion")
        store.documentLibrary.importFailureInjector = nil; store.documentLibrary.importJournal = nil
        let outcome = try await store.documentLibrary.applyExchangeResult(review, userApproved: true)
        try require(outcome.importedCount == 1 && store.managedDocuments.count == 1, "Approved selection did not commit through product journal")
        try require(try GaoActionFileAccess.fingerprint(at: selected).sha256 == reference.sha256, "Selection import changed original")
        let session = try client.loadSession(request.requestID)
        let resultID = review.result.package.manifest.requestID
        try require(session.appliedResults?[resultID]?.importedDocumentIDs == outcome.documentIDs, "Selection business receipt was not durable")
        let repeated = try store.documentLibrary.receiveExchangeResultForReview(at: package)
        let replay = try await store.documentLibrary.applyExchangeResult(repeated, userApproved: true)
        try require(replay.replayed && replay.documentIDs == outcome.documentIDs && store.managedDocuments.count == 1, "Applied provider result repeated side effects")
        let refreshedPackage = try providerResult(request: request, action: .chooseFiles, references: [reference], provenance: ["workflowState": .string("selected")])
        let refreshed = try store.documentLibrary.receiveExchangeResultForReview(at: refreshedPackage)
        try require(refreshed.id != review.id, "Refreshed provider result must have a new envelope ID")
        let refreshedOutcome = try await store.documentLibrary.applyExchangeResult(refreshed, userApproved: true)
        try require(refreshedOutcome.replayed && refreshedOutcome.documentIDs == outcome.documentIDs && store.managedDocuments.count == 1,
                    "Refreshed chooser envelope duplicated the same business import")
        let receipts = try client.loadSession(request.requestID).appliedResults
        try require(receipts?[review.id] != nil && receipts?[refreshed.id] != nil && receipts?[review.id]?.receiptID == receipts?[refreshed.id]?.receiptID,
                    "Each refreshed envelope needs its own receipt linked to the same stable business job")
        _ = try durable(store)
    }
    static func selectionTargetGone() async throws {
        let (store, _) = try makeStore(); let target = try folder(store)
        let client = store.documentLibrary.exchangeClient
        let request = try client.prepareFileSelection(targetFolderID: target.id)
        let selected = try source("selection-gone.txt", text: "cannot silently retarget selection")
        let reference = try GaoActionReference.capture(at: selected, kind: "file")
        let package = try providerResult(request: request, action: .chooseFiles, references: [reference], provenance: ["workflowState": .string("selected")])
        store.documentFolders.removeAll(where: { $0.id == target.id }); try store.saveThrowing()
        let other = try folder(store)
        let review = try store.documentLibrary.receiveExchangeResultForReview(at: package)
        try await rejects("Deleted provider target silently chose another folder") {
            _ = try await store.documentLibrary.applyExchangeResult(review, userApproved: true)
        }
        try require(store.managedDocuments.isEmpty, "Invalid target imported a provider result")
        let received = try client.loadSession(request.requestID)
        try require(received.appliedResults?[review.result.package.manifest.requestID] == nil, "Invalid target falsely marked result applied")
        let outcome = try await store.documentLibrary.applyExchangeResult(review, userApproved: true, targetFolderID: other.id)
        try require(outcome.importedCount == 1 && store.managedDocuments.first?.folderID == other.id, "Explicit target review did not route correctly")
        _ = try durable(store)
    }
    static func selectionUnboundReference() async throws {
        let (store, _) = try makeStore(); let target = try folder(store)
        let client = store.documentLibrary.exchangeClient
        let request = try client.prepareFileSelection(targetFolderID: target.id)
        let selected = try source("explicit-selection.txt", text: "first explicitly selected contents")
        let reference = GaoActionReference(kind: "file", fileURL: selected.absoluteString,
                                           displayName: selected.lastPathComponent, declaredIdentity: .init())
        let firstPackage = try providerResult(request: request, action: .chooseFiles, references: [reference], provenance: ["workflowState": .string("selected")])
        let firstReview = try store.documentLibrary.receiveExchangeResultForReview(at: firstPackage)
        let originalSelectedSHA = try GaoActionFileAccess.fingerprint(at: selected).sha256
        store.documentLibrary.importFailureInjector = { if $0 == .beforeIndex { throw ResearchImportJournal.SimulatedCrash() } }
        try await rejects("Unbound selection must stop before receipt at the injected interruption") {
            _ = try await store.documentLibrary.applyExchangeResult(firstReview, userApproved: true, reselectedReferences: [reference.id: selected])
        }
        let pending = try client.loadSession(request.requestID)
        try require(pending.resultIntents?[firstReview.id] != nil && pending.appliedResults?[firstReview.id] == nil,
                    "Pending intent must be durable without claiming business completion")
        try GaoActionFileAccess.writePrivateData(Data("second explicitly selected contents".utf8), to: selected)
        store.documentLibrary.importFailureInjector = nil; store.documentLibrary.importJournal = nil
        let first = try await store.documentLibrary.applyExchangeResult(firstReview, userApproved: true, reselectedReferences: [reference.id: selected])
        let firstID = try unwrap(first.documentIDs.first, "Unbound first selection did not import")
        let firstRecord = try unwrap(store.managedDocuments.first(where: { $0.id == firstID }), "Missing first selection record")
        let firstSHA = try GaoActionFileAccess.fingerprint(at: store.managedDocumentURL(firstRecord)).sha256
        try require(firstSHA == originalSelectedSHA, "Same-envelope recovery rebound to changed referenced bytes instead of its frozen stage")
        let changedSHA = try GaoActionFileAccess.fingerprint(at: selected).sha256
        try require(changedSHA != firstSHA, "Selection fixture contents did not change")
        let secondPackage = try providerResult(request: request, action: .chooseFiles, references: [reference], provenance: ["workflowState": .string("selected")])
        let secondReview = try store.documentLibrary.receiveExchangeResultForReview(at: secondPackage)
        store.documentLibrary.importFailureInjector = { if $0 == .afterStaging { throw ResearchImportJournal.SimulatedCrash() } }
        store.documentLibrary.importJournal = nil
        try await rejects("Missing-journal fixture must first stop after owned staging") {
            _ = try await store.documentLibrary.applyExchangeResult(secondReview, userApproved: true, reselectedReferences: [reference.id: selected])
        }
        let secondIntent = try unwrap(client.loadSession(request.requestID).resultIntents?[secondReview.id], "Second pending intent missing")
        // Isolated simulation of the write-ahead intent/journal gap. No record
        // for this operation has been committed; retained staging is untouched.
        for directory in ["ImportJobs", "ProcessedRequests"] {
            let metadata = ResearchExchangePaths.root.appendingPathComponent("Metadata/" + directory + "/" + secondIntent.jobID.lowercased() + ".json")
            try FileManager.default.removeItem(at: metadata)
        }
        try GaoActionFileAccess.writePrivateData(Data("third contents after the intent was bound".utf8), to: selected)
        store.documentLibrary.importFailureInjector = nil; store.documentLibrary.importJournal = nil
        do {
            _ = try await store.documentLibrary.applyExchangeResult(secondReview, userApproved: true, reselectedReferences: [reference.id: selected])
            throw Failure(description: "Missing journal rebound the same envelope to a different actual intent")
        } catch ResearchDocumentImportError.resultIntentConflict { }
        let conflicted = try client.loadSession(request.requestID)
        try require(conflicted.resultIntents?[secondReview.id] == secondIntent && conflicted.appliedResults?[secondReview.id] == nil && store.managedDocuments.count == 1,
                    "Intent conflict changed its association, applied receipt or records")
        try GaoActionFileAccess.writePrivateData(Data("second explicitly selected contents".utf8), to: selected)
        let second = try await store.documentLibrary.applyExchangeResult(secondReview, userApproved: true, reselectedReferences: [reference.id: selected])
        try require(second.importedCount == 1 && second.documentIDs != first.documentIDs && store.managedDocuments.count == 2,
                    "New envelope ignored actual reselected bytes and replayed an earlier unbound reference")
        let secondRecord = try unwrap(store.managedDocuments.first(where: { second.documentIDs.contains($0.id) }), "Missing actual reselected contents")
        try require(try GaoActionFileAccess.fingerprint(at: store.managedDocumentURL(secondRecord)).sha256 == changedSHA,
                    "Selection semantic binding did not import the verified current bytes")
        try require(try GaoActionFileAccess.fingerprint(at: store.managedDocumentURL(firstRecord)).sha256 == firstSHA,
                    "Reselecting changed bytes modified the previous managed copy")
        let replayPackage = try providerResult(request: request, action: .chooseFiles, references: [reference], provenance: ["workflowState": .string("selected")])
        let replayReview = try store.documentLibrary.receiveExchangeResultForReview(at: replayPackage)
        let replay = try await store.documentLibrary.applyExchangeResult(replayReview, userApproved: true, reselectedReferences: [reference.id: selected])
        try require(replay.replayed && replay.documentIDs == second.documentIDs && store.managedDocuments.count == 2,
                    "The same independently verified reference bytes did not reuse the correct semantic job")
        let receipts = try client.loadSession(request.requestID).appliedResults
        try require(receipts?[firstReview.id]?.receiptID != receipts?[secondReview.id]?.receiptID &&
                    receipts?[secondReview.id]?.receiptID == receipts?[replayReview.id]?.receiptID,
                    "Selection business receipts did not distinguish actual verified byte bindings")
        _ = try durable(store)
    }
    static func fixturePDF(_ texts: [String]) throws -> Data {
        // Small deterministic PDF writer for owned fixtures; no rendering or UI.
        var objects = ["<< /Type /Catalog /Pages 2 0 R >>", ""]
        let pageObjects = texts.indices.map { 3 + $0 * 2 }
        objects[1] = "<< /Type /Pages /Kids [" + pageObjects.map { "\($0) 0 R" }.joined(separator: " ") + "] /Count \(texts.count) >>"
        let font = 3 + texts.count * 2
        for (index, text) in texts.enumerated() {
            let content = "BT /F1 12 Tf 20 170 Td (" + text + ") Tj ET"
            objects.append("<< /Type /Page /Parent 2 0 R /MediaBox [0 0 200 200] /Resources << /Font << /F1 \(font) 0 R >> >> /Contents \(4 + index * 2) 0 R >>")
            objects.append("<< /Length \(content.utf8.count) >>\nstream\n" + content + "\nendstream")
        }
        objects.append("<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>")
        var pdf = "%PDF-1.4\n", offsets = [0]
        for (index, object) in objects.enumerated() {
            offsets.append(pdf.utf8.count); pdf += "\(index + 1) 0 obj\n\(object)\nendobj\n"
        }
        let xref = pdf.utf8.count
        pdf += "xref\n0 \(objects.count + 1)\n0000000000 65535 f \n"
        for offset in offsets.dropFirst() { pdf += String(format: "%010d 00000 n \n", offset) }
        pdf += "trailer\n<< /Size \(objects.count + 1) /Root 1 0 R >>\nstartxref\n\(xref)\n%%EOF\n"
        let data = Data(pdf.utf8)
        try require(PDFDocument(data: data)?.pageCount == texts.count, "Owned PDF fixture page count invalid")
        return data
    }
    static func ocrManagedResult(includeJSON: Bool = false, legacyJob: Bool = false) async throws {
        let (store, _) = try makeStore(); let target = try folder(store)
        // A self-created valid tiny image; this test never captures the screen or uses personal files.
        let image = try unwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 2, pixelsHigh: 2,
                        bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                        colorSpaceName: .deviceRGB, bytesPerRow: 8, bitsPerPixel: 32), "Cannot create fixture image")
        if let pixels = image.bitmapData { memset(pixels, 255, 16) }
        let png = try unwrap(image.representation(using: .png, properties: [:]), "Cannot encode fixture image")
        let input = root.appendingPathComponent(includeJSON ? "Inputs/scanned.pdf" : "Inputs/scanned.png")
        try GaoActionFileAccess.writePrivateData(includeJSON ? fixturePDF(["original page one", "original page two"]) : png, to: input)
        _ = try await store.importDocuments(from: [input], into: target.id)
        let original = try unwrap(store.managedDocuments.first, "Original image import missing")
        let originalURL = store.managedDocumentURL(original)
        let originalSHA = try GaoActionFileAccess.fingerprint(at: originalURL).sha256
        let client = store.documentLibrary.exchangeClient
        let request = try client.prepareOCR(userSelectedFiles: [.init(url: originalURL, documentID: original.id)], languages: ["zh-Hans"], outputs: includeJSON ? ["text", "json", "searchablePDF"] : ["text"])
        let session = try client.loadSession(request.requestID)
        let binding = try unwrap(session.sources.first, "OCR source binding absent")
        let text = try source("recognized.txt", text: "OCR scientific derivative searchable-needle\n")
        let sourceRecord: [String: GaoJSONValue] = [
            "sourceID": .string("fixture-provider-source"), "sourceItemID": .string(binding.itemID),
            "sourceSHA256": .string(binding.sha256), "outputItemIDs": .array((includeJSON ? ["output-0", "output-1", "output-2"] : ["output-0"]).map(GaoJSONValue.string)),
            "pages": .array([.object(["pageNumber": .number(1), "status": .string("completed"), "elapsedSeconds": .number(0.1), "lineCount": .number(1), "failureReason": .null]),
                             .object(["pageNumber": .number(2), "status": .string("failed"), "elapsedSeconds": .number(0.1), "lineCount": .number(0), "failureReason": .string("fixture-page-failure")])])]
        let mapping: [String: GaoJSONValue] = ["sourceID": .string("fixture-provider-source"),
            "sourceItemID": .string(binding.itemID), "sourceSHA256": .string(binding.sha256),
            "resultItemID": .string("output-0"), "format": .string("text")]
        var outputFiles = [text], mappings = [GaoJSONValue.object(mapping)]
        if includeJSON {
            let json: [String: Any] = ["schemaVersion": 1,
                "sources": [["id": "fixture-provider-source", "sha256": binding.sha256]],
                "pages": [
                    ["sourceID": "fixture-provider-source", "originalSHA256": binding.sha256, "pageNumber": 1,
                     "status": "completed", "lines": [["readingOrder": 2, "text": "second recognized line"], ["readingOrder": 1, "text": "first recognized line"]]],
                    ["sourceID": "fixture-provider-source", "originalSHA256": binding.sha256, "pageNumber": 2,
                     "status": "failed", "lines": []]]]
            let jsonURL = root.appendingPathComponent("Inputs/recognized.json")
            try GaoActionFileAccess.writePrivateData(JSONSerialization.data(withJSONObject: json), to: jsonURL)
            let pdfURL = root.appendingPathComponent("Inputs/searchable.pdf")
            try GaoActionFileAccess.writePrivateData(fixturePDF(["first recognized line", ""]), to: pdfURL)
            outputFiles += [jsonURL, pdfURL]
            for (index, format) in [(1, "json"), (2, "searchablePDF")] {
                var next = mapping; next["resultItemID"] = .string("output-\(index)"); next["format"] = .string(format)
                mappings.append(.object(next))
            }
        }
        let provenance: [String: GaoJSONValue] = ["engine": .string("Apple Vision VNRecognizeTextRequest"),
            "engineRevision": .number(3), "sources": .array([.object(sourceRecord)]), "outputs": .array(mappings),
            "networkUsed": .bool(false), "exportFailures": .array([])]
        let package = try providerResult(request: request, action: .ocrFiles, files: outputFiles, status: "partial", provenance: provenance)
        let review = try store.documentLibrary.receiveExchangeResultForReview(at: package)
        try require(!review.ocrReviewPages.isEmpty && review.ocrReviewPages.values.allSatisfy { $0.contains(where: { $0.pageNumber == 2 && $0.status == "failed" }) },
                    "Review model hid failed page status")
        if includeJSON {
            try require(review.ocrReviewPages.values.allSatisfy { $0.first(where: { $0.pageNumber == 1 })?.text == "first recognized line\nsecond recognized line" },
                        "Review model hid available JSON page text")
        }
        try require(store.managedDocuments.count == 1, "Receiving OCR result silently changed the library")
        try require(review.result.ocrOutputs.count == outputFiles.count && review.result.ocrOutputs[0].pages.count == 2, "Real screenshot provider OCR mapping was not preserved")
        let outcome = try await store.documentLibrary.applyExchangeResult(review, userApproved: true)
        try require(outcome.importedCount == outputFiles.count && store.managedDocuments.count == outputFiles.count + 1, "OCR outputs did not all become managed derivatives")
        let derived = try unwrap(store.managedDocuments.first(where: { $0.id != original.id && $0.fileExtension == "txt" }), "OCR managed text derivative missing")
        try require(derived.contentText?.contains("searchable-needle") == true, "Managed OCR text was not extracted/indexed")
        let relation = try unwrap(store.documentRevision(for: derived.id), "OCR derivative relation missing")
        try require(relation.originalDocumentID == original.id && relation.originalSHA256 == originalSHA, "OCR derivative linked to wrong original")
        let savedProvenance = try unwrap(store.documentProvenance(for: derived.id), "OCR source provenance missing")
        try require(savedProvenance.pages.count == 2 && savedProvenance.pages.contains(where: { $0.status == "failed" }), "OCR partial page state was lost")
        try require(savedProvenance.ocrEngine == "Apple Vision VNRecognizeTextRequest", "OCR engine declaration lost")
        try require(savedProvenance.ocrLanguages.isEmpty, "Missing provider language was invented from requested options")
        try require(savedProvenance.ocrVersion == "revision 3", "Provider engine revision was not preserved")
        if includeJSON {
            for document in store.managedDocuments where document.id != original.id {
                let metadata = try unwrap(store.documentProvenance(for: document.id), "Derivative provenance missing")
                try require(metadata.pages.first(where: { $0.pageNumber == 1 })?.text == "first recognized line\nsecond recognized line", "JSON page text/reading order was not associated with original page")
                try require(metadata.pages.first(where: { $0.pageNumber == 2 })?.status == "failed", "Failed original page was not retained")
            }
            let pdfDocument = try unwrap(store.managedDocuments.first(where: { $0.id != original.id && $0.fileExtension == "pdf" }), "Searchable PDF derivative missing")
            try require(PDFDocument(url: store.managedDocumentURL(pdfDocument))?.pageCount == 2, "Searchable PDF lost original page mapping")
        }
        try require(!derived.tags.contains("已OCR"), "Partial OCR was mislabeled completed")
        try require(try GaoActionFileAccess.fingerprint(at: originalURL).sha256 == originalSHA, "OCR changed original image")
        let durableSession = try client.loadSession(request.requestID)
        try require(durableSession.appliedResults?[review.result.package.manifest.requestID]?.importedDocumentIDs == outcome.documentIDs, "OCR business receipt missing")
        if legacyJob {
            // Reconstruct only this isolated fixture's V4.03 storage naming:
            // before semantic jobs, the result envelope UUID was the job UUID.
            // Payload, immutable plans and provenance stay byte-for-byte intact.
            let receipt = try unwrap(durableSession.appliedResults?[review.id], "Missing fixture receipt")
            let oldID = try unwrap(UUID(uuidString: receipt.receiptID), "Invalid fixture business ID")
            let legacyID = try unwrap(UUID(uuidString: review.id), "Invalid fixture envelope ID")
            try require(oldID != legacyID, "Fixture must first create a semantic job")
            for directory in ["ImportJobs", "ProcessedRequests"] {
                let parent = ResearchExchangePaths.root.appendingPathComponent("Metadata/" + directory)
                let from = parent.appendingPathComponent(oldID.uuidString.lowercased() + ".json")
                let to = parent.appendingPathComponent(legacyID.uuidString.lowercased() + ".json")
                var record = try JSONSerialization.jsonObject(with: GaoActionFileAccess.readPrivateData(at: from, maximumBytes: 64 * 1_048_576)) as! [String: Any]
                record["requestID"] = legacyID.uuidString
                try GaoActionFileAccess.writePrivateData(JSONSerialization.data(withJSONObject: record), to: to)
                try FileManager.default.removeItem(at: from)
            }
            let sessionURL = ResearchExchangePaths.root.appendingPathComponent("Sessions/" + request.requestID + ".json")
            var value = try JSONSerialization.jsonObject(with: GaoActionFileAccess.readPrivateData(at: sessionURL)) as! [String: Any]
            var receipts = value["appliedResults"] as! [String: [String: Any]]
            // Losing only a business receipt must still resume the exact old
            // envelope UUID from its frozen, already completed journal.
            receipts.removeValue(forKey: review.id)
            value["appliedResults"] = receipts
            value.removeValue(forKey: "resultIntents")
            try GaoActionFileAccess.writePrivateData(JSONSerialization.data(withJSONObject: value), to: sessionURL)
        }
        let initialText = Dictionary(uniqueKeysWithValues: store.managedDocuments.map { ($0.id, $0.contentText) })
        try await store.documentLibrary.indexImportedDocuments(documentIDs: outcome.documentIDs)
        try await store.documentLibrary.indexImportedDocuments(documentIDs: outcome.documentIDs)
        let indexedAgain = Dictionary(uniqueKeysWithValues: store.managedDocuments.map { ($0.id, $0.contentText) })
        try require(initialText == indexedAgain, "Repeated OCR index/recovery compounded full text")
        let repeated = try store.documentLibrary.receiveExchangeResultForReview(at: package)
        let replay = try await store.documentLibrary.applyExchangeResult(repeated, userApproved: true)
        try require(replay.replayed && replay.documentIDs == outcome.documentIDs && store.managedDocuments.count == outputFiles.count + 1, "Repeated OCR result created duplicate derived attachments")
        if legacyJob {
            let restoredReceipt = try unwrap(client.loadSession(request.requestID).appliedResults?[review.id], "Exact legacy recovery did not repair its receipt")
            try require(restoredReceipt.receiptID == UUID(uuidString: review.id)?.uuidString, "Legacy exact-envelope recovery changed its frozen job")
        }
        // GaoJieTu sendResult refreshes requestID/TTL/nonce while preserving the
        // original inReplyTo, output IDs, bytes and provenance. This is a new
        // transport receipt, not a second approved business operation.
        let refreshedPackage = try providerResult(request: request, action: .ocrFiles, files: outputFiles, status: "partial", provenance: provenance)
        let refreshed = try store.documentLibrary.receiveExchangeResultForReview(at: refreshedPackage)
        try require(refreshed.id != review.id && !refreshed.result.duplicate, "Producer-style resend must use a new envelope")
        if legacyJob {
            let journal = try store.documentLibrary.transactionJournal()
            let originalJobs = Set(try journal.recentJobs(limit: Int.max).map(\.requestID))
            do {
                _ = try await store.documentLibrary.applyExchangeResult(refreshed, userApproved: true)
                throw Failure(description: "New envelope reused an old job without full legacy intent evidence")
            } catch ResearchDocumentImportError.legacyResultReviewRequired { }
            // failureReason was never retained in the old Page sidecar. Even
            // matching persisted page status/text cannot prove equal intent.
            var changedSource = sourceRecord
            changedSource["pages"] = .array([.object(["pageNumber": .number(1), "status": .string("completed"), "elapsedSeconds": .number(0.1), "lineCount": .number(1), "failureReason": .null]),
                                             .object(["pageNumber": .number(2), "status": .string("failed"), "elapsedSeconds": .number(0.1), "lineCount": .number(0), "failureReason": .string("changed-unpersisted-evidence")])])
            var changedProvenance = provenance; changedProvenance["sources"] = .array([.object(changedSource)])
            let changedPackage = try providerResult(request: request, action: .ocrFiles, files: outputFiles, status: "partial", provenance: changedProvenance)
            let changed = try store.documentLibrary.receiveExchangeResultForReview(at: changedPackage)
            do {
                _ = try await store.documentLibrary.applyExchangeResult(changed, userApproved: true)
                throw Failure(description: "Changed legacy page evidence was silently treated as the old business intent")
            } catch ResearchDocumentImportError.legacyResultReviewRequired { }
            let receipts = try client.loadSession(request.requestID).appliedResults
            try require(receipts?[review.id] != nil && receipts?[refreshed.id] == nil && receipts?[changed.id] == nil,
                        "Legacy conflict must remain received-only, without fabricated applied receipts")
            try require(Set(try journal.recentJobs(limit: Int.max).map(\.requestID)) == originalJobs && store.managedDocuments.count == outputFiles.count + 1,
                        "Legacy conflict created jobs or duplicate derivatives")
            try require(store.documentLibrary.pendingExchangeResultReview?.id == changed.id,
                        "Legacy conflict disappeared from explicit review")
        } else {
            let refreshedOutcome = try await store.documentLibrary.applyExchangeResult(refreshed, userApproved: true)
            try require(refreshedOutcome.replayed && refreshedOutcome.documentIDs == outcome.documentIDs && store.managedDocuments.count == outputFiles.count + 1,
                        "Refreshed OCR envelope duplicated managed derivatives")
            let receipts = try client.loadSession(request.requestID).appliedResults
            try require(receipts?[review.id] != nil && receipts?[refreshed.id] != nil && receipts?[review.id]?.receiptID == receipts?[refreshed.id]?.receiptID,
                        "OCR refreshed envelopes must have independent receipts for one stable business job")
        }
        _ = try durable(store)
    }
    static func workspaceNavigation() throws {
        let (store, _) = try makeStore()
        let now = Date()
        func paper(_ id: String, changed: Bool, hidden: Bool) -> PaperRecord {
            PaperRecord(key: id, sourceID: "manual", site: "fixture", url: "", manuscriptID: id,
                        title: "Workspace " + id, journal: "Fixture Journal", status: "Under Review",
                        checkedAt: now, statusSince: now, statusSinceSource: "fixture",
                        previousStatus: nil, changed: changed, hidden: hidden,
                        history: [], submissionHistory: nil)
        }
        store.papers = [paper("ordinary", changed: false, hidden: false),
                        paper("updated", changed: true, hidden: false),
                        paper("archived", changed: true, hidden: true)]
        try require(store.papers(matching: .all, search: "").map(\.id) == ["updated", "ordinary"], "全部页签包含归档或漏记在投")
        try require(store.papers(matching: .changed, search: "").map(\.id) == ["updated"], "状态更新页签口径改变")
        try require(store.papers(matching: .hidden, search: "").map(\.id) == ["archived"], "归档页签口径改变")
        try require(SubmissionScope.changed.legacyFilter == .changed && SubmissionScope.hidden.legacyFilter == .hidden, "页签未映射原筛选")
        for scope in [SubmissionScope.changed, .hidden] {
            let migrated = ResearchNavigationMigration.resolve(filter: scope.legacyFilter, submissionScope: .all)
            try require(migrated.filter == .all && migrated.submissionScope == scope, "旧投稿导航未迁入对应在投页签：\(scope)")
        }
        let migratedProjects = ResearchNavigationMigration.resolve(filter: .projects, submissionScope: .hidden)
        try require(migratedProjects.filter == .all && migratedProjects.submissionScope == .all,
                    "旧项目导航未回到在投全部")
        let sidebar = ResearchSidebarSection.allCases.flatMap(\.filters)
        try require(sidebar == [.all, .existing, .experimentData, .summaryReports, .importantLiterature, .certificates, .rewardCity], "真实侧栏仍含项目管理")
        try require(!sidebar.contains(.changed) && !sidebar.contains(.hidden), "侧栏仍含独立投稿页")
        let expectedCounts: [SubmissionScope: Int] = [.all: 2, .changed: 1, .hidden: 1]
        for scope in SubmissionScope.allCases {
            try require(store.submissionCount(for: scope) == expectedCounts[scope], "投稿页签计数未复用真实筛选：\(scope)")
            let route = ResearchNavigationMigration.routeWidgetDeepLink(
                "submissions", filter: .all, submissionScope: scope, search: "unfinished search"
            )
            try require(route.filter == .all && route.submissionScope == .all && route.search.isEmpty,
                        "投稿深链未从 \(scope) 重置到全部并清理搜索")
        }
        try require(LibraryFilter(rawValue: "funding") == nil, "资金模块仍可导航")
    }

    static func existingWorkAnalytics() throws {
        func work(_ id: String, _ type: ExistingWorkType, _ patent: PatentType? = nil) -> ExistingWork {
            ExistingWork(
                id: id, title: id, type: type, venue: "", authors: "",
                completedAt: Date(timeIntervalSince1970: 0),
                identifier: "", url: "", notes: "", attachments: [],
                createdAt: Date(timeIntervalSince1970: 0),
                updatedAt: Date(timeIntervalSince1970: 0),
                patentType: patent, journalISSN: nil,
                journalMetrics: nil, authorPosition: nil
            )
        }
        let works = [
            work("journal", .journalArticle),
            work("invention", .patent, .invention),
            work("utility", .patent, .utilityModel),
            work("design", .patent, .design),
            work("other-patent", .patent),
            work("dataset", .dataset),
        ]
        let data = ExistingWorkAnalytics.categories(for: works)
        try require(data.map(\.count).reduce(0, +) == works.count, "类别合计遗漏成果")
        try require(data.map(\.id) == [
            "journalArticle", "patent-invention", "patent-utilityModel",
            "patent-design", "patent-unspecified", "dataset",
        ], "类别顺序或专利拆分改变")
        try require(Set(data.map(\.id)).count == data.count && data.allSatisfy { $0.count > 0 },
                    "类别 ID 重复或包含空类别")
        let grown = ExistingWorkAnalytics.categories(for: works + [work("journal-2", .journalArticle), work("book", .book)])
        try require(grown.first?.count == 2 && grown.contains { $0.id == ExistingWorkType.book.rawValue },
                    "增加计数和类别后图表资料未更新")
        try require(ExistingWorkAnalytics.categories(for: Array(works.dropFirst())).map(\.id) == Array(data.dropFirst()).map(\.id),
                    "删除最后一条成果后类别未移除")
        try require(ExistingWorkAnalytics.categories(for: []).isEmpty, "空资料产生了类别")
        try require(ExistingWorkAnalyticsLayout.stackCards(width: 800) &&
                    !ExistingWorkAnalyticsLayout.stackCards(width: 1000), "宽窄布局阈值错误")
    }

    static func submissionActions() throws {
        let (store, repository) = try makeStore()
        let calendar = SubmissionActionDay.localCalendar(timeZone: try unwrap(TimeZone(identifier: "America/Los_Angeles"), "Fixture time zone"))
        let now = try unwrap(GaoActionISO8601.date("2026-03-08T07:55:00Z"), "Fixture instant")
        let sameDay = try unwrap(SubmissionActionDay(date: now, calendar: calendar), "Fixture local day")
        try require(sameDay.rawValue == "2026-03-07", "Submission action used a UTC date")
        try require(SubmissionActionDay(rawValue: "2024-02-29") != nil && SubmissionActionDay(rawValue: "2026-02-29") == nil &&
                    SubmissionActionDay(rawValue: "2026-3-07") == nil, "Invalid dates escaped exact validation")

        func manual(_ title: String, status: String = "Under Review", key: String? = nil) -> String {
            store.saveManualSubmission(existingID: key, title: title, venue: "Synthetic Journal", manuscriptID: "",
                                       status: status, statusSince: now, portalURL: "", notes: "")
        }
        func paper(_ id: String) throws -> PaperRecord {
            try unwrap(store.papers.first { $0.id == id }, "Missing fixture manuscript \(id)")
        }
        func plan(_ id: String) throws -> SubmissionAction.Plan {
            try unwrap(paper(id).nextAction?.plan, "Missing fixture action \(id)")
        }
        func add(_ title: String, _ stamp: String) throws -> String {
            let id = manual(title)
            let date = try unwrap(SubmissionActionDay(rawValue: stamp), "Invalid fixture date")
            try store.changeSubmissionAction(paperID: id, revision: nil, change: .save("Review comments", date), now: now)
            return id
        }
        let today = manual("Due at local midnight")
        let raw = try JSONSerialization.jsonObject(with: repository.disk.encoder.encode(paper(today))) as? [String: Any]
        try require(raw?["nextAction"] == nil, "A legacy manuscript gained an action")
        let oldRecord = try repository.disk.decoder.decode(PaperRecord.self,
                                                           from: repository.disk.encoder.encode(paper(today)))
        try require(oldRecord.nextAction == nil, "A legacy manuscript could not decode without an action")
        let rawAction = Data("""
            {"revision":"12345678901234567890123456789012","text":"Reply to reviewers","dueDate":"2026-03-07",
             "updatedAt":"2026-03-08T07:55:00Z","completedAt":null,"futureField":{"kept":true}}
            """.utf8)
        let row = try unwrap(store.papers.firstIndex { $0.id == today }, "Missing original fixture manuscript")
        store.papers[row].nextAction = try repository.disk.decoder.decode(SubmissionAction.self, from: rawAction)
        try store.saveThrowing()
        let weekEnd = try add("Due in seven days", "2026-03-14")
        let far = try add("Due in eight days", "2026-03-15")
        let lateMore = try add("Older deadline", "2026-03-04")
        let lateLess = try add("Newer late deadline", "2026-03-06")
        let archived = try add("Archived fixture", "2026-03-04")
        store.setArchived(try paper(archived), archived: true)

        func ids(_ kind: SubmissionActionSection.Kind, at instant: Date) -> [String] {
            SubmissionActionSection.grouped(store.papers, now: instant, calendar: calendar)
                .first(where: { $0.kind == kind })?.rows.map(\.id) ?? []
        }
        try require(ids(.overdue, at: now) == [lateMore, lateLess] && ids(.today, at: now) == [today] &&
                    ids(.upcoming, at: now) == [weekEnd] && ids(.later, at: now) == [far],
                    "Sorted local-day groups or archived exclusion failed")
        let afterMidnight = now.addingTimeInterval(10 * 60)
        try require(ids(.overdue, at: afterMidnight) == [lateMore, lateLess, today] &&
                    ids(.upcoming, at: afterMidnight) == [weekEnd, far], "Midnight/DST rollover or +7/+8 boundary failed")

        let prior = try plan(today)
        _ = manual("Retitled with status change", status: "Major Revision", key: today)
        try require(try plan(today) == prior, "Manual status edit inferred action changes")
        let statusHistory = try paper(today).history
        repository.failNextSave = true
        do {
            try store.changeSubmissionAction(paperID: today, revision: prior.revision, change: .complete, now: now)
            throw Failure(description: "Action completion ignored a disk failure")
        } catch Injected.database {}
        try require(try plan(today) == prior, "Save failure did not roll back the action")

        try store.changeSubmissionAction(paperID: today, revision: prior.revision, change: .complete, now: now)
        let finished = try plan(today)
        let completedHistory = try paper(today).history
        try require(finished.completedAt == now && ids(.today, at: now).isEmpty &&
                    completedHistory == statusHistory, "Completion altered manuscript status or history")
        do {
            try store.changeSubmissionAction(paperID: today, revision: prior.revision, change: .remove)
            throw Failure(description: "A stale revision removed a completed action")
        } catch SubmissionActionError.stalePlan {}
        let saved = try durable(store)
        let savedAction = try unwrap(saved.papers.first { $0.id == today }?.nextAction, "Completed action missing from disk")
        let savedRaw = try JSONSerialization.jsonObject(with: repository.disk.encoder.encode(savedAction)) as? [String: Any]
        try require(saved.version == 32 && (savedRaw?["futureField"] as? [String: Bool])?["kept"] == true,
                    "Action persistence changed schema or dropped unknown metadata")

        try store.changeSubmissionAction(paperID: today, revision: finished.revision, change: .reopen, now: now)
        let reopened = try plan(today)
        _ = manual("Retitled with terminal status", status: "Accepted", key: today)
        let terminalPlan = try plan(today)
        try require(terminalPlan == reopened && ids(.today, at: now).isEmpty, "Terminal status inferred completion")
        try store.changeSubmissionAction(paperID: today, revision: reopened.revision, change: .complete, now: now)
        try require(try plan(today).completedAt == now, "Explicit completion for an existing terminal plan failed")

        let publisher = PublisherDefinition(id: "fixture", name: "Fixture Portal", kind: "custom",
                                            url: "https://fixture.example.invalid/journal", subtitle: "", symbol: "", brands: "")
        func capture(_ status: String, at date: Date) -> ExtractionResult {
            ExtractionResult(site: publisher.name, url: publisher.url, checkedAt: GaoActionISO8601.string(date),
                             papers: [ExtractedPaper(id: "FIX-21", title: "Synthetic imported manuscript", journal: "Fixture Journal",
                                                     status: status, statusSince: nil, statusSinceSource: nil, submissionHistory: nil)])
        }
        let imported = store.merge(capture("Submitted", at: now), publisher: publisher)
        let importedID = try unwrap(store.papers.first { $0.manuscriptID == "FIX-21" }?.id, "Portal manuscript missing")
        try store.changeSubmissionAction(paperID: importedID, revision: nil, change: .save("Check disclosure", sameDay), now: now)
        let portalPlan = try plan(importedID)
        _ = store.merge(capture("Under Review", at: afterMidnight), publisher: publisher, existingPortalID: imported.portal.id)
        let refreshedPlan = try plan(importedID)
        let refreshedStatus = try paper(importedID).status
        try require(refreshedPlan == portalPlan && refreshedStatus == "Under Review", "Portal updates did not preserve the assigned action")
    }

    static func portalPresentation() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        func portal(lastChecked: Date?, lastError: String?) -> PortalAccount {
            PortalAccount(id: UUID().uuidString, publisherID: "fixture", publisherName: "Fixture Publisher",
                          kind: "ojs", name: "Fallback Portal", url: "https://journals.example.edu/ojs/submissions",
                          identity: "journals.example.edu/ojs", createdAt: now, lastChecked: lastChecked, lastError: lastError)
        }
        let checked = now.addingTimeInterval(-3600)
        let healthy = portal(lastChecked: checked, lastError: nil)
        let stale = portal(lastChecked: now.addingTimeInterval(-86401), lastError: nil)
        let unchecked = portal(lastChecked: nil, lastError: nil)
        let failed = portal(lastChecked: checked, lastError: "fixture failure")
        try require(PortalPresentation.state(for: healthy, now: now) == .healthy, "近期成功检查未显示健康状态")
        try require(PortalPresentation.state(for: stale, now: now) == .stale, "过期检查未显示历史状态")
        try require(PortalPresentation.state(for: unchecked, now: now) == .stale, "从未检查被误报为健康")
        try require(PortalPresentation.state(for: failed, now: now) == .error, "门户错误未优先于检查时间")
        try require(PortalPresentation.hostPath(for: healthy) == "journals.example.edu/ojs", "门户 host/path 身份丢失")
        try require(PortalPresentation.statusText(for: healthy, now: now) == AppLocalization.format("最近检查：%@", Formatters.dateTime.string(from: checked)), "健康门户未显示实际检查时间")
        try require(PortalPresentation.statusText(for: stale, now: now) == AppLocalization.text("历史状态，需刷新"), "过期门户未提示刷新")
        try require(PortalPresentation.accessibilityValue(for: healthy, now: now) == AppLocalization.text("最近同步正常"), "健康门户辅助状态错误")
        try require(PortalPresentation.accessibilityValue(for: stale, now: now) == AppLocalization.text("历史状态，需刷新"), "过期门户辅助状态错误")
        try require(PortalPresentation.accessibilityValue(for: failed, now: now) == AppLocalization.text("同步有错误"), "错误门户辅助状态错误")

        var attempts = PortalRefreshAttempts()
        let old = PortalRefreshAttempts.Attempt(generation: attempts.generation, isLast: false)
        try require(attempts.begin(old), "First portal extraction did not start")
        try require(!attempts.begin(old), "Portal extraction overlapped with a running attempt")
        attempts.navigationChanged()
        let current = PortalRefreshAttempts.Attempt(generation: attempts.generation, isLast: false)
        let final = PortalRefreshAttempts.Attempt(generation: attempts.generation, isLast: true)
        try require(!attempts.begin(old), "A queued attempt for the previous page still started")
        try require(!attempts.begin(current) && !attempts.begin(final), "The new page escaped single-flight extraction")
        let staleCompletion = attempts.complete(old)
        try require(!staleCompletion.isCurrent && staleCompletion.next == final, "Late extraction was accepted or lost the final retry")
        try require(attempts.begin(final) && attempts.complete(final).isCurrent, "The current page could not resume extraction")

        let (store, _) = try makeStore()
        store.portals = [healthy]
        let alreadyOpen = store.portalRemovalGeneration
        try require(store.allowsPortalImport(publisher: healthy.publisher, connectedPortalID: healthy.id,
                                            openedAtGeneration: alreadyOpen, pageURL: healthy.url), "Saved portal could not import before deletion")
        let redirectedURL = "https://journals.example.edu/renamed/submissions"
        var redirect = ExtractionResult(site: healthy.publisherName, url: redirectedURL, checkedAt: GaoActionISO8601.string(now),
                                        papers: [ExtractedPaper(id: "BOUND-21", title: "Synthetic redirected manuscript", journal: "Fixture Journal",
                                                                status: "Submitted", statusSince: nil, statusSinceSource: nil, submissionHistory: nil)])
        let imported = try unwrap(store.mergePortalImport(redirect, publisher: healthy.publisher, connectedPortalID: healthy.id,
                                                          openedAtGeneration: alreadyOpen), "Connected portal could not import its redirected page")
        try require(imported.portal.id == healthy.id && imported.portal.url == redirectedURL && store.portals.count == 1,
                    "Redirect created a duplicate portal instead of retaining the selected account")
        redirect.papers[0].status = "Under Review"
        _ = store.mergePortalImport(redirect, publisher: healthy.publisher, connectedPortalID: nil, openedAtGeneration: alreadyOpen)
        try require(store.portals.count == 1 && store.papers.count == 1 && store.papers[0].sourceID == healthy.id &&
                    store.papers[0].status == "Under Review", "Reopening the redirected address duplicated its source or manuscript")
        var other = portal(lastChecked: nil, lastError: nil)
        other.url = "https://journals.example.edu/different-journal/"
        other.identity = "journals.example.edu/different-journal"
        store.portals.append(other)
        var otherPage = redirect
        otherPage.url = other.url
        try require(store.mergePortalImport(otherPage, publisher: healthy.publisher, connectedPortalID: healthy.id,
                                            openedAtGeneration: alreadyOpen) == nil,
                    "A connected account captured a different saved portal's manuscripts")
        let otherImport = try unwrap(store.mergePortalImport(otherPage, publisher: other.publisher, connectedPortalID: other.id,
                                                             openedAtGeneration: alreadyOpen), "A deliberately selected second account could not import")
        try require(otherImport.portal.id == other.id && Set(store.papers.map(\.sourceID)) == [healthy.id, other.id],
                    "Manuscripts from separately selected accounts were mixed")
        store.removePortal(healthy)
        let removedPage = "https://journals.example.edu/ojs/dashboard"
        try require(!store.allowsPortalImport(publisher: healthy.publisher, connectedPortalID: healthy.id,
                                             openedAtGeneration: alreadyOpen, pageURL: healthy.url), "Deleted portal still permits an explicit or queued capture")
        try require(!store.allowsPortalImport(publisher: healthy.publisher, connectedPortalID: nil,
                                             openedAtGeneration: alreadyOpen, pageURL: removedPage), "An open importer can resurrect the removed portal identity")
        try require(store.mergePortalImport(redirect, publisher: healthy.publisher, connectedPortalID: nil,
                                            openedAtGeneration: alreadyOpen) == nil,
                    "An open importer can resurrect the removed portal from its redirected address")
        try require(store.allowsPortalImport(publisher: healthy.publisher, connectedPortalID: nil,
                                            openedAtGeneration: alreadyOpen, pageURL: "https://journals.example.edu/different-journal/"), "Deletion blocked a distinct portal")
        try require(store.allowsPortalImport(publisher: healthy.publisher, connectedPortalID: nil,
                                            openedAtGeneration: store.portalRemovalGeneration, pageURL: removedPage), "A new explicit connection cannot restore access")
    }

    static func main() async {
        setbuf(stdout, nil)
        do {
            guard let path = ProcessInfo.processInfo.environment["GAO_PRODUCT_TEST_ROOT"], path.hasPrefix("/private/tmp/"),
                  ProcessInfo.processInfo.environment["GAOQINIANSAN_INTEGRATION_TEST"] == "1",
                  ProcessInfo.processInfo.environment["GAO_RESEARCH_DATA_DIR"] == path + "/Data",
                  let name = CommandLine.arguments.dropFirst().first else { throw Failure(description: "Use scripts/test_product.sh for safe fixture isolation") }
            root = URL(fileURLWithPath: path, isDirectory: true)
            try require(Bundle.main.bundleURL.pathExtension == "bundle" &&
                        Bundle.main.object(forInfoDictionaryKey: "CFBundlePackageType") as? String == "BNDL",
                        "Product fixture must be a plain bundle, never a LaunchServices application host")
            try require(ResearchExchangePaths.bundleID == "com.academic-achievement.manager", "Test bundle does not expose production research routing identity")
            switch name {
            case "existing-work-analytics": try existingWorkAnalytics()
            case "workspace-navigation": try workspaceNavigation()
            case "submission-actions": try submissionActions()
            case "portal-presentation": try portalPresentation()
            case "fresh-import": try await freshImport()
            case "new-attachment": try await newAttachment()
            case "new-version": try await newVersion()
            case "repeated-request": try await repeatedRequest()
            case "incoming-handoff": try await incomingHandoff()
            case "incoming-receipt-recovery": try await incomingReceiptRecovery()
            case "incoming-index-recovery": try await incomingReceiptRecovery(indexInterrupted: true)
            case "ocr-review-metadata": try await ocrReviewMetadata()
            case "target-gone": try await targetGone()
            case "version-cas": try await versionCAS()
            case "selection-result": try await selectionResult()
            case "selection-target-gone": try await selectionTargetGone()
            case "selection-unbound-reference": try await selectionUnboundReference()
            case "ocr-managed-result": try await ocrManagedResult()
            case "ocr-json-managed-result": try await ocrManagedResult(includeJSON: true)
            case "ocr-legacy-envelope-retry": try await ocrManagedResult(includeJSON: true, legacyJob: true)
            case "attachment-recovery", "database-recovery", "index-recovery": try await recovery(name)
            default: throw Failure(description: "Unknown targeted product test")
            }
            print("PASS Product \(name)")
        } catch {
            fputs("FAIL Product: \(error)\n", stderr)
            exit(EXIT_FAILURE)
        }
    }
}
