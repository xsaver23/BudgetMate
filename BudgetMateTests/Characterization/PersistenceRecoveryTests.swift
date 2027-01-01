import Foundation
import CryptoKit
import SQLite3
import SwiftData
import XCTest
@testable import BudgetMate

@MainActor
final class PersistenceRecoveryTests: XCTestCase {
    private var testRoot: URL!
    private let fileManager = FileManager.default

    override func setUpWithError() throws {
        try super.setUpWithError()
        testRoot = fileManager.temporaryDirectory
            .appendingPathComponent("BudgetMatePR01BTests-" + UUID().uuidString, isDirectory: true)
        try fileManager.createDirectory(at: testRoot, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let testRoot {
            try? fileManager.removeItem(at: testRoot)
        }
        try super.tearDownWithError()
    }

    func testVerifiedArchiveRoundTripsCountsRelationshipsAndChecksums() throws {
        let storeURL = try makeStore()
        let companionURL = storeURL.deletingLastPathComponent()
            .appendingPathComponent(storeURL.lastPathComponent + "-support")
        try Data("support metadata".utf8).write(to: companionURL)
        let service = makeService()

        let result = try service.createSupportArchive(
            for: PersistenceController.descriptor(storeURL: storeURL),
            reason: "open failure / user requested support",
            failureCode: "test"
        )

        XCTAssertTrue(result.isRestorable)
        XCTAssertEqual(result.manifest.archiveFormatVersion, 1)
        XCTAssertEqual(result.manifest.schemaVersion, BudgetMateSchema.currentVersionString)
        XCTAssertEqual(result.manifest.sourceOpenStatus, "verified")
        XCTAssertTrue(result.manifest.files.contains { $0.kind == "primary" })
        XCTAssertTrue(result.manifest.files.contains { $0.kind == "companion" })
        let verification = try service.verifyArchive(at: result.archiveURL)
        XCTAssertEqual(verification.snapshot.transactionCount, 1)
        XCTAssertEqual(verification.snapshot.splitCount, 3)
        XCTAssertEqual(verification.snapshot.settlementCount, 1)
        XCTAssertFalse(verification.snapshot.relationshipDigest.isEmpty)

        try addTransaction(to: storeURL, title: "Temporary local edit")
        XCTAssertEqual(try snapshot(at: storeURL).transactionCount, 2)

        _ = try service.restoreArchive(
            at: result.archiveURL,
            to: PersistenceController.descriptor(storeURL: storeURL)
        )
        let restored = try snapshot(at: storeURL)
        XCTAssertEqual(restored, verification.snapshot)
    }

    func testV1ArchiveVerifyTwiceAndRestoreNeverMutatesArchiveChecksums() throws {
        let sourceDirectory = testRoot.appendingPathComponent("legacy-source", isDirectory: true)
        let targetDirectory = testRoot.appendingPathComponent("legacy-target", isDirectory: true)
        try fileManager.createDirectory(at: sourceDirectory, withIntermediateDirectories: true)
        try fileManager.createDirectory(at: targetDirectory, withIntermediateDirectories: true)
        let sourceStoreURL = sourceDirectory.appendingPathComponent("BudgetMate.store")
        try makeStableLegacyFixture(at: sourceStoreURL)

        let service = makeService()
        let legacyDescriptor = PersistenceStoreDescriptor(
            storeURL: sourceStoreURL,
            schemaVersion: "1.0.0"
        )
        let archive = try service.createSupportArchive(
            for: legacyDescriptor,
            reason: "legacy verification test",
            failureCode: "test"
        )
        XCTAssertTrue(archive.isRestorable)
        XCTAssertEqual(archive.manifest.schemaVersion, "1.0.0")

        let checksumsBefore = try archiveChecksums(
            at: archive.archiveURL,
            manifest: archive.manifest
        )
        let firstVerification = try service.verifyArchive(at: archive.archiveURL)
        XCTAssertEqual(firstVerification.snapshot.transactionCount, 2)
        XCTAssertEqual(firstVerification.snapshot.splitCount, 3)
        XCTAssertEqual(firstVerification.snapshot.settlementCount, 1)
        XCTAssertEqual(
            try archiveChecksums(at: archive.archiveURL, manifest: archive.manifest),
            checksumsBefore
        )

        let secondVerification = try service.verifyArchive(at: archive.archiveURL)
        XCTAssertEqual(secondVerification.manifest, firstVerification.manifest)
        XCTAssertEqual(secondVerification.snapshot, firstVerification.snapshot)
        XCTAssertEqual(
            try archiveChecksums(at: archive.archiveURL, manifest: archive.manifest),
            checksumsBefore
        )

        let restoredStoreURL = targetDirectory.appendingPathComponent("BudgetMate.store")
        let restored = try service.restoreArchive(
            at: archive.archiveURL,
            to: PersistenceStoreDescriptor(
                storeURL: restoredStoreURL,
                schemaVersion: "1.0.0"
            )
        )
        XCTAssertEqual(restored.manifest, firstVerification.manifest)
        XCTAssertEqual(restored.snapshot, firstVerification.snapshot)
        XCTAssertEqual(
            try service.verifyStoreForTesting(
                at: restoredStoreURL,
                schemaVersion: "1.0.0"
            ),
            firstVerification.snapshot
        )
        let primary = try XCTUnwrap(archive.manifest.files.first { $0.kind == "primary" })
        XCTAssertEqual(try sha256(at: restoredStoreURL), primary.sha256)
        XCTAssertEqual(
            try archiveChecksums(at: archive.archiveURL, manifest: archive.manifest),
            checksumsBefore
        )
    }

    func testLegacyPhysicalMetadataMapsOnlyProvenCloudVersionAndRoundTripsSchema3() throws {
        let sourceDirectory = testRoot.appendingPathComponent("legacy-physical", isDirectory: true)
        let targetDirectory = testRoot.appendingPathComponent("legacy-physical-target", isDirectory: true)
        try fileManager.createDirectory(at: sourceDirectory, withIntermediateDirectories: true)
        try fileManager.createDirectory(at: targetDirectory, withIntermediateDirectories: true)
        let sourceStoreURL = sourceDirectory.appendingPathComponent("BudgetMate.store")
        try makeStableLegacyFixture(at: sourceStoreURL)
        try installLegacyPhysicalMetadata(at: sourceStoreURL, pending: false)
        let sourceBefore = try artifactBytes(for: sourceStoreURL)

        let service = makeService()
        let result = try service.createSchema3RecoveryArchive(
            for: PersistenceStoreDescriptor(storeURL: sourceStoreURL, schemaVersion: "1.0.0"),
            reason: "synthetic legacy metadata contract",
            failureCode: "test"
        )

        XCTAssertTrue(result.isRestorable)
        XCTAssertEqual(result.manifest.schemaVersion, BudgetMateSchema.currentVersionString)
        let status = try XCTUnwrap(result.manifest.legacyMetadataStatus)
        XCTAssertEqual(status.transactionRowCount, 2)
        XCTAssertEqual(status.settlementRowCount, 1)
        XCTAssertEqual(status.pendingRowCount, 0)
        XCTAssertFalse(status.requiresManualReview)
        XCTAssertTrue(status.cloudRowVersionMapping.contains("rowVersion"))
        XCTAssertTrue(status.pendingMutationMapping.contains("no-v3-mapping"))

        let verification = try service.verifyArchive(at: result.archiveURL)
        XCTAssertEqual(verification.snapshot.transactionCount, 2)
        XCTAssertEqual(verification.snapshot.splitCount, 3)
        XCTAssertEqual(verification.snapshot.settlementCount, 1)

        let restoredURL = targetDirectory.appendingPathComponent("BudgetMate.store")
        _ = try service.restoreArchive(
            at: result.archiveURL,
            to: PersistenceStoreDescriptor(storeURL: restoredURL)
        )
        let restored = try PersistenceController(storeURL: restoredURL)
        let restoredTransactions = try restored.container.mainContext.fetch(
            FetchDescriptor<Transaction>()
        ).sorted { $0.id.uuidString < $1.id.uuidString }
        let restoredSettlements = try restored.container.mainContext.fetch(
            FetchDescriptor<Settlement>()
        )
        XCTAssertEqual(restoredTransactions.map(\.rowVersion), [17, 17])
        XCTAssertEqual(restoredSettlements.map(\.rowVersion), [19])
        XCTAssertTrue(restoredTransactions.allSatisfy { $0.lastMutationId == nil })
        XCTAssertEqual(restoredTransactions.filter(\.needsSync).count, 1)
        XCTAssertEqual(restoredSettlements.filter(\.needsSync).count, 1)
        XCTAssertEqual(try artifactBytes(for: sourceStoreURL), sourceBefore)
        let transactionColumns = try sqliteColumns(for: "ZTRANSACTION", at: sourceStoreURL)
        let settlementColumns = try sqliteColumns(for: "ZSETTLEMENT", at: sourceStoreURL)
        for column in ["ZCLOUDROWVERSION", "ZPENDINGMUTATIONID", "ZNEEDSSYNC"] {
            XCTAssertTrue(transactionColumns.contains(column))
            XCTAssertTrue(settlementColumns.contains(column))
        }
    }

    func testLegacyPendingMetadataIsOpaqueAndRestoreFailsClosedWithoutMutatingTarget() throws {
        let sourceDirectory = testRoot.appendingPathComponent("legacy-pending", isDirectory: true)
        let targetDirectory = testRoot.appendingPathComponent("legacy-pending-target", isDirectory: true)
        try fileManager.createDirectory(at: sourceDirectory, withIntermediateDirectories: true)
        try fileManager.createDirectory(at: targetDirectory, withIntermediateDirectories: true)
        let sourceStoreURL = sourceDirectory.appendingPathComponent("BudgetMate.store")
        try makeStableLegacyFixture(at: sourceStoreURL)
        try installLegacyPhysicalMetadata(at: sourceStoreURL, pending: true)

        let service = makeService()
        let result = try service.createSchema3RecoveryArchive(
            for: PersistenceStoreDescriptor(storeURL: sourceStoreURL, schemaVersion: "1.0.0"),
            reason: "synthetic pending metadata contract",
            failureCode: "test"
        )
        XCTAssertFalse(result.isRestorable)
        let status = try XCTUnwrap(result.manifest.legacyMetadataStatus)
        XCTAssertEqual(status.pendingRowCount, 1)
        XCTAssertTrue(status.requiresManualReview)
        XCTAssertTrue(status.pendingMutationMapping.contains("opaque"))
        XCTAssertNoThrow(try service.verifyArchive(at: result.archiveURL))

        let targetURL = targetDirectory.appendingPathComponent("BudgetMate.store")
        let targetMarker = targetDirectory.appendingPathComponent("must-remain-untouched.txt")
        try Data("untouched".utf8).write(to: targetMarker)
        XCTAssertThrowsError(
            try service.restoreArchive(
                at: result.archiveURL,
                to: PersistenceStoreDescriptor(storeURL: targetURL)
            )
        ) { error in
            guard case PersistenceRecoveryError.legacyMetadataReviewRequired = error else {
                return XCTFail("Expected the opaque pending metadata guard")
            }
        }
        XCTAssertFalse(fileManager.fileExists(atPath: targetURL.path))
        XCTAssertEqual(try Data(contentsOf: targetMarker), Data("untouched".utf8))
    }

    func testReviewedPendingResolutionRequiresExactDigestsAndPreservesFreshMutationInvariants() throws {
        let sourceDirectory = testRoot.appendingPathComponent("legacy-reviewed", isDirectory: true)
        let targetDirectory = testRoot.appendingPathComponent("legacy-reviewed-target", isDirectory: true)
        try fileManager.createDirectory(at: sourceDirectory, withIntermediateDirectories: true)
        try fileManager.createDirectory(at: targetDirectory, withIntermediateDirectories: true)
        let sourceStoreURL = sourceDirectory.appendingPathComponent("BudgetMate.store")
        try makeStableLegacyFixture(at: sourceStoreURL)
        try installLegacyPhysicalMetadata(at: sourceStoreURL, pending: true)
        try executeSQL(
            "UPDATE \"ZTRANSACTION\" SET \"ZCLOUDROWVERSION\" = 0, \"ZNEEDSSYNC\" = 1 "
                + "WHERE \"Z_PK\" = (SELECT MIN(\"Z_PK\") FROM \"ZTRANSACTION\");",
            at: sourceStoreURL
        )
        let sourceBefore = try artifactBytes(for: sourceStoreURL)
        let service = makeService()
        let token = try service.legacyMetadataReviewToken(
            for: PersistenceStoreDescriptor(storeURL: sourceStoreURL, schemaVersion: "1.0.0")
        )
        XCTAssertEqual(token.pendingRowCount, 1)
        XCTAssertEqual(try artifactBytes(for: sourceStoreURL), sourceBefore)
        let resolution = PersistenceLegacyMetadataResolution(
            decision: PersistenceLegacyMetadataResolution.retryWithFreshGateCMutationID,
            sourceArtifactFingerprint: token.sourceArtifactFingerprint,
            sourceMetadataFingerprint: token.sourceMetadataFingerprint
        )

        let result = try service.createSchema3RecoveryArchive(
            for: PersistenceStoreDescriptor(storeURL: sourceStoreURL, schemaVersion: "1.0.0"),
            reason: "synthetic reviewed pending metadata contract",
            failureCode: "test",
            reviewedResolution: resolution
        )
        XCTAssertTrue(result.isRestorable)
        let status = try XCTUnwrap(result.manifest.legacyMetadataStatus)
        XCTAssertFalse(status.requiresManualReview)
        XCTAssertEqual(status.reviewedResolution, resolution)
        XCTAssertEqual(status.sourceMetadataFingerprint, token.sourceMetadataFingerprint)
        XCTAssertTrue(
            result.manifest.sanitizedDiagnostics.message.contains("fresh Gate C mutation ID")
        )
        _ = try service.verifyArchive(at: result.archiveURL)

        let restoredURL = targetDirectory.appendingPathComponent("BudgetMate.store")
        _ = try service.restoreArchive(
            at: result.archiveURL,
            to: PersistenceStoreDescriptor(storeURL: restoredURL)
        )
        let restored = try PersistenceController(storeURL: restoredURL)
        let restoredTransactions = try restored.container.mainContext.fetch(
            FetchDescriptor<Transaction>()
        )
        let reviewedTransaction = try XCTUnwrap(restoredTransactions.first(where: \.needsSync))
        XCTAssertNil(reviewedTransaction.rowVersion)
        XCTAssertNil(reviewedTransaction.lastMutationId)
        XCTAssertTrue(reviewedTransaction.needsSync)
        XCTAssertEqual(reviewedTransaction.rowVersion == nil ? "insert" : "update", "insert")
        XCTAssertTrue(restoredTransactions.allSatisfy { $0.lastMutationId == nil })
        XCTAssertEqual(try artifactBytes(for: sourceStoreURL), sourceBefore)

        var changedResolution = resolution
        changedResolution = PersistenceLegacyMetadataResolution(
            decision: changedResolution.decision,
            sourceArtifactFingerprint: changedResolution.sourceArtifactFingerprint,
            sourceMetadataFingerprint: String(repeating: "0", count: 64)
        )
        let changedTarget = targetDirectory.appendingPathComponent("changed-digest.store")
        XCTAssertThrowsError(
            try service.createSchema3RecoveryArchive(
                for: PersistenceStoreDescriptor(storeURL: sourceStoreURL, schemaVersion: "1.0.0"),
                reason: "synthetic changed review digest",
                failureCode: "test",
                reviewedResolution: changedResolution
            )
        ) { error in
            guard case PersistenceRecoveryError.legacyMetadataMismatch = error else {
                return XCTFail("Expected changed digest to refuse the reviewed resolution")
            }
        }
        XCTAssertFalse(fileManager.fileExists(atPath: changedTarget.path))
        XCTAssertEqual(try artifactBytes(for: sourceStoreURL), sourceBefore)
    }

    func testReviewedResolutionRefusesNonzeroOrCleanOpaquePendingRows() throws {
        for invalidCase in ["nonzero-version", "clean-row"] {
            let sourceDirectory = testRoot.appendingPathComponent(
                "invalid-reviewed-" + invalidCase,
                isDirectory: true
            )
            try fileManager.createDirectory(at: sourceDirectory, withIntermediateDirectories: true)
            let sourceStoreURL = sourceDirectory.appendingPathComponent("BudgetMate.store")
            try makeStableLegacyFixture(at: sourceStoreURL)
            try installLegacyPhysicalMetadata(at: sourceStoreURL, pending: true)
            if invalidCase == "clean-row" {
                try executeSQL(
                    "UPDATE \"ZTRANSACTION\" SET \"ZCLOUDROWVERSION\" = 0, \"ZNEEDSSYNC\" = 0 "
                        + "WHERE \"Z_PK\" = (SELECT MIN(\"Z_PK\") FROM \"ZTRANSACTION\");",
                    at: sourceStoreURL
                )
            }
            let service = makeService()
            let descriptor = PersistenceStoreDescriptor(
                storeURL: sourceStoreURL,
                schemaVersion: "1.0.0"
            )
            let token = try service.legacyMetadataReviewToken(for: descriptor)
            let resolution = PersistenceLegacyMetadataResolution(
                decision: PersistenceLegacyMetadataResolution.retryWithFreshGateCMutationID,
                sourceArtifactFingerprint: token.sourceArtifactFingerprint,
                sourceMetadataFingerprint: token.sourceMetadataFingerprint
            )
            XCTAssertThrowsError(
                try service.createSchema3RecoveryArchive(
                    for: descriptor,
                    reason: "synthetic invalid reviewed pending metadata",
                    failureCode: "test",
                    reviewedResolution: resolution
                )
            ) { error in
                guard case PersistenceRecoveryError.legacyMetadataMismatch = error else {
                    return XCTFail("Expected (invalidCase) pending metadata to refuse resolution")
                }
            }
        }
    }

    func testAuthorizedLegacyRecoveryRehearsalWhenEnvironmentIsProvided() throws {
        guard let sourceContainerPath = ProcessInfo.processInfo.environment[
            "BUDGETMATE_RECOVERY_SOURCE_CONTAINER"
        ], let outputPath = ProcessInfo.processInfo.environment[
            "BUDGETMATE_RECOVERY_OUTPUT_DIRECTORY"
        ] else {
            throw XCTSkip("Authorized recovery source/output not provided")
        }

        let sourceContainer = URL(fileURLWithPath: sourceContainerPath, isDirectory: true)
        let freshCopy = testRoot.appendingPathComponent("authorized-source-copy", isDirectory: true)
        try fileManager.copyItem(at: sourceContainer, to: freshCopy)
        let storeURL = freshCopy
            .appendingPathComponent("Library", isDirectory: true)
            .appendingPathComponent("Application Support", isDirectory: true)
            .appendingPathComponent("default.store")
        let before = try artifactBytes(for: storeURL)
        let outputDirectory = URL(fileURLWithPath: outputPath, isDirectory: true)
        try fileManager.createDirectory(at: outputDirectory, withIntermediateDirectories: true)

        let service = PersistenceRecoveryService(
            fileManager: fileManager,
            archiveDirectory: outputDirectory
        )
        let descriptor = PersistenceStoreDescriptor(storeURL: storeURL, schemaVersion: "1.0.0")
        let reviewToken = try service.legacyMetadataReviewToken(for: descriptor)
        let reviewedResolution: PersistenceLegacyMetadataResolution?
        if ProcessInfo.processInfo.environment["BUDGETMATE_RECOVERY_REVIEWED_RESOLUTION"]
            == PersistenceLegacyMetadataResolution.retryWithFreshGateCMutationID {
            let expectedArtifact = ProcessInfo.processInfo.environment[
                "BUDGETMATE_RECOVERY_EXPECTED_SOURCE_ARTIFACT_FINGERPRINT"
            ]
            let expectedMetadata = ProcessInfo.processInfo.environment[
                "BUDGETMATE_RECOVERY_EXPECTED_SOURCE_METADATA_FINGERPRINT"
            ]
            guard expectedArtifact == reviewToken.sourceArtifactFingerprint,
                  expectedMetadata == reviewToken.sourceMetadataFingerprint else {
                throw PersistenceRecoveryError.legacyMetadataMismatch
            }
            reviewedResolution = PersistenceLegacyMetadataResolution(
                decision: PersistenceLegacyMetadataResolution.retryWithFreshGateCMutationID,
                sourceArtifactFingerprint: reviewToken.sourceArtifactFingerprint,
                sourceMetadataFingerprint: reviewToken.sourceMetadataFingerprint
            )
        } else {
            reviewedResolution = nil
        }
        let result = try service.createSchema3RecoveryArchive(
            for: descriptor,
            reason: "owner-authorized read-only recovery rehearsal",
            failureCode: "authorized-rehearsal",
            reviewedResolution: reviewedResolution
        )
        let verification = try service.verifyArchive(at: result.archiveURL)
        XCTAssertEqual(verification.manifest.schemaVersion, BudgetMateSchema.currentVersionString)
        XCTAssertEqual(try artifactBytes(for: storeURL), before)
        let status = try XCTUnwrap(verification.manifest.legacyMetadataStatus)
        XCTAssertEqual(status.reviewedResolution, reviewedResolution)
        XCTAssertEqual(status.requiresManualReview, reviewToken.pendingRowCount > 0 && reviewedResolution == nil)

        let evidence: [String: Any] = [
            "status": reviewedResolution == nil ? "PASS_VERIFIED_FAIL_CLOSED" : "PASS_VERIFIED_REVIEWED_RESOLUTION",
            "schemaVersion": verification.manifest.schemaVersion,
            "archiveFormatVersion": verification.manifest.archiveFormatVersion,
            "transactionCount": verification.snapshot.transactionCount,
            "splitCount": verification.snapshot.splitCount,
            "settlementCount": verification.snapshot.settlementCount,
            "pendingRowCount": status.pendingRowCount,
            "requiresManualReview": status.requiresManualReview,
            "reviewedResolution": reviewedResolution?.decision ?? "none",
            "resolutionDigestBound": reviewedResolution.map { $0.sourceArtifactFingerprint == reviewToken.sourceArtifactFingerprint
                && $0.sourceMetadataFingerprint == reviewToken.sourceMetadataFingerprint } ?? false,
            "sourceUntouched": true,
            "originalBackupOpened": false,
            "ownerDataLogged": false
        ]
        let evidenceURL = outputDirectory.appendingPathComponent("recovery-evidence.json")
        let evidenceData = try JSONSerialization.data(withJSONObject: evidence, options: [.sortedKeys])
        try evidenceData.write(to: evidenceURL, options: [.atomic])
        try fileManager.setAttributes(
            [.posixPermissions: NSNumber(value: 0o600)],
            ofItemAtPath: evidenceURL.path
        )
    }

    func testCorruptArchiveIsRejectedBeforeActiveStoreChanges() throws {
        let storeURL = try makeStore()
        let descriptor = PersistenceController.descriptor(storeURL: storeURL)
        let service = makeService()
        let result = try service.createSupportArchive(
            for: descriptor,
            reason: "test",
            failureCode: "test"
        )
        let before = try Data(contentsOf: storeURL)
        let primary = try XCTUnwrap(result.manifest.files.first { $0.kind == "primary" })
        let payload = result.archiveURL.appendingPathComponent(primary.relativePath)
        var corrupted = try Data(contentsOf: payload)
        corrupted.append(0xFF)
        try corrupted.write(to: payload)

        XCTAssertThrowsError(try service.restoreArchive(at: result.archiveURL, to: descriptor))
        XCTAssertEqual(try Data(contentsOf: storeURL), before)
    }

    func testTraversalAndUnexpectedArchiveEntriesAreRejected() throws {
        let storeURL = try makeStore()
        let service = makeService()
        let result = try service.createSupportArchive(
            for: PersistenceController.descriptor(storeURL: storeURL),
            reason: "test",
            failureCode: "test"
        )

        let traversal = try copyArchive(result.archiveURL, named: "traversal")
        var traversalManifest = result.manifest
        let original = try XCTUnwrap(traversalManifest.files.first)
        let replacement = PersistenceArchiveFile(
            relativePath: "payload/../escape",
            targetRelativePath: original.targetRelativePath,
            originalFilename: original.originalFilename,
            kind: original.kind,
            byteSize: original.byteSize,
            sha256: original.sha256
        )
        var files = traversalManifest.files
        files[0] = replacement
        traversalManifest = PersistenceArchiveManifest(
            archiveFormatVersion: traversalManifest.archiveFormatVersion,
            schemaVersion: traversalManifest.schemaVersion,
            appVersion: traversalManifest.appVersion,
            appBuild: traversalManifest.appBuild,
            createdAt: traversalManifest.createdAt,
            reason: traversalManifest.reason,
            sourceOpenStatus: traversalManifest.sourceOpenStatus,
            sourceStoreFilename: traversalManifest.sourceStoreFilename,
            sourceArtifactFingerprint: traversalManifest.sourceArtifactFingerprint,
            files: files,
            snapshot: traversalManifest.snapshot,
            sanitizedDiagnostics: traversalManifest.sanitizedDiagnostics,
            legacyMetadataStatus: traversalManifest.legacyMetadataStatus
        )
        try writeJSON(traversalManifest, to: traversal.appendingPathComponent("manifest.json"))
        XCTAssertThrowsError(try service.verifyArchive(at: traversal))

        let unexpected = try copyArchive(result.archiveURL, named: "unexpected")
        try Data("unexpected".utf8).write(to: unexpected.appendingPathComponent("unexpected.txt"))
        XCTAssertThrowsError(try service.verifyArchive(at: unexpected))
    }

    func testSymlinkInsideArchiveIsRejected() throws {
        let storeURL = try makeStore()
        let service = makeService()
        let result = try service.createSupportArchive(
            for: PersistenceController.descriptor(storeURL: storeURL),
            reason: "test",
            failureCode: "test"
        )
        let symlinkArchive = try copyArchive(result.archiveURL, named: "symlink")
        let primary = try XCTUnwrap(result.manifest.files.first { $0.kind == "primary" })
        let target = symlinkArchive.appendingPathComponent(primary.relativePath)
        try fileManager.removeItem(at: target)
        try fileManager.createSymbolicLink(
            at: target,
            withDestinationURL: storeURL
        )
        XCTAssertThrowsError(try service.verifyArchive(at: symlinkArchive))
    }

    func testResetRequiresCurrentVerifiedArchive() throws {
        let storeURL = try makeStore()
        let descriptor = PersistenceController.descriptor(storeURL: storeURL)
        let service = makeService()
        let before = try snapshot(at: storeURL)
        let missingArchive = testRoot.appendingPathComponent("missing.budgetmatearchive")

        XCTAssertThrowsError(
            try service.resetLocalCache(
                for: descriptor,
                requiringVerifiedArchive: missingArchive
            )
        )
        XCTAssertEqual(try snapshot(at: storeURL), before)
    }

    func testVerifiedResetProducesEmptyStoreAndPreservesArchive() throws {
        // Close the fixture writer before fingerprinting its SQLite sidecars.
        let storeURL = try autoreleasepool { try makeStore() }
        let descriptor = PersistenceController.descriptor(storeURL: storeURL)
        let service = makeService()
        let archive = try service.createSupportArchive(
            for: descriptor,
            reason: "test",
            failureCode: "test"
        )

        try service.resetLocalCache(
            for: descriptor,
            requiringVerifiedArchive: archive.archiveURL
        )

        let empty = try snapshot(at: storeURL)
        XCTAssertEqual(empty.transactionCount, 0)
        XCTAssertEqual(empty.splitCount, 0)
        XCTAssertEqual(empty.settlementCount, 0)
        XCTAssertTrue(fileManager.fileExists(atPath: archive.archiveURL.path))
        XCTAssertEqual(try service.verifyArchive(at: archive.archiveURL).snapshot.transactionCount, 1)
    }

    func testResetRejectsStaleArchiveAfterCurrentStoreMutation() throws {
        let storeURL = try makeStore()
        let descriptor = PersistenceController.descriptor(storeURL: storeURL)
        let service = makeService()
        let archive = try service.createSupportArchive(
            for: descriptor,
            reason: "test",
            failureCode: "test"
        )

        try addTransaction(to: storeURL, title: "Changed after archive")
        let currentBytes = try Data(contentsOf: storeURL)
        let currentSnapshot = try snapshot(at: storeURL)

        XCTAssertThrowsError(
            try service.resetLocalCache(
                for: descriptor,
                requiringVerifiedArchive: archive.archiveURL
            )
        )
        XCTAssertEqual(try Data(contentsOf: storeURL), currentBytes)
        XCTAssertEqual(try snapshot(at: storeURL), currentSnapshot)
    }

    func testResetRejectsDifferentStoreWithSameFilename() throws {
        let firstDirectory = testRoot.appendingPathComponent("first", isDirectory: true)
        let secondDirectory = testRoot.appendingPathComponent("second", isDirectory: true)
        try fileManager.createDirectory(at: firstDirectory, withIntermediateDirectories: true)
        try fileManager.createDirectory(at: secondDirectory, withIntermediateDirectories: true)
        let currentStoreURL = try makeStore(in: firstDirectory)
        let otherStoreURL = try makeStore(in: secondDirectory)
        try addTransaction(to: otherStoreURL, title: "Different store")

        let service = makeService()
        let archive = try service.createSupportArchive(
            for: PersistenceController.descriptor(storeURL: otherStoreURL),
            reason: "test",
            failureCode: "test"
        )
        let descriptor = PersistenceController.descriptor(storeURL: currentStoreURL)
        let currentBytes = try Data(contentsOf: currentStoreURL)

        XCTAssertThrowsError(
            try service.resetLocalCache(
                for: descriptor,
                requiringVerifiedArchive: archive.archiveURL
            )
        )
        XCTAssertEqual(try Data(contentsOf: currentStoreURL), currentBytes)
        XCTAssertEqual(try snapshot(at: currentStoreURL).transactionCount, 1)
    }

    func testJournalPhasesRecoverWithoutTouchingUnrelatedFiles() throws {
        let phases = ["prepared", "oldArtifactsMoved", "newArtifactsMoved", "validated"]
        for phase in phases {
            let phaseDirectory = testRoot.appendingPathComponent(phase, isDirectory: true)
            try fileManager.createDirectory(at: phaseDirectory, withIntermediateDirectories: true)
            let storeURL = try makeStore(in: phaseDirectory)
            let descriptor = PersistenceController.descriptor(storeURL: storeURL)
            let originalBytes = try Data(contentsOf: storeURL)
            let unrelatedURL = phaseDirectory.appendingPathComponent("unrelated.txt")
            let unrelatedBytes = Data("must remain untouched".utf8)
            try unrelatedBytes.write(to: unrelatedURL)

            let stageName = ".budgetmate-restore-" + UUID().uuidString
            let backupName = ".budgetmate-rollback-" + UUID().uuidString
            let stageDirectory = phaseDirectory.appendingPathComponent(stageName, isDirectory: true)
            let backupDirectory = phaseDirectory.appendingPathComponent(backupName, isDirectory: true)
            if phase != "prepared" {
                try fileManager.createDirectory(at: stageDirectory, withIntermediateDirectories: true)
                try fileManager.createDirectory(at: backupDirectory, withIntermediateDirectories: true)
                try fileManager.moveItem(
                    at: storeURL,
                    to: backupDirectory.appendingPathComponent(storeURL.lastPathComponent)
                )
                if phase == "newArtifactsMoved" || phase == "validated" {
                    try Data("new active bytes".utf8).write(to: storeURL)
                }
            }

            try writeJournal(
                PersistenceReplacementJournal(
                    phase: phase,
                    storeFilename: storeURL.lastPathComponent,
                    stageDirectoryName: stageName,
                    backupDirectoryName: backupName,
                    oldTargets: [storeURL.lastPathComponent],
                    newTargets: [storeURL.lastPathComponent]
                ),
                for: descriptor
            )

            try PersistenceRecoveryService.recoverInterruptedReplacement(for: descriptor)
            if phase == "validated" {
                XCTAssertEqual(try Data(contentsOf: storeURL), Data("new active bytes".utf8))
            } else {
                XCTAssertEqual(try Data(contentsOf: storeURL), originalBytes)
            }
            XCTAssertEqual(try Data(contentsOf: unrelatedURL), unrelatedBytes)
            XCTAssertFalse(fileManager.fileExists(atPath: PersistenceRecoveryService.journalURLForTesting(for: descriptor).path))
        }
    }

    func testTamperedJournalRejectsMalformedNamesAndTargetsBeforeMutation() throws {
        let cases = [
            (
                stage: ".budgetmate-evil-" + UUID().uuidString,
                backup: ".budgetmate-rollback-" + UUID().uuidString,
                target: "BudgetMate.store"
            ),
            (
                stage: ".budgetmate-restore-" + UUID().uuidString,
                backup: ".budgetmate-evil-" + UUID().uuidString,
                target: "BudgetMate.store"
            ),
            (
                stage: ".budgetmate-restore-" + UUID().uuidString,
                backup: ".budgetmate-rollback-" + UUID().uuidString,
                target: "unrelated.txt"
            ),
            (
                stage: ".budgetmate-restore-" + UUID().uuidString,
                backup: ".budgetmate-rollback-" + UUID().uuidString,
                target: "../unrelated.txt"
            )
        ]
        for (index, item) in cases.enumerated() {
            let caseDirectory = testRoot.appendingPathComponent("tampered-\(index)", isDirectory: true)
            try fileManager.createDirectory(at: caseDirectory, withIntermediateDirectories: true)
            let storeURL = try makeStore(in: caseDirectory)
            let descriptor = PersistenceController.descriptor(storeURL: storeURL)
            let originalBytes = try Data(contentsOf: storeURL)
            let unrelatedURL = caseDirectory.appendingPathComponent("unrelated.txt")
            let unrelatedBytes = Data("unrelated".utf8)
            try unrelatedBytes.write(to: unrelatedURL)

            try writeJournal(
                PersistenceReplacementJournal(
                    phase: "prepared",
                    storeFilename: storeURL.lastPathComponent,
                    stageDirectoryName: item.stage,
                    backupDirectoryName: item.backup,
                    oldTargets: [item.target],
                    newTargets: [item.target]
                ),
                for: descriptor
            )

            XCTAssertThrowsError(try PersistenceRecoveryService.recoverInterruptedReplacement(for: descriptor))
            XCTAssertEqual(try Data(contentsOf: storeURL), originalBytes)
            XCTAssertEqual(try Data(contentsOf: unrelatedURL), unrelatedBytes)
            XCTAssertTrue(fileManager.fileExists(atPath: PersistenceRecoveryService.journalURLForTesting(for: descriptor).path))
        }
    }

    func testJournalRecoveryRejectsMissingBackupsBeforeMutation() throws {
        for phase in ["oldArtifactsMoved", "newArtifactsMoved"] {
            let directory = testRoot.appendingPathComponent("missing-backup-" + phase, isDirectory: true)
            try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
            let storeURL = directory.appendingPathComponent("BudgetMate.store")
            let activeBytes = Data(("active-" + phase).utf8)
            try activeBytes.write(to: storeURL)
            let unrelatedURL = directory.appendingPathComponent("unrelated.txt")
            let unrelatedBytes = Data("leave me alone".utf8)
            try unrelatedBytes.write(to: unrelatedURL)
            let descriptor = PersistenceController.descriptor(storeURL: storeURL)
            let stageName = ".budgetmate-restore-" + UUID().uuidString
            let backupName = ".budgetmate-rollback-" + UUID().uuidString
            try fileManager.createDirectory(
                at: directory.appendingPathComponent(stageName),
                withIntermediateDirectories: true
            )
            try fileManager.createDirectory(
                at: directory.appendingPathComponent(backupName),
                withIntermediateDirectories: true
            )
            try writeJournal(
                PersistenceReplacementJournal(
                    phase: phase,
                    storeFilename: storeURL.lastPathComponent,
                    stageDirectoryName: stageName,
                    backupDirectoryName: backupName,
                    oldTargets: [storeURL.lastPathComponent],
                    newTargets: [storeURL.lastPathComponent]
                ),
                for: descriptor
            )
            let journalURL = PersistenceRecoveryService.journalURLForTesting(for: descriptor)

            XCTAssertThrowsError(
                try PersistenceRecoveryService.recoverInterruptedReplacement(for: descriptor)
            )
            XCTAssertEqual(try Data(contentsOf: storeURL), activeBytes)
            XCTAssertEqual(try Data(contentsOf: unrelatedURL), unrelatedBytes)
            XCTAssertTrue(fileManager.fileExists(atPath: journalURL.path))
        }
    }

    func testRestoreRejectsOrphanedSidecarWhenPrimaryIsMissing() throws {
        let sourceDirectory = testRoot.appendingPathComponent("source", isDirectory: true)
        let targetDirectory = testRoot.appendingPathComponent("target", isDirectory: true)
        try fileManager.createDirectory(at: sourceDirectory, withIntermediateDirectories: true)
        try fileManager.createDirectory(at: targetDirectory, withIntermediateDirectories: true)
        let sourceStoreURL = try makeStore(in: sourceDirectory)
        let service = makeService()
        let archive = try service.createSupportArchive(
            for: PersistenceController.descriptor(storeURL: sourceStoreURL),
            reason: "test",
            failureCode: "test"
        )
        let targetStoreURL = targetDirectory.appendingPathComponent(sourceStoreURL.lastPathComponent)
        let sidecarURL = targetDirectory.appendingPathComponent(targetStoreURL.lastPathComponent + "-wal")
        let sidecarBytes = Data("orphaned sidecar".utf8)
        try sidecarBytes.write(to: sidecarURL)

        XCTAssertThrowsError(
            try service.restoreArchive(
                at: archive.archiveURL,
                to: PersistenceController.descriptor(storeURL: targetStoreURL)
            )
        )
        XCTAssertFalse(fileManager.fileExists(atPath: targetStoreURL.path))
        XCTAssertEqual(try Data(contentsOf: sidecarURL), sidecarBytes)
    }

    func testInjectedOpenFailureProducesFailedStateWithoutFatalError() throws {
        let storeURL = testRoot.appendingPathComponent("BudgetMate.store")
        let descriptor = PersistenceController.descriptor(storeURL: storeURL)
        let factory = ClosurePersistenceContainerFactory {
            throw PersistenceOpenFailure(
                descriptor: descriptor,
                reason: .injectedForTesting
            )
        }
        let coordinator = PersistenceStartupCoordinator(
            factory: factory,
            recoveryService: makeService()
        )

        guard case .failed(let context) = coordinator.state else {
            return XCTFail("Injected opening failure should be represented as failed state")
        }
        XCTAssertEqual(context.reason, .injectedForTesting)
        XCTAssertEqual(context.diagnostics.storeFilename, "BudgetMate.store")
        XCTAssertFalse(coordinator.isWorking)
    }

    func testUnreadableStorePublishesLabeledSupportOnlyArchive() throws {
        let storeURL = try makeSyntheticStore(named: "unreadable", bytes: invalidStoreBytes)
        let coordinator = makeFailedCoordinator(for: storeURL)
        guard case .failed(let context) = coordinator.state else {
            return XCTFail("Injected opening failure should be represented as failed state")
        }
        XCTAssertEqual(context.reason, .injectedForTesting)

        coordinator.createSupportArchive()

        let archiveURL = try XCTUnwrap(
            coordinator.latestArchiveURL,
            coordinator.feedbackMessage ?? "no feedback"
        )
        XCTAssertNil(coordinator.verifiedArchiveURL)
        XCTAssertFalse(coordinator.isWorking)
        XCTAssertEqual(coordinator.feedbackMessage?.hasPrefix("Support-only archive created."), true)
        XCTAssertTrue(archiveURL.lastPathComponent.hasPrefix("BudgetMate-SupportOnly-"))

        let manifest = try readManifest(at: archiveURL)
        XCTAssertEqual(manifest.sourceOpenStatus, "unverified")
        XCTAssertNil(manifest.snapshot)
        XCTAssertNil(manifest.legacyMetadataStatus)
        XCTAssertEqual(manifest.sanitizedDiagnostics.operation, "create-support-only-archive")
        XCTAssertTrue(manifest.sanitizedDiagnostics.message.hasPrefix("Support only."))
        XCTAssertEqual(manifest.files.count, 1)
        let primary = try XCTUnwrap(manifest.files.first)
        XCTAssertEqual(primary.kind, "primary")
        XCTAssertEqual(primary.byteSize, 4096)
        XCTAssertEqual(primary.sha256, try sha256(at: storeURL))
        XCTAssertEqual(
            try Data(contentsOf: archiveURL.appendingPathComponent(primary.relativePath)),
            invalidStoreBytes
        )

        XCTAssertEqual(try Data(contentsOf: storeURL), invalidStoreBytes)
        XCTAssertEqual(try directoryNames(besides: storeURL), ["BudgetMate.store"])
        XCTAssertEqual(publishedArchiveNames(), [archiveURL.lastPathComponent])
    }

    func testSupportOnlyArchiveNeverAuthorizesRestoreOrResetAndStaysImmutable() throws {
        let storeURL = try makeSyntheticStore(named: "support-only", bytes: invalidStoreBytes)
        let descriptor = PersistenceController.descriptor(storeURL: storeURL)
        let service = makeService()
        let coordinator = makeFailedCoordinator(for: storeURL)
        coordinator.createSupportArchive()
        let archiveURL = try XCTUnwrap(
            coordinator.latestArchiveURL,
            coordinator.feedbackMessage ?? "no feedback"
        )
        let before = try artifactBytes(for: storeURL)
        let manifest = try readManifest(at: archiveURL)
        let sealed = try archiveChecksums(at: archiveURL, manifest: manifest)

        for _ in 1...3 {
            assertRecoveryError(.archiveNotVerified) {
                try service.verifyArchive(at: archiveURL)
            }
        }
        assertRecoveryError(.archiveNotVerified) {
            try service.restoreArchive(at: archiveURL, to: descriptor)
        }
        assertRecoveryError(.archiveNotVerified) {
            try service.resetLocalCache(for: descriptor, requiringVerifiedArchive: archiveURL)
        }

        coordinator.restoreArchive(at: archiveURL)
        XCTAssertNotNil(coordinator.failureContext)
        XCTAssertEqual(
            coordinator.feedbackMessage,
            PersistenceRecoveryError.archiveNotVerified.errorDescription
        )
        coordinator.resetLocalCache()
        XCTAssertNotNil(coordinator.failureContext)
        XCTAssertNil(coordinator.verifiedArchiveURL)
        XCTAssertFalse(coordinator.isWorking)
        XCTAssertEqual(try artifactBytes(for: storeURL), before)
        XCTAssertEqual(try archiveChecksums(at: archiveURL, manifest: manifest), sealed)
    }

    func testOnlySQLiteCorruptionVerdictsClassifyStoreAsUnreadable() throws {
        let service = makeService()
        // A readable header over an invalid root page is SQLITE_CORRUPT. An
        // unsupported schema format is a plain SQLITE_ERROR and stays ambiguous.
        let cases: [(name: String, bytes: Data, expected: PersistenceRecoveryError)] = [
            ("not-a-database", invalidStoreBytes, .storeUnreadable),
            ("corrupt-root-page", sqliteHeaderPage(fileFormat: 4, rootPageType: 0xFF), .storeUnreadable),
            ("unsupported-format", sqliteHeaderPage(fileFormat: 99, rootPageType: 0x0D), .legacyMetadataMismatch)
        ]
        for item in cases {
            let storeURL = try makeSyntheticStore(named: item.name, bytes: item.bytes)
            let descriptor = PersistenceController.descriptor(storeURL: storeURL)
            let archivesBefore = publishedArchiveNames()
            assertRecoveryError(item.expected) {
                try service.legacyMetadataReviewToken(for: descriptor)
            }
            assertRecoveryError(item.expected) {
                try service.createSchema3RecoveryArchive(for: descriptor)
            }
            XCTAssertEqual(publishedArchiveNames(), archivesBefore, item.name)

            let coordinator = makeFailedCoordinator(for: storeURL)
            coordinator.createSupportArchive()
            XCTAssertNil(coordinator.verifiedArchiveURL, item.name)
            if item.expected == .storeUnreadable {
                XCTAssertNotNil(coordinator.latestArchiveURL, item.name)
            } else {
                XCTAssertNil(coordinator.latestArchiveURL, item.name)
                XCTAssertEqual(coordinator.feedbackMessage, item.expected.errorDescription)
                XCTAssertEqual(publishedArchiveNames(), archivesBefore, item.name)
            }
            XCTAssertEqual(try Data(contentsOf: storeURL), item.bytes, item.name)
            XCTAssertEqual(try directoryNames(besides: storeURL), ["BudgetMate.store"], item.name)
        }
    }

    func testContradictoryLegacyMetadataFailsClosedWithoutPublishingArchive() throws {
        let contradictions = [
            "missing-sync-flag": "UPDATE \"ZTRANSACTION\" SET \"ZNEEDSSYNC\" = NULL;",
            "duplicate-ids": "UPDATE \"ZTRANSACTION\" SET \"ZID\" = "
                + "(SELECT \"ZID\" FROM \"ZTRANSACTION\" ORDER BY \"Z_PK\" LIMIT 1);"
        ]
        for (name, sql) in contradictions {
            let storeURL = try makeLegacyStore(named: "contradictory-" + name, pending: false)
            try executeSQL(sql, at: storeURL)
            let before = try artifactBytes(for: storeURL)
            let coordinator = makeFailedCoordinator(for: storeURL)

            coordinator.createSupportArchive()

            XCTAssertNil(coordinator.latestArchiveURL, name)
            XCTAssertNil(coordinator.verifiedArchiveURL, name)
            XCTAssertEqual(
                coordinator.feedbackMessage,
                PersistenceRecoveryError.legacyMetadataMismatch.errorDescription,
                name
            )
            XCTAssertEqual(publishedArchiveNames(), [], name)
            XCTAssertEqual(try artifactBytes(for: storeURL), before, name)
        }
    }

    func testPendingReviewArchiveStaysBlockedAcrossRepeatedVerification() throws {
        let storeURL = try makeLegacyStore(named: "coordinator-pending", pending: true)
        let descriptor = PersistenceController.descriptor(storeURL: storeURL)
        let service = makeService()
        let before = try artifactBytes(for: storeURL)
        let coordinator = makeFailedCoordinator(for: storeURL)
        coordinator.createSupportArchive()
        let archiveURL = try XCTUnwrap(
            coordinator.latestArchiveURL,
            coordinator.feedbackMessage ?? "no feedback"
        )
        let manifest = try readManifest(at: archiveURL)
        let sealed = try archiveChecksums(at: archiveURL, manifest: manifest)
        XCTAssertNil(coordinator.verifiedArchiveURL)
        XCTAssertEqual(
            coordinator.feedbackMessage,
            "Support archive verified. Restore is blocked until legacy sync metadata is reviewed."
        )

        for _ in 1...3 {
            let verification = try service.verifyArchive(at: archiveURL)
            XCTAssertEqual(verification.manifest.legacyMetadataStatus?.requiresManualReview, true)
            XCTAssertEqual(try artifactBytes(for: storeURL), before)
            XCTAssertEqual(try archiveChecksums(at: archiveURL, manifest: manifest), sealed)
        }
        XCTAssertThrowsError(
            try service.resetLocalCache(for: descriptor, requiringVerifiedArchive: archiveURL)
        ) { error in
            XCTAssertEqual(error as? PersistenceRecoveryError, .legacyMetadataReviewRequired)
        }
        coordinator.restoreArchive(at: archiveURL)
        XCTAssertNotNil(coordinator.failureContext)
        XCTAssertEqual(
            coordinator.feedbackMessage,
            PersistenceRecoveryError.legacyMetadataReviewRequired.errorDescription
        )
        XCTAssertEqual(try artifactBytes(for: storeURL), before)
        XCTAssertEqual(try archiveChecksums(at: archiveURL, manifest: manifest), sealed)
    }

    func testVerifiedLegacyRecoveryRestoresThroughCoordinatorAfterRepeatedVerification() throws {
        let storeURL = try makeLegacyStore(named: "coordinator-verified", pending: false)
        let service = makeService()
        let before = try artifactBytes(for: storeURL)
        let gate = OpenGate()
        let coordinator = makeFailedCoordinator(for: storeURL, gate: gate)
        coordinator.createSupportArchive()
        let archiveURL = try XCTUnwrap(
            coordinator.verifiedArchiveURL,
            coordinator.feedbackMessage ?? "no feedback"
        )
        let manifest = try readManifest(at: archiveURL)
        let sealed = try archiveChecksums(at: archiveURL, manifest: manifest)
        XCTAssertEqual(coordinator.latestArchiveURL, archiveURL)
        XCTAssertEqual(coordinator.feedbackMessage, "Support archive created and verified.")

        for _ in 1...3 {
            let verification = try service.verifyArchive(at: archiveURL)
            XCTAssertEqual(verification.snapshot.transactionCount, 2)
            XCTAssertEqual(verification.snapshot.splitCount, 3)
            XCTAssertEqual(verification.snapshot.settlementCount, 1)
            XCTAssertEqual(try artifactBytes(for: storeURL), before)
            XCTAssertEqual(try archiveChecksums(at: archiveURL, manifest: manifest), sealed)
        }

        gate.allowsOpen = true
        coordinator.restoreArchive(at: archiveURL)
        XCTAssertEqual(coordinator.feedbackMessage, "Local data restored successfully.")
        XCTAssertNil(coordinator.verifiedArchiveURL)
        let context = try XCTUnwrap(coordinator.readySession).container.mainContext
        XCTAssertEqual(try context.fetch(FetchDescriptor<Transaction>()).map(\.rowVersion), [17, 17])
        XCTAssertEqual(try context.fetch(FetchDescriptor<TransactionSplit>()).count, 3)
        XCTAssertEqual(try context.fetch(FetchDescriptor<Settlement>()).map(\.rowVersion), [19])
        XCTAssertEqual(try archiveChecksums(at: archiveURL, manifest: manifest), sealed)
    }

    func testStaleVerifiedArchiveCannotAuthorizeReset() throws {
        let missingArchive = testRoot.appendingPathComponent("missing.budgetmatearchive")
        let changeVersion = "UPDATE \"ZTRANSACTION\" SET \"ZCLOUDROWVERSION\" = 18;"
        let clearSyncFlag = "UPDATE \"ZTRANSACTION\" SET \"ZNEEDSSYNC\" = NULL;"
        let cases: [(
            name: String,
            change: (URL) throws -> Void,
            action: (PersistenceStartupCoordinator) -> Void
        )] = [
            ("unreadable", { try self.replaceStore(at: $0, with: self.invalidStoreBytes) }, { $0.createSupportArchive() }),
            ("contradictory", { try self.executeSQL(clearSyncFlag, at: $0) }, { $0.createSupportArchive() }),
            ("failed-retry", { _ in }, { $0.retry() }),
            ("rejected-restore", { _ in }, { $0.restoreArchive(at: missingArchive) }),
            ("rejected-reset", { try self.executeSQL(changeVersion, at: $0) }, { $0.resetLocalCache() })
        ]
        for item in cases {
            let storeURL = try makeLegacyStore(named: "stale-" + item.name, pending: false)
            let coordinator = makeFailedCoordinator(for: storeURL)
            coordinator.createSupportArchive()
            XCTAssertNotNil(
                coordinator.verifiedArchiveURL,
                item.name + ": " + (coordinator.feedbackMessage ?? "no feedback")
            )
            try item.change(storeURL)
            let before = try artifactBytes(for: storeURL)

            item.action(coordinator)

            XCTAssertNil(coordinator.verifiedArchiveURL, item.name)
            XCTAssertNotNil(coordinator.failureContext, item.name)
            if item.name == "rejected-reset" {
                XCTAssertEqual(
                    coordinator.feedbackMessage,
                    PersistenceRecoveryError.archiveNotCurrent.errorDescription
                )
            }
            coordinator.resetLocalCache()
            XCTAssertNotNil(coordinator.failureContext, item.name)
            XCTAssertEqual(try artifactBytes(for: storeURL), before, item.name)
        }
    }

    private func assertRecoveryError<T>(
        _ expected: PersistenceRecoveryError,
        file: StaticString = #filePath,
        line: UInt = #line,
        _ operation: () throws -> T
    ) {
        XCTAssertThrowsError(try operation(), file: file, line: line) { error in
            XCTAssertEqual(
                error as? PersistenceRecoveryError,
                expected,
                String(reflecting: error),
                file: file,
                line: line
            )
        }
    }

    private func makeFailedCoordinator(
        for storeURL: URL,
        gate: OpenGate? = nil
    ) -> PersistenceStartupCoordinator {
        let descriptor = PersistenceController.descriptor(storeURL: storeURL)
        return PersistenceStartupCoordinator(
            factory: ClosurePersistenceContainerFactory {
                guard gate?.allowsOpen == true else {
                    throw PersistenceOpenFailure(
                        descriptor: descriptor,
                        reason: .injectedForTesting
                    )
                }
                return try PersistenceController(storeURL: storeURL).session
            },
            recoveryService: makeService()
        )
    }

    private var invalidStoreBytes: Data {
        Data(repeating: 0xA5, count: 4096)
    }

    /// One 4 KB page with a valid rollback-journal SQLite header.
    private func sqliteHeaderPage(fileFormat: UInt8, rootPageType: UInt8) -> Data {
        var page = [UInt8](repeating: 0, count: 4096)
        page.replaceSubrange(0..<16, with: Array("SQLite format 3\0".utf8))
        page[16] = 0x10 // Page size 4096, big endian.
        page[18] = 1
        page[19] = 1
        page[21] = 64
        page[22] = 32
        page[23] = 32
        page[47] = fileFormat
        page[100] = rootPageType
        page[105] = 0x10 // Empty cell area starts at the end of the page.
        return Data(page)
    }

    private func makeSyntheticStore(named name: String, bytes: Data) throws -> URL {
        let directory = testRoot.appendingPathComponent(name, isDirectory: true)
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        let storeURL = directory.appendingPathComponent("BudgetMate.store")
        try bytes.write(to: storeURL)
        return storeURL
    }

    // SwiftData can finish checkpointing a fixture after the creating
    // container leaves scope. Take a consistent SQLite snapshot into a new
    // path so no delayed writer can change the source under the assertions.
    private func makeStableLegacyFixture(at target: URL) throws {
        let seed = testRoot.appendingPathComponent(UUID().uuidString + ".store")
        try LegacyUnversionedStoreFixture.create(at: seed)
        var readConnection: OpaquePointer?
        var writeConnection: OpaquePointer?
        defer {
            sqlite3_close(readConnection)
            sqlite3_close(writeConnection)
        }
        guard sqlite3_open_v2(seed.path, &readConnection, SQLITE_OPEN_READONLY, nil) == SQLITE_OK,
              sqlite3_open(target.path, &writeConnection) == SQLITE_OK,
              let backup = sqlite3_backup_init(writeConnection, "main", readConnection, "main") else {
            throw PersistenceRecoveryError.fileSystemFailure
        }
        let step = sqlite3_backup_step(backup, -1)
        let finish = sqlite3_backup_finish(backup)
        guard step == SQLITE_DONE, finish == SQLITE_OK else {
            throw PersistenceRecoveryError.fileSystemFailure
        }
    }

    private func makeLegacyStore(named name: String, pending: Bool) throws -> URL {
        let directory = testRoot.appendingPathComponent(name, isDirectory: true)
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        let storeURL = directory.appendingPathComponent("BudgetMate.store")
        try makeStableLegacyFixture(at: storeURL)
        try installLegacyPhysicalMetadata(at: storeURL, pending: pending)
        return storeURL
    }

    private func replaceStore(at storeURL: URL, with bytes: Data) throws {
        for name in try artifactBytes(for: storeURL).keys {
            try fileManager.removeItem(
                at: storeURL.deletingLastPathComponent().appendingPathComponent(name)
            )
        }
        try bytes.write(to: storeURL)
    }

    private func readManifest(at archiveURL: URL) throws -> PersistenceArchiveManifest {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(
            PersistenceArchiveManifest.self,
            from: Data(contentsOf: archiveURL.appendingPathComponent("manifest.json"))
        )
    }

    private func directoryNames(besides storeURL: URL) throws -> [String] {
        try fileManager.contentsOfDirectory(
            atPath: storeURL.deletingLastPathComponent().path
        ).sorted()
    }

    private func publishedArchiveNames() -> [String] {
        let directory = testRoot.appendingPathComponent("archives", isDirectory: true)
        return ((try? fileManager.contentsOfDirectory(atPath: directory.path)) ?? []).sorted()
    }

    private func makeService() -> PersistenceRecoveryService {
        PersistenceRecoveryService(
            fileManager: fileManager,
            archiveDirectory: testRoot.appendingPathComponent("archives", isDirectory: true)
        )
    }

    private func makeStore(in directory: URL? = nil) throws -> URL {
        let storeDirectory = directory ?? testRoot!
        try fileManager.createDirectory(at: storeDirectory, withIntermediateDirectories: true)
        let storeURL = storeDirectory.appendingPathComponent("BudgetMate.store")
        let persistence = try PersistenceController(storeURL: storeURL)
        let firstMember = UUID(uuidString: "A0000000-0000-0000-0000-000000000001")!
        let secondMember = UUID(uuidString: "A0000000-0000-0000-0000-000000000002")!
        let transaction = Transaction(
            id: UUID(uuidString: "B0000000-0000-0000-0000-000000000001")!,
            title: "Groceries",
            amount: 42,
            type: .expense,
            category: .groceries,
            createdByMemberId: firstMember,
            ownerUserId: "local"
        )
        let firstSplit = TransactionSplit(
            id: UUID(uuidString: "C0000000-0000-0000-0000-000000000001")!,
            memberId: firstMember,
            amount: 21,
            transaction: transaction
        )
        let secondSplit = TransactionSplit(
            id: UUID(uuidString: "C0000000-0000-0000-0000-000000000002")!,
            memberId: secondMember,
            amount: 21,
            transaction: transaction
        )
        transaction.splits = [firstSplit, secondSplit]
        let orphan = TransactionSplit(
            id: UUID(uuidString: "C0000000-0000-0000-0000-000000000003")!,
            memberId: firstMember,
            amount: 5,
            transaction: nil
        )
        let settlement = Settlement(
            id: UUID(uuidString: "D0000000-0000-0000-0000-000000000001")!,
            fromMemberId: secondMember,
            toMemberId: firstMember,
            amount: 10,
            ownerUserId: "local"
        )
        persistence.container.mainContext.insert(transaction)
        persistence.container.mainContext.insert(orphan)
        persistence.container.mainContext.insert(settlement)
        try persistence.container.mainContext.save()
        return storeURL
    }

    private func addTransaction(to storeURL: URL, title: String) throws {
        let persistence = try PersistenceController(storeURL: storeURL)
        persistence.container.mainContext.insert(Transaction(
            title: title,
            amount: 3,
            type: .expense,
            category: .food,
            createdByMemberId: UUID(),
            ownerUserId: "local"
        ))
        try persistence.container.mainContext.save()
    }

    private func snapshot(at storeURL: URL) throws -> PersistenceStoreSnapshot {
        let service = makeService()
        return try service.verifyStoreForTesting(at: storeURL)
    }

    private func copyArchive(_ source: URL, named name: String) throws -> URL {
        let destination = testRoot.appendingPathComponent(name + ".budgetmatearchive", isDirectory: true)
        try fileManager.copyItem(at: source, to: destination)
        return destination
    }

    private func writeJSON<T: Encodable>(_ value: T, to url: URL) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        try encoder.encode(value).write(to: url, options: [.atomic])
    }

    private func writeJournal(
        _ journal: PersistenceReplacementJournal,
        for descriptor: PersistenceStoreDescriptor
    ) throws {
        try JSONEncoder().encode(journal).write(
            to: PersistenceRecoveryService.journalURLForTesting(for: descriptor),
            options: [.atomic]
        )
    }

    private func archiveChecksums(
        at archiveURL: URL,
        manifest: PersistenceArchiveManifest
    ) throws -> [String: String] {
        try Dictionary(uniqueKeysWithValues: manifest.files.map { file in
            (
                file.relativePath,
                try sha256(at: archiveURL.appendingPathComponent(file.relativePath))
            )
        })
    }

    private func sha256(at url: URL) throws -> String {
        SHA256.hash(data: try Data(contentsOf: url))
            .map { String(format: "%02x", $0) }
            .joined()
    }

    private func installLegacyPhysicalMetadata(at storeURL: URL, pending: Bool) throws {
        try executeSQL(
            "ALTER TABLE \"ZTRANSACTION\" ADD COLUMN \"ZCLOUDROWVERSION\" INTEGER; "
                + "ALTER TABLE \"ZTRANSACTION\" ADD COLUMN \"ZPENDINGMUTATIONID\" BLOB; "
                + "ALTER TABLE \"ZSETTLEMENT\" ADD COLUMN \"ZCLOUDROWVERSION\" INTEGER; "
                + "ALTER TABLE \"ZSETTLEMENT\" ADD COLUMN \"ZPENDINGMUTATIONID\" BLOB;",
            at: storeURL
        )
        try executeSQL(
            "UPDATE \"ZTRANSACTION\" SET \"ZCLOUDROWVERSION\" = 17; "
                + "UPDATE \"ZSETTLEMENT\" SET \"ZCLOUDROWVERSION\" = 19;",
            at: storeURL
        )
        if pending {
            try executeSQL(
                "UPDATE \"ZTRANSACTION\" SET \"ZPENDINGMUTATIONID\" = X'00112233445566778899AABBCCDDEEFF' "
                    + "WHERE \"Z_PK\" = (SELECT MIN(\"Z_PK\") FROM \"ZTRANSACTION\");",
                at: storeURL
            )
        }
    }

    private func executeSQL(_ sql: String, at storeURL: URL) throws {
        var database: OpaquePointer?
        let openResult = storeURL.path.withCString { path in
            sqlite3_open_v2(path, &database, SQLITE_OPEN_READWRITE, nil)
        }
        guard openResult == SQLITE_OK, let database else {
            if let database { sqlite3_close(database) }
            throw PersistenceRecoveryError.fileSystemFailure
        }
        defer { sqlite3_close(database) }
        let result = sql.withCString { sqlPointer in
            sqlite3_exec(database, sqlPointer, nil, nil, nil)
        }
        guard result == SQLITE_OK else { throw PersistenceRecoveryError.fileSystemFailure }
    }

    private func sqliteColumns(for table: String, at storeURL: URL) throws -> Set<String> {
        var database: OpaquePointer?
        let openResult = storeURL.path.withCString { path in
            sqlite3_open_v2(path, &database, SQLITE_OPEN_READONLY, nil)
        }
        guard openResult == SQLITE_OK, let database else {
            if let database { sqlite3_close(database) }
            throw PersistenceRecoveryError.fileSystemFailure
        }
        defer { sqlite3_close(database) }
        var statement: OpaquePointer?
        let sql = "PRAGMA table_info(\"" + table + "\")"
        let prepareResult = sql.withCString { sqlPointer in
            sqlite3_prepare_v2(database, sqlPointer, -1, &statement, nil)
        }
        guard prepareResult == SQLITE_OK, let statement else {
            throw PersistenceRecoveryError.fileSystemFailure
        }
        defer { sqlite3_finalize(statement) }
        var result = Set<String>()
        while sqlite3_step(statement) == SQLITE_ROW {
            if let pointer = sqlite3_column_text(statement, 1) {
                result.insert(String(cString: pointer).uppercased())
            }
        }
        return result
    }

    private func artifactBytes(for storeURL: URL) throws -> [String: Data] {
        let parent = storeURL.deletingLastPathComponent()
        let names = [
            storeURL.lastPathComponent,
            storeURL.lastPathComponent + "-wal",
            storeURL.lastPathComponent + "-shm",
            storeURL.lastPathComponent + "-journal"
        ]
        var result: [String: Data] = [:]
        for name in names {
            let url = parent.appendingPathComponent(name)
            if fileManager.fileExists(atPath: url.path) {
                result[name] = try Data(contentsOf: url)
            }
        }
        return result
    }
}

@MainActor
private final class OpenGate {
    var allowsOpen = false
}
