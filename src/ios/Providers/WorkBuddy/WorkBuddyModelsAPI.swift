import Foundation

/// Fields and routes verified in the official WorkBuddy web client (2026-12-05).
/// No compiled-in model names or capabilities are inferred from the screenshot.
enum WorkBuddyModelsAPI {
    @MainActor
    static func fetchModels(instanceId: String) async throws -> [LLMModel] {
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
        let manager = WorkBuddyGlobalOAuthManager.shared
        guard let binding = manager.binding(instanceId: instanceId),
              let instance = ProviderConfigStore.shared.instance(for: instanceId),
              instance.providerType == .workBuddyGlobal, instance.isEnabled,
              instance.credentialType == .oauth, instance.customBaseURL == nil,
              let account = manager.account(instanceId: instanceId) else {
            throw WorkBuddyGlobalError.signInRequired
        }
        let accessToken = try await manager.authorizedAccessToken(for: binding)
        guard let userID = WorkBuddyGlobalAPI.identifier(account.uid) else {
            throw WorkBuddyGlobalError.invalidResponse
        }
        var headers = [
            "X-User-Id": userID,
            "X-Requested-With": "XMLHttpRequest",
            "X-Request-ID": UUID().uuidString
        ]
        if let enterprise = account.enterpriseID { headers["X-Enterprise-Id"] = enterprise }
        let response = try await WorkBuddyGlobalAPI.reply(
            .models(account.enterpriseID), accessToken: accessToken, extraHeaders: headers,
            beforeSend: { guard manager.isCurrent(binding) else { throw CancellationError() } })
        try Task.checkCancellation()
        guard manager.isCurrent(binding) else { throw CancellationError() }
        let data = try response.dataValue()
        let rows: [[String: Any]]
        if let array = data as? [[String: Any]] { rows = array }
        else if let object = data as? [String: Any], let array = object["models"] as? [[String: Any]] { rows = array }
        else { throw WorkBuddyGlobalError.invalidResponse }
        return try parseGlobalRows(rows)
    }

    static func parseGlobalRows(_ rows: [[String: Any]]) throws -> [LLMModel] {
        var seen = Set<String>()
        let result = rows.compactMap { item -> LLMModel? in
            guard let id = WorkBuddyGlobalAPI.identifier(item["id"]),
                  item["configured"] as? Bool != false,
                  item["disabled"] as? Bool != true,
                  !((item["tags"] as? [String])?.isEmpty == false
                    && (item["tags"] as? [String])?.contains("chat") != true),
                  seen.insert(id).inserted else { return nil }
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
        guard !result.isEmpty else { throw WorkBuddyGlobalError.invalidResponse }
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
