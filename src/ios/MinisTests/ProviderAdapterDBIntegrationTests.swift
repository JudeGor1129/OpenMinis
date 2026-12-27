import Foundation
import XCTest
@testable import Minis

/// Full-App target only; NOT included in the lightweight host fixture.
final class ProviderAdapterDBIntegrationTests: XCTestCase {
    func testNewAdapterCommitMissingParentAndReplayedCreation() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: url) }
        let db = try ProviderConfigDB(url: url.appendingPathComponent("test.db"))
        var config = await db.dumpProviderConfig()
        let parent = ProviderInstance(label: "fixture", providerType: .customAdapter, credentialType: .apiKey)
        config.instances.append(parent)
        let profile = MPProfile(source: "fixture", origin: "local")
        let binding = try ProviderAdapterBinding(preserving: MPReceipt(profile).rawJSON)
        XCTAssertTrue(binding.isScriptReceipt)
        XCTAssertThrowsError(try binding.resolve())
        let bad = await db.bulkReplace(from: config, newAdapter: ("wrong", binding))
        XCTAssertFalse(bad)
        let rolledBack = await db.dumpProviderConfig()
        XCTAssertFalse(rolledBack.instances.contains { $0.id == parent.id })
        let saved = await db.bulkReplace(from: config, newAdapter: (parent.id, binding))
        XCTAssertTrue(saved)
        let replay = await db.bulkReplace(from: config, newAdapter: (parent.id, binding))
        XCTAssertFalse(replay)
        let loaded = try await db.adapterBindingIfPresent(instanceID: parent.id)
        XCTAssertEqual(loaded, binding)
    }

    func testInboundAndLegacySnapshotPreserveLocalBinding() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let db = try ProviderConfigDB(url: dir.appendingPathComponent("provider.db"))
        let inserted = await db.upsertInstanceFromInbound(id: "i", label: "fixture", providerType: "openAI", credentialType: "apiKey", customBaseURL: nil, appendV1Suffix: true, imageEndpointMode: nil, imageEndpointResolved: nil, isEnabled: true, sortOrder: 0, secretBlob: nil, secretKind: nil, secretUpdatedAt: nil, createdAt: 1, updatedAt: 1, extrasJson: nil, customUserAgent: nil)
        XCTAssertTrue(inserted)
        let empty = try await db.adapterBinding(instanceID: "i")
        let p = ProviderAdapterProfile(schemaVersion: 1, profileID: "fixture", revision: 1, wireProtocol: "openai-chat", inferencePath: "chat/completions", modelsPath: nil, authentication: "bearer", headers: [:], bodyDefaults: [:], allowsToolCalls: true)
        let binding = try ProviderAdapterBinding.make(profile: p, destination: .init(origin: "https://relay.example", basePath: "/v1", allowsLoopbackHTTP: false))
        let saved = try await db.saveAdapterBinding(instanceID: "i", binding: binding, expected: empty)
        var legacy = await db.dumpProviderConfig()
        XCTAssertEqual(legacy.instances.count, 1)
        legacy.instances[0].label = "legacy edit without adapter fields"
        let committed = await db.bulkReplace(from: legacy, preserveLocalOnlyStateIfEmpty: true)
        XCTAssertTrue(committed)
        let actual = try await db.adapterBinding(instanceID: "i")
        XCTAssertEqual(actual, saved)
    }
}
