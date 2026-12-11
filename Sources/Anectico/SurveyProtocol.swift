import Foundation

public struct SurveyQuestionType: RawRepresentable, Hashable, Sendable {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }
    public static let singleChoice = SurveyQuestionType(rawValue: "single_choice")
    public static let multipleChoice = SurveyQuestionType(rawValue: "multiple_choice")
    public static let rating = SurveyQuestionType(rawValue: "rating")
    public static let openText = SurveyQuestionType(rawValue: "open_text")
    static func wire(_ value: String) -> SurveyQuestionType? {
        switch value {
        case "SURVEY_QUESTION_TYPE_SINGLE_CHOICE": return .singleChoice
        case "SURVEY_QUESTION_TYPE_MULTIPLE_CHOICE": return .multipleChoice
        case "SURVEY_QUESTION_TYPE_RATING": return .rating
        case "SURVEY_QUESTION_TYPE_OPEN_TEXT": return .openText
        default: return nil
        }
    }
}
public struct SurveyOption: Equatable, Sendable {
    public let optionId: String
    public let label: String
}
public struct SurveyScale: Equatable, Sendable {
    public let min: Int
    public let max: Int
    public let lowLabel: String
    public let highLabel: String
}
public struct SurveyQuestion: Equatable, Sendable {
    public let questionId: String
    public let type: SurveyQuestionType
    public let prompt: String
    public let required: Bool
    public let options: [SurveyOption]
    public let scale: SurveyScale?
}
struct SurveyDefinition: Equatable {
    let id: String
    let revision: Int64
    let questions: [SurveyQuestion]
}
public struct SurveyAnswer: Equatable, Sendable {
    public var questionId: String
    public var optionIds: [String]?
    public var text: String?
    public var rating: Int?
    public init(questionId: String, optionIds: [String]? = nil, text: String? = nil, rating: Int? = nil) {
        self.questionId = questionId; self.optionIds = optionIds; self.text = text; self.rating = rating
    }
    var wire: [String: Any] {
        var result: [String: Any] = ["question_id": questionId]
        if let rating { result["rating"] = rating }
        if let optionIds { result["option_ids"] = optionIds }
        if let text { result["text"] = text }
        return result
    }
}
public struct SurveyReceipt: Equatable, Sendable {
    public let at: Date
    public let replayed: Bool
    @_spi(AnecticoBridge) public let timestamp: String
}
enum SurveyOperation: String {
    case shown, responses, dismissals
    var idField: String {
        switch self {
        case .shown: return "shown_id";
        case .responses: return "response_id";
        case .dismissals: return "dismissal_id"
        }
    }
    var timestamp: String {
        switch self {
        case .shown: return "shown_at";
        case .responses: return "responded_at";
        case .dismissals: return "dismissed_at"
        }
    }
}

enum SurveyProtocol {
    static func eligible(_ data: Data) throws -> [SurveyDefinition] {
        let root = try ApplicationWire.object(data)
        guard let raw = root["surveys"] as? [Any], raw.count <= 3 else { throw ApplicationFailure(.invalidResponse) }
        let offers = try raw.map(offer)
        guard Set(offers.map(\.id)).count == offers.count else { throw ApplicationFailure(.invalidResponse) }
        return offers
    }
    static func offer(_ raw: Any) throws -> SurveyDefinition {
        guard let o = raw as? [String: Any], Set(o.keys).isSubset(of: ["id", "revision", "questions"]),
            let id = o["id"] as? String, ApplicationWire.deliveryID(id),
            let questions = o["questions"] as? [Any], (1...10).contains(questions.count)
        else { throw ApplicationFailure(.invalidResponse) }
        let revision: Int64?
        if let s = o["revision"] as? String, ApplicationWire.matches(s, "^[0-9]{1,19}$") {
            revision = Int64(s)
        } else {
            revision = ApplicationWire.integer(o["revision"])
        }
        guard let revision, revision > 0 else { throw ApplicationFailure(.invalidResponse) }
        let parsed = try questions.map(question)
        guard Set(parsed.map(\.questionId)).count == parsed.count else { throw ApplicationFailure(.invalidResponse) }
        return SurveyDefinition(id: id, revision: revision, questions: parsed)
    }
    private static func text(_ raw: Any?, max: Int, empty: Bool = false) throws -> String {
        if raw == nil && empty { return "" }
        guard let s = raw as? String, s.unicodeScalars.count <= max,
            empty || !s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { throw ApplicationFailure(.invalidResponse) }
        return s
    }
    private static func unused(_ value: Any?) -> Bool {
        value == nil || value is NSNull || (value as? [Any])?.isEmpty == true
    }
    private static func question(_ raw: Any) throws -> SurveyQuestion {
        guard let q = raw as? [String: Any], let id = q["id"] as? String,
            ApplicationWire.matches(id, "^[a-z][a-z0-9_]{0,31}$"),
            let rawType = q["type"] as? String, let type = SurveyQuestionType.wire(rawType),
            q["required"] == nil || ApplicationWire.bool(q["required"]) != nil
        else { throw ApplicationFailure(.invalidResponse) }
        let prompt = try text(q["prompt"], max: 500), required = ApplicationWire.bool(q["required"]) ?? false
        var options: [SurveyOption] = [], scale: SurveyScale?
        switch type {
        case .singleChoice, .multipleChoice:
            guard unused(q["scale"]), let rawOptions = q["options"] as? [[String: Any]],
                (2...12).contains(rawOptions.count)
            else { throw ApplicationFailure(.invalidResponse) }
            options = try rawOptions.map { o in
                guard let id = o["id"] as? String, ApplicationWire.matches(id, "^[a-z][a-z0-9_]{0,31}$")
                else { throw ApplicationFailure(.invalidResponse) }
                return SurveyOption(optionId: id, label: try text(o["label"], max: 200))
            }
            guard Set(options.map(\.optionId)).count == options.count else {
                throw ApplicationFailure(.invalidResponse)
            }
        case .rating:
            guard unused(q["options"]), let s = q["scale"] as? [String: Any],
                let min = ApplicationWire.integer(s["min"] ?? 0), let max = ApplicationWire.integer(s["max"]),
                (0...1).contains(min), max > min, max <= 10
            else { throw ApplicationFailure(.invalidResponse) }
            scale = SurveyScale(
                min: Int(min), max: Int(max), lowLabel: try text(s["low_label"], max: 200, empty: true),
                highLabel: try text(s["high_label"], max: 200, empty: true))
        default:
            guard unused(q["options"]), unused(q["scale"]) else { throw ApplicationFailure(.invalidResponse) }
        }
        return SurveyQuestion(
            questionId: id, type: type, prompt: prompt, required: required, options: options, scale: scale)
    }
    static func answers(_ raw: Any, questions: [SurveyQuestion]) throws -> [[String: Any]] {
        let invalid = ApplicationFailure(.invalidRequest, code: "SURVEY_ANSWER_INVALID")
        guard let raw = raw as? [[String: Any]], raw.count <= questions.count else { throw invalid }
        var supplied: [String: [String: Any]] = [:]
        for a in raw {
            guard let id = a["question_id"] as? String, questions.contains(where: { $0.questionId == id }),
                supplied[id] == nil
            else { throw invalid }
            supplied[id] = a
        }
        var out: [[String: Any]] = []
        for question in questions {
            guard let a = supplied[question.questionId] else { if question.required { throw invalid }; continue }
            let options = a["option_ids"] as? [String] ?? []
            let hasOptions = !options.isEmpty, hasRating = a["rating"] != nil && !(a["rating"] is NSNull)
            let text = a["text"] as? String ?? ""
            let hasText = !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            guard a["option_ids"] == nil || a["option_ids"] is [String], a["text"] == nil || a["text"] is String
            else { throw invalid }
            if !hasOptions && !hasRating && !hasText { if question.required { throw invalid }; continue }
            var answer: [String: Any] = ["question_id": question.questionId]
            switch question.type {
            case .rating:
                guard hasRating, !hasOptions, !hasText, let rating = ApplicationWire.integer(a["rating"]),
                    let scale = question.scale, (Int64(scale.min)...Int64(scale.max)).contains(rating)
                else { throw invalid }
                answer["rating"] = Int(rating)
            case .singleChoice, .multipleChoice:
                guard hasOptions, !hasRating, !hasText, Set(options).count == options.count,
                    question.type != .singleChoice || options.count == 1,
                    options.allSatisfy({ id in question.options.contains { $0.optionId == id } })
                else { throw invalid }
                answer["option_ids"] = question.options.map(\.optionId).filter { options.contains($0) }
            default:
                guard hasText, !hasOptions, !hasRating else { throw invalid }
                let spaced = text.unicodeScalars.map { scalar -> String in
                    [10, 13, 9, 11, 12, 133].contains(scalar.value) ? " " : String(scalar)
                }.joined()
                guard !spaced.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
                    throw invalid
                }
                let normalized = spaced.trimmingCharacters(in: .whitespacesAndNewlines)
                guard (1...2000).contains(normalized.unicodeScalars.count) else { throw invalid }
                answer["text"] = normalized
            }
            out.append(answer)
        }
        return out
    }
    static func validateDelivery(_ wire: [String: Any], operation: SurveyOperation) throws {
        guard let id = wire["distinct_id"] as? String, ApplicationWire.identifier(id),
            let deliveryID = wire[operation.idField] as? String, ApplicationWire.deliveryID(deliveryID),
            wire["environment"] == nil || (wire["environment"] as? String).map({ $0.utf8.count <= 200 }) == true,
            wire["session_id"] == nil || (wire["session_id"] as? String).map(ApplicationWire.identifier) == true
        else { throw ApplicationFailure(.invalidRequest) }
    }
    static func receipt(_ data: Data, operation: SurveyOperation) throws -> SurveyReceipt {
        let root = try ApplicationWire.object(data)
        guard let stamp = root[operation.timestamp] as? String, let time = try? ApplicationTimestamp(stamp),
            root["replayed"] == nil || ApplicationWire.bool(root["replayed"]) != nil
        else { throw ApplicationFailure(.invalidResponse, retryable: true) }
        return SurveyReceipt(at: time.date, replayed: ApplicationWire.bool(root["replayed"]) ?? false, timestamp: stamp)
    }
}
