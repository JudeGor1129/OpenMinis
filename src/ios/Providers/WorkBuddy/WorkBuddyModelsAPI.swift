import Foundation

/// Fields and routes verified in the official WorkBuddy web client (2026-12-05).
/// No compiled-in model names or capabilities are inferred from the screenshot.
enum WorkBuddyModelsAPI {
    @MainActor
    static func fetchModels(instanceId: String) async throws -> [LLMModel] {
        try await NetworkSessionFactory.withProvider(instanceId) {
            try await fetchModelsRouted(instanceId: instanceId)
        }
    }

    @MainActor
    private static func fetchModelsRouted(instanceId: String) async throws -> [LLMModel] {
        let manager = WorkBuddyOAuthManager.shared
        guard let binding = manager.binding(instanceId: instanceId) else { throw WorkBuddyError.signInRequired }
        let headers = try await manager.authorizedHeaders(for: binding)
        let response = try await WorkBuddyAPI.reply(.models, headers: headers, beforeSend: {
            guard manager.isCurrent(binding) else { throw CancellationError() }
        })
        try Task.checkCancellation()
        guard manager.isCurrent(binding) else { throw CancellationError() }
        return try parse(response.success())
    }

    @MainActor
    static func fetchGlobalModels(instanceId: String) async throws -> [LLMModel] {
        try await NetworkSessionFactory.withProvider(instanceId) {
            try await fetchGlobalModelsRouted(instanceId: instanceId)
        }
    }

    @MainActor
    private static func fetchGlobalModelsRouted(instanceId: String) async throws -> [LLMModel] {
        let manager = WorkBuddyGlobalOAuthManager.shared
        guard let binding = manager.binding(instanceId: instanceId),
              let instance = ProviderConfigStore.shared.instance(for: instanceId),
              instance.providerType == .workBuddyGlobal, instance.isEnabled,
              instance.credentialType == .oauth, instance.customBaseURL == nil,
              let account = manager.account(instanceId: instanceId) else {
            throw WorkBuddyGlobalError.signInRequired
        }
        func requireCurrentRequest() throws {
            try Task.checkCancellation()
            guard manager.isCurrent(binding),
                  let current = ProviderConfigStore.shared.instance(for: instanceId),
                  current.providerType == .workBuddyGlobal, current.isEnabled,
                  current.credentialType == .oauth, current.customBaseURL == nil else { throw CancellationError() }
        }
        let route = try globalCatalogRoute(for: account)
        let accessToken = try await manager.authorizedAccessToken(for: binding)
        try requireCurrentRequest()
        guard let userID = WorkBuddyGlobalAPI.identifier(account.uid) else {
            throw WorkBuddyGlobalError.invalidResponse
        }
        var headers = [
            "X-User-Id": userID,
            "X-Requested-With": "XMLHttpRequest",
            "X-Request-ID": UUID().uuidString
        ]
        if let enterprise = account.enterpriseID { headers["X-Enterprise-Id"] = enterprise }
        do {
            let response = try await WorkBuddyGlobalAPI.reply(
                route, accessToken: accessToken, extraHeaders: headers,
                beforeSend: { try requireCurrentRequest() })
            try requireCurrentRequest()
            if case .cliConfig = route { return try parseGlobalCLIConfig(response) }
            return try parseGlobalCatalog(response)
        } catch {
            throw WorkBuddyGlobalAPI.requestError(error, stage: .modelCatalog)
        }
    }

    // Personal plugin OAuth uses the official CLI's default config feed. Keep
    // enterprise behavior unchanged; never probe more routes after an error.
    static func globalCatalogRoute(for account: WorkBuddyGlobalAccount) throws -> WorkBuddyGlobalAPI.Route {
        if account.type == "personal", account.enterpriseID == nil { return .cliConfig }
        guard ["exclusive", "ultimate"].contains(account.type),
              let enterprise = account.enterpriseID else { throw WorkBuddyGlobalError.invalidResponse }
        return .models(enterprise)
    }

    // Unlike the legacy web catalog parser, a CLI config must explicitly name
    // its CLI allowlist. Missing/empty metadata must not expose all config rows.
    static func parseGlobalCLIConfig(_ response: WorkBuddyGlobalAPI.Reply) throws -> [LLMModel] {
        guard let catalog = try response.dataValue() as? [String: Any],
              let agents = catalog["agents"] as? [[String: Any]] else { throw GlobalCatalogError.malformed }
        let cli = agents.filter { $0["name"] as? String == "cli" }
        guard cli.count == 1, let ids = cli[0]["models"] as? [String],
              ids.allSatisfy({ WorkBuddyGlobalAPI.identifier($0) != nil }) else { throw GlobalCatalogError.malformed }
        guard !ids.isEmpty else { throw GlobalCatalogError.noUsableModels }
        return try parseGlobalCatalog(response)
    }

    enum GlobalCatalogError: LocalizedError, Equatable {
        case malformed, noUsableModels

        var errorDescription: String? {
            switch self {
            case .malformed: return AppLocalized("WorkBuddy AI returned an invalid model catalog (WBAI-M01).")
            case .noUsableModels: return AppLocalized("WorkBuddy AI returned no usable chat models (WBAI-M02).")
            }
        }
    }

    static func parseGlobalCatalog(_ response: WorkBuddyGlobalAPI.Reply) throws -> [LLMModel] {
        guard let catalog = try response.dataValue() as? [String: Any],
              let rows = catalog["models"] as? [[String: Any]] else {
            throw GlobalCatalogError.malformed
        }
        // An explicit CLI list is authoritative. Invalid metadata must not
        // silently turn it into an unrestricted list of the returned models.
        var cliIDs: [String] = []
        if let rawAgents = catalog["agents"], !(rawAgents is NSNull) {
            guard let agents = rawAgents as? [[String: Any]] else { throw GlobalCatalogError.malformed }
            let cli = agents.filter { $0["name"] as? String == "cli" }
            guard cli.count <= 1 else { throw GlobalCatalogError.malformed }
            if let rawIDs = cli.first?["models"], !(rawIDs is NSNull) {
                guard let ids = rawIDs as? [String] else { throw GlobalCatalogError.malformed }
                cliIDs = ids
            }
        }
        return try parseGlobalRows(rows, cliIDs: cliIDs)
    }

    static func parseGlobalRows(_ rows: [[String: Any]], cliIDs: [String] = []) throws -> [LLMModel] {
        let scopedRows: [[String: Any]]
        if cliIDs.isEmpty {
            scopedRows = rows
        } else {
            // Match the official picker's order and first-row ownership.
            var byID: [String: [String: Any]] = [:]
            for row in rows {
                if let id = WorkBuddyGlobalAPI.identifier(row["id"]), byID[id] == nil { byID[id] = row }
            }
            scopedRows = cliIDs.compactMap { byID.removeValue(forKey: $0) }
        }
        var seen = Set<String>()
        let result = scopedRows.compactMap { item -> LLMModel? in
            guard let id = WorkBuddyGlobalAPI.identifier(item["id"]),
                  item["configured"] as? Bool != false,
                  item["disabled"] as? Bool != true else { return nil }
            if cliIDs.isEmpty, let tags = item["tags"] as? [String], !tags.isEmpty, !tags.contains("chat") {
                return nil
            }
            guard seen.insert(id).inserted else { return nil }
            var modalities: ModelModality = .textOnly
            if item["supportsImages"] as? Bool == true, item["disabledMultimodal"] as? Bool != true {
                modalities.insert(.imageInput)
            }
            return LLMModel(id: id, displayName: item["name"] as? String ?? id,
                            provider: "WorkBuddy AI", modalityOverride: modalities,
                            contextWindow: positiveInt(item["contextWindow"]) ?? positiveInt(item["maxInputTokens"]),
                            maxOutputTokens: positiveInt(item["maxOutputTokens"]),
                            supportsReasoning: item["supportsReasoning"] as? Bool,
                            interleavedReasoningField: "reasoning_content")
        }
        guard !result.isEmpty else { throw GlobalCatalogError.noUsableModels }
        return result
    }

    static func parse(_ response: [String: Any], providerName: String = "WorkBuddy") throws -> [LLMModel] {
        guard response["code"] == nil || WorkBuddyAPI.code(in: response) == 0 else { throw WorkBuddyError.invalidResponse }
        let data = (response["data"] as? [String: Any]) ?? response
        guard let models = data["models"] as? [[String: Any]] else { throw WorkBuddyError.invalidResponse }
        // The web client limits its list to the product's CLI agent when that
        // allowlist exists. A model name alone is not a capability declaration.
        let agents = data["agents"] as? [[String: Any]] ?? []
        let ids = agents.first { $0["name"] as? String == "cli" }?["models"] as? [String] ?? []
        let allowed = Set(ids)
        var seen = Set<String>()
        let result: [LLMModel] = models.compactMap { item in
            guard let id = WorkBuddyAPI.identifier(item["id"]), item["configured"] as? Bool != false,
                  item["disabled"] as? Bool != true,
                  allowed.isEmpty || allowed.contains(id), seen.insert(id).inserted else { return nil }
            var modalities: ModelModality = .textOnly
            if item["supportsImages"] as? Bool == true { modalities.insert(.imageInput) }
            if item["disabledMultimodal"] as? Bool == true { modalities = .textOnly }
            return LLMModel(id: id, displayName: item["name"] as? String ?? id,
                            provider: providerName, modalityOverride: modalities,
                            contextWindow: positiveInt(item["contextWindow"]) ?? positiveInt(item["maxInputTokens"]),
                            maxOutputTokens: positiveInt(item["maxOutputTokens"]),
                            supportsReasoning: item["supportsReasoning"] as? Bool,
                            interleavedReasoningField: "reasoning_content")
        }
        guard !result.isEmpty else {
            throw WorkBuddyError.invalidResponse
        }
        return result
    }

    private static func positiveInt(_ value: Any?) -> Int? {
        guard let number = value as? Int, number > 0 else { return nil }
        return number
    }
}
