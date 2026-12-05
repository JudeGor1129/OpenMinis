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

    static func parse(_ response: [String: Any]) throws -> [LLMModel] {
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
                            provider: "WorkBuddy", modalityOverride: modalities,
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
