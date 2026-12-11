import Foundation

@_spi(Experimental) public struct NativeReplayOptions {
    public var enabled: Bool
    public var adapter: NativeReplayAdapter
    public var sourceMode: NativeReplaySourceMode
    public var limits: NativeReplayLimits
    public var privacy: NativeReplayPrivacy
    var endpoint: String
    var projectID: String
    var replayApiKey: String
    @_spi(Testing) public var transport: NativeReplayTransport?
    public init(
        enabled: Bool = false, adapter: NativeReplayAdapter = .uikit,
        sourceMode: NativeReplaySourceMode = .nativeHierarchy, limits: NativeReplayLimits = .hard,
        privacy: NativeReplayPrivacy = NativeReplayPrivacy()
    ) {
        self.init(
            enabled: enabled, endpoint: "", projectID: "", replayApiKey: "", adapter: adapter,
            sourceMode: sourceMode, limits: limits, privacy: privacy)
    }
    @_spi(AnecticoBridge) public init(
        enabled: Bool = false, endpoint: String, projectID: String, replayApiKey: String,
        adapter: NativeReplayAdapter = .uikit, sourceMode: NativeReplaySourceMode = .nativeHierarchy,
        limits: NativeReplayLimits = .hard, privacy: NativeReplayPrivacy = NativeReplayPrivacy()
    ) {
        self.enabled = enabled; self.endpoint = endpoint; self.projectID = projectID; self.replayApiKey = replayApiKey
        self.adapter = adapter; self.sourceMode = sourceMode; self.limits = limits; self.privacy = privacy
        transport = nil
    }
    static func origin(_ endpoint: String) throws -> String {
        guard let c = URLComponents(string: endpoint), c.scheme?.lowercased() == "https", let host = c.host,
            !host.isEmpty,
            c.user == nil, c.password == nil, c.path.isEmpty, c.query == nil, c.fragment == nil,
            c.port == nil || (1...65535).contains(c.port!)
        else {
            throw AnecticoError.options(
                "replay requires an explicit HTTPS origin without path, userinfo, query or fragment")
        }
        var normalized = c; normalized.scheme = "https"; normalized.host = host.lowercased()
        if c.port == 443 { normalized.port = nil }; return normalized.string!
    }
    func validate(endpoint: String, projectID: String, replayApiKey: String, captureApiKey: String) throws {
        var resolved = self
        resolved.endpoint = endpoint; resolved.projectID = projectID; resolved.replayApiKey = replayApiKey
        try resolved.validate(captureEndpoint: endpoint, captureApiKey: captureApiKey)
    }
    func validate(captureEndpoint: String, captureApiKey: String) throws {
        _ = try Self.origin(endpoint); _ = try Self.origin(captureEndpoint)
        guard NativeReplayDocument.uuid(projectID),
            [replayApiKey, captureApiKey].allSatisfy({
                ApplicationWire.matches($0, "^an_[a-z]{2}[0-9]?_[A-Za-z0-9]{43}$")
            }),
            replayApiKey != captureApiKey,
            sourceMode == .nativeHierarchy ? adapter == .uikit : [.flutter, .reactNative].contains(adapter)
        else {
            throw AnecticoError.options(
                "replay requires a project, separate issued capture/upload keys and a supported source mode")
        }
        _ = try limits.validated(); try privacy.validate()
    }
    var recipient: String {
        let binding: [String: Any] = [
            "origin": endpoint, "project": projectID,
            "credential": ApplicationSHA256.hex(Data(replayApiKey.utf8)), "enabled": enabled,
            "adapter": adapter.rawValue, "source": sourceMode.rawValue, "ceilings": limits.wire,
            "masks": privacy.maskRules.map(\.wire), "blocks": privacy.blockRules.map(\.wire),
            "labels": privacy.declaredLabels,
        ]
        return ApplicationSHA256.hex(try! ApplicationWire.encode(binding))
    }

}

struct NativeReplayPolicy {
    let revision: String, projectID: String
    let enabled: Bool
    let issuedAt: Int64, expiresAt: Int64, maxAge: Int64
    let adapters: Set<String>, labelKeys: Set<String>
    let masks: [NativeReplayRule], blocks: [NativeReplayRule]
    let limits: NativeReplayLimits
    let fetchedWall: Int64, fetchedMono: Int64
    let fingerprint: String
    func valid(wall: Int64, mono: Int64) -> Bool {
        wall >= fetchedWall && mono >= fetchedMono && wall < expiresAt && mono - fetchedMono < maxAge
    }
    func remaining(wall: Int64, mono: Int64) -> Int64 { min(expiresAt - wall, maxAge - (mono - fetchedMono)) }
    static func decode(_ data: Data, projectID: String, wall: Int64, mono: Int64) throws -> Self {
        guard let outer = try NativeReplayJSON.decode(data, maxBytes: 262_144, maxString: 200) as? [String: Any],
            ApplicationWire.integer(outer["version"]) == 1, ApplicationWire.bool(outer["revision"]) == nil,
            let number = outer["revision"] as? NSNumber, UInt64(number.stringValue) != nil,
            let p = outer["native_replay"] as? [String: Any]
        else { throw NativeReplayValidation.invalid }
        let revision = number.stringValue
        try NativeReplayDocument.keys(
            p,
            [
                "enabled", "schema_version", "settings_revision", "project_id", "issued_at_ms", "expires_at_ms",
                "max_age_ms",
                "allowed_formats", "allowed_adapters", "mask_rules", "block_rules", "declared_label_keys", "ceilings",
            ])
        guard let enabled = ApplicationWire.bool(p["enabled"]), ApplicationWire.integer(p["schema_version"]) == 1,
            p["settings_revision"] as? String == revision, p["project_id"] as? String == projectID,
            let issued = ApplicationWire.integer(p["issued_at_ms"]), issued > 0, issued <= wall,
            let expiry = ApplicationWire.integer(p["expires_at_ms"]), expiry <= 253_402_300_799_999,
            expiry > wall, expiry > issued, expiry - issued <= 60_000,
            let age = ApplicationWire.integer(p["max_age_ms"]), (1...60_000).contains(age),
            let formats = p["allowed_formats"] as? [[String: Any]],
            let adapters = p["allowed_adapters"] as? [String], Set(adapters).count == adapters.count,
            adapters.allSatisfy({ NativeReplayAdapter(rawValue: $0) != nil }),
            let labels = p["declared_label_keys"] as? [String], labels.count <= 50, Set(labels).count == labels.count,
            labels.allSatisfy(NativeReplayDocument.token)
        else { throw NativeReplayValidation.invalid }
        if enabled {
            guard formats.count == 1, formats[0].count == 2, formats[0]["format"] as? String == "native_structural",
                ApplicationWire.integer(formats[0]["format_version"]) == 1, !adapters.isEmpty
            else { throw NativeReplayValidation.invalid }
        } else if !formats.isEmpty {
            throw NativeReplayValidation.invalid
        }
        func rules(_ key: String) throws -> [NativeReplayRule] {
            guard let raw = p[key] as? [[String: Any]], raw.count <= 50 else { throw NativeReplayValidation.invalid }
            var seen = Set<String>()
            return try raw.map {
                try NativeReplayDocument.keys($0, ["adapter", "screen", "node_key"])
                let r = try NativeReplayRule(
                    adapter: NativeReplayDocument.str($0, "adapter"), screen: NativeReplayDocument.str($0, "screen"),
                    nodeKey: NativeReplayDocument.str($0, "node_key"))
                guard seen.insert(r.adapter + "|" + r.screen + "|" + r.nodeKey).inserted else {
                    throw NativeReplayValidation.invalid
                }
                return r
            }
        }
        let limits = try NativeReplayLimits(wire: NativeReplayDocument.object(p["ceilings"]))
        guard !enabled || limits.permitsWork else { throw NativeReplayValidation.invalid }
        return Self(
            revision: revision, projectID: projectID, enabled: enabled, issuedAt: issued, expiresAt: expiry,
            maxAge: age,
            adapters: Set(adapters), labelKeys: Set(labels), masks: try rules("mask_rules"),
            blocks: try rules("block_rules"), limits: limits,
            fetchedWall: wall, fetchedMono: mono, fingerprint: ApplicationSHA256.hex(try ApplicationWire.encode(p)))
    }
}
