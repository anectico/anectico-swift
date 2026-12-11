import Foundation

final class ApplicationCapabilities {
    private let lock = NSLock()
    private var currentFlags: FlagsClient?
    private var currentSurveys: SurveysClient?
    var flags: FlagsClient? { locked(lock) { currentFlags } }
    var surveys: SurveysClient? { locked(lock) { currentSurveys } }
    init(config: ResolvedConfig, analytics: AnalyticsClient) {
        guard let key = config.deliveryApiKey, let project = config.projectID else { return }
        let transport = config.applicationTransport ?? HTTPApplicationTransport()
        let delivery = ApplicationConfiguration(endpoint: config.endpoint, projectID: project, apiKey: key)
        currentFlags = FlagsClient(
            analytics: analytics, config: delivery, transport: transport,
            exposureEnabled: config.captureApiKey != nil)
        currentSurveys = try? SurveysClient(
            analytics: analytics, config: delivery, transport: transport, screenPaths: [:],
            environment: config.environment.isEmpty ? nil : config.environment)
    }
    func shutdown() {
        locked(lock) {
            currentFlags?.shutdown(); currentSurveys?.shutdown()
            currentFlags = nil; currentSurveys = nil
        }
    }
}
