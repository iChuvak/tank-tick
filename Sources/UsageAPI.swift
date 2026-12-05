import Foundation

struct UsageWindow: Decodable {
    let utilization: Double?      // percent, 0...100
    let resetsAt: String?

    init(utilization: Double?, resetsAt: String?) {
        self.utilization = utilization; self.resetsAt = resetsAt
    }

    var resetDate: Date? {
        guard let s = resetsAt else { return nil }
        let f1 = ISO8601DateFormatter()
        f1.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = f1.date(from: s) { return d }
        let f2 = ISO8601DateFormatter()
        f2.formatOptions = [.withInternetDateTime]
        return f2.date(from: s)
    }
}

struct ExtraUsage: Decodable {
    let isEnabled: Bool?
    let monthlyLimit: Double?
    let usedCredits: Double?
    let utilization: Double?
    let currency: String?
}

/// One entry of the newer `limits` array (late 2026). Per‑model weekly caps such
/// as Fable live only here: `kind == "weekly_scoped"`, model name in
/// `scope.model.display_name`, usage in `percent` (0–100). Every field is
/// decoded leniently — an unexpected shape must never break the whole response.
struct UsageLimit: Decodable {
    let kind: String?
    let group: String?
    let percent: Double?
    let resetsAt: String?
    let modelName: String?
    let isActive: Bool?

    private enum K: String, CodingKey { case kind, group, percent, resetsAt, scope, isActive }
    private enum ScopeK: String, CodingKey { case model }
    private enum ModelK: String, CodingKey { case displayName }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: K.self)
        kind = try? c.decodeIfPresent(String.self, forKey: .kind)
        group = try? c.decodeIfPresent(String.self, forKey: .group)
        percent = try? c.decodeIfPresent(Double.self, forKey: .percent)
        resetsAt = try? c.decodeIfPresent(String.self, forKey: .resetsAt)
        isActive = try? c.decodeIfPresent(Bool.self, forKey: .isActive)
        let scope = try? c.nestedContainer(keyedBy: ScopeK.self, forKey: .scope)
        let model = try? scope?.nestedContainer(keyedBy: ModelK.self, forKey: .model)
        modelName = (try? model?.decodeIfPresent(String.self, forKey: .displayName)) ?? nil
    }

    var window: UsageWindow { UsageWindow(utilization: percent, resetsAt: resetsAt) }
}

struct UsageResponse: Decodable {
    let fiveHour: UsageWindow?
    let sevenDay: UsageWindow?
    let sevenDayOpus: UsageWindow?
    let sevenDaySonnet: UsageWindow?
    let extraUsage: ExtraUsage?
    let limits: [UsageLimit]?

    private enum K: String, CodingKey { case fiveHour, sevenDay, sevenDayOpus, sevenDaySonnet, extraUsage, limits }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: K.self)
        fiveHour = try? c.decodeIfPresent(UsageWindow.self, forKey: .fiveHour)
        sevenDay = try? c.decodeIfPresent(UsageWindow.self, forKey: .sevenDay)
        sevenDayOpus = try? c.decodeIfPresent(UsageWindow.self, forKey: .sevenDayOpus)
        sevenDaySonnet = try? c.decodeIfPresent(UsageWindow.self, forKey: .sevenDaySonnet)
        extraUsage = try? c.decodeIfPresent(ExtraUsage.self, forKey: .extraUsage)
        limits = try? c.decodeIfPresent([UsageLimit].self, forKey: .limits)
    }

    /// Per‑model weekly caps from `limits` (e.g. Fable), in API order.
    var weeklyScoped: [(model: String, window: UsageWindow)] {
        (limits ?? []).compactMap { l in
            guard l.kind == "weekly_scoped", let m = l.modelName, l.percent != nil else { return nil }
            return (model: m, window: l.window)
        }
    }

    var fableWeekly: UsageWindow? {
        weeklyScoped.first { $0.model.lowercased() == "fable" }?.window
    }
}

enum UsageError: LocalizedError {
    case tokenExpired
    case rateLimited
    case http(Int)
    case network(String)
    case refreshFailed(Int)
    case claudeTokenExpired

    var errorDescription: String? {
        switch self {
        case .tokenExpired: return "Token expired and could not be refreshed. Sign in again in the CLI."
        case .refreshFailed(let c): return "Token refresh failed (HTTP \(c)). Sign in again in the CLI."
        case .claudeTokenExpired: return "Claude Code token expired. Use “Sign in with Claude…” below to stay signed in."
        case .rateLimited:  return "Rate limited (429). Backing off and retrying later."
        case .http(let c):  return "Server error: HTTP \(c)"
        case .network(let m): return "Network error: \(m)"
        }
    }
}

enum UsageAPI {
    static let endpoint = URL(string: "https://api.anthropic.com/api/oauth/usage")!

    static func fetch(token: String, completion: @escaping (Result<UsageResponse, Error>) -> Void) {
        fetch(creds: Credentials(accessToken: token, refreshToken: nil, expiresAt: nil,
                                 subscriptionType: nil, raw: [:], rootRaw: [:]), completion: completion)
    }

    static func fetch(creds: Credentials, completion: @escaping (Result<UsageResponse, Error>) -> Void) {
        var req = URLRequest(url: endpoint, timeoutInterval: 20)
        req.setValue("Bearer \(creds.accessToken)", forHTTPHeaderField: "Authorization")
        req.setValue("oauth-2025-04-20", forHTTPHeaderField: "anthropic-beta")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("TankTick/1.5", forHTTPHeaderField: "User-Agent")

        URLSession.shared.dataTask(with: req) { data, resp, err in
            if let err { completion(.failure(UsageError.network(err.localizedDescription))); return }
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            switch code {
            case 200: break
            case 401, 403: completion(.failure(UsageError.tokenExpired)); return
            case 429: completion(.failure(UsageError.rateLimited)); return
            default: completion(.failure(UsageError.http(code))); return
            }
            let dec = JSONDecoder()
            dec.keyDecodingStrategy = .convertFromSnakeCase
            do {
                completion(.success(try dec.decode(UsageResponse.self, from: data ?? Data())))
            } catch {
                completion(.failure(error))
            }
        }.resume()
    }
}
