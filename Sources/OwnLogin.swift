import Foundation
import Network
import CryptoKit
import AppKit

/// Tank Tick's own claude.ai sign‑in, independent of Claude Code.
///
/// Why: Claude Code's access token lives a few hours and only Claude Code may
/// refresh it (refresh tokens rotate — refreshing it here would sign Claude
/// Code out). So the app gets its own token pair through the same public
/// OAuth flow Claude Code uses (fixed client id, PKCE, redirect to a localhost
/// port), asking only for `user:profile` — enough to read usage, not enough
/// to run models or create API keys. It stores the pair in its own Keychain
/// item and refreshes it itself.
///
/// Caveat: the client id and endpoints are Claude Code's and undocumented;
/// Anthropic may change or restrict them.
enum OwnLogin {
    static let clientID = "9d1c250a-e61b-44d9-88ed-5944d1962f5e"
    static let authorizeURL = URL(string: "https://claude.com/cai/oauth/authorize")!
    static let tokenURL = URL(string: "https://platform.claude.com/v1/oauth/token")!
    static let scope = "user:profile"
    static let service = "TankTick-credentials"
    /// Refresh this long before the access token expires.
    static let refreshMargin: TimeInterval = 10 * 60

    struct Tokens: Codable {
        var accessToken: String
        var refreshToken: String
        var expiresAt: Date

        var needsRefresh: Bool { expiresAt.timeIntervalSinceNow < OwnLogin.refreshMargin }
    }

    enum Failure: LocalizedError {
        case timedOut, denied(String), stateMismatch, listener(String)
        case exchange(Int), refresh(Int), keychain

        var errorDescription: String? {
            switch self {
            case .timedOut: return "Sign‑in timed out. Try “Sign in with Claude…” again."
            case .denied(let why): return "Sign‑in was not completed (\(why))."
            case .stateMismatch: return "Sign‑in answer didn't match the request. Try again."
            case .listener(let why): return "Couldn't start the sign‑in callback: \(why)"
            case .exchange(let c): return "Sign‑in failed at the token step (HTTP \(c)). Try again."
            case .refresh(let c): return "Tank Tick sign‑in expired (HTTP \(c)). Use “Sign in with Claude…”."
            case .keychain: return "Couldn't save the sign‑in to Keychain."
            }
        }
    }

    // MARK: Storage — own Keychain item, via /usr/bin/security (no prompts after rewrites)

    static func stored() -> Tokens? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/security")
        p.arguments = ["find-generic-password", "-s", service, "-a", NSUserName(), "-w"]
        let out = Pipe(); p.standardOutput = out; p.standardError = Pipe()
        do { try p.run() } catch { return nil }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        guard p.terminationStatus == 0,
              let text = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
              let json = text.data(using: .utf8) else { return nil }
        let dec = JSONDecoder(); dec.dateDecodingStrategy = .millisecondsSince1970
        return try? dec.decode(Tokens.self, from: json)
    }

    static var isSignedIn: Bool { stored() != nil }

    @discardableResult
    static func save(_ t: Tokens) -> Bool {
        let enc = JSONEncoder(); enc.dateEncodingStrategy = .millisecondsSince1970
        guard let data = try? enc.encode(t), let json = String(data: data, encoding: .utf8),
              !json.contains("'") else { return false }
        // Commands go through stdin (`security -i`) so the secret never shows up in `ps`.
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/security")
        p.arguments = ["-i"]
        let input = Pipe(); p.standardInput = input
        p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return false }
        let line = "add-generic-password -U -s '\(service)' -a '\(NSUserName())' -w '\(json)'\n"
        input.fileHandleForWriting.write(Data(line.utf8))
        try? input.fileHandleForWriting.close()
        p.waitUntilExit()
        return p.terminationStatus == 0 && stored() != nil
    }

    static func signOut() {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/security")
        p.arguments = ["delete-generic-password", "-s", service, "-a", NSUserName()]
        p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice
        try? p.run(); p.waitUntilExit()
    }

    // MARK: Token endpoint

    /// Completion gets the token pair on HTTP 200, otherwise nil and the status code.
    private static func post(_ body: [String: String],
                             completion: @escaping (Tokens?, Int) -> Void) {
        var req = URLRequest(url: tokenURL, timeoutInterval: 30)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.httpBody = try? JSONSerialization.data(withJSONObject: body)
        URLSession.shared.dataTask(with: req) { data, resp, _ in
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            guard code == 200,
                  let json = try? JSONSerialization.jsonObject(with: data ?? Data()) as? [String: Any],
                  let access = json["access_token"] as? String, !access.isEmpty,
                  let refresh = json["refresh_token"] as? String, !refresh.isEmpty
            else { completion(nil, code); return }
            let ttl = (json["expires_in"] as? Double) ?? 3600
            completion(Tokens(accessToken: access, refreshToken: refresh,
                              expiresAt: Date(timeIntervalSinceNow: ttl)), code)
        }.resume()
    }

    /// A usable access token: the stored one, or a refreshed one if it's near expiry
    /// (or `force` after a 401). The rotated pair is saved before it's handed out.
    static func validToken(force: Bool = false, completion: @escaping (Result<String, Error>) -> Void) {
        guard let t = stored() else { completion(.failure(Failure.refresh(0))); return }
        if !force && !t.needsRefresh { completion(.success(t.accessToken)); return }
        post(["grant_type": "refresh_token", "refresh_token": t.refreshToken,
              "client_id": clientID, "scope": scope]) { fresh, code in
            guard let fresh else { completion(.failure(Failure.refresh(code))); return }
            guard save(fresh) else { completion(.failure(Failure.keychain)); return }
            completion(.success(fresh.accessToken))
        }
    }

    // MARK: Sign‑in flow (browser + localhost callback)

    private static var active: SignInSession?

    /// Opens the browser on claude.ai's consent page and waits up to 5 minutes for
    /// the redirect back to http://localhost:<port>/callback. Completion on main.
    static func signIn(completion: @escaping (Result<Void, Error>) -> Void) {
        active?.cancel()
        let s = SignInSession { result in
            DispatchQueue.main.async { active = nil; completion(result) }
        }
        active = s
        s.start()
    }

    fileprivate static func base64URL(_ d: Data) -> String {
        d.base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }
    fileprivate static func randomToken() -> String {
        var b = [UInt8](repeating: 0, count: 32)
        _ = SecRandomCopyBytes(kSecRandomDefault, b.count, &b)
        return base64URL(Data(b))
    }

    fileprivate static func exchange(code: String, verifier: String, state: String, port: UInt16,
                                     completion: @escaping (Result<Void, Error>) -> Void) {
        post(["grant_type": "authorization_code", "code": code,
              "redirect_uri": "http://localhost:\(port)/callback", "client_id": clientID,
              "code_verifier": verifier, "state": state]) { t, code in
            guard let t else { completion(.failure(Failure.exchange(code))); return }
            completion(save(t) ? .success(()) : .failure(Failure.keychain))
        }
    }
}

/// One sign‑in attempt: a loopback‑only listener on a random port, PKCE secrets,
/// and a 5‑minute timeout. Everything is thrown away when it ends.
private final class SignInSession {
    private let verifier = OwnLogin.randomToken()
    private let state = OwnLogin.randomToken()
    private var listener: NWListener?
    private var finished = false
    private let queue = DispatchQueue(label: "tanktick.signin")
    private let done: (Result<Void, Error>) -> Void

    init(done: @escaping (Result<Void, Error>) -> Void) { self.done = done }

    func start() {
        let params = NWParameters.tcp
        params.acceptLocalOnly = true
        do { listener = try NWListener(using: params, on: .any) }
        catch { finish(.failure(OwnLogin.Failure.listener(error.localizedDescription))); return }

        listener?.stateUpdateHandler = { [weak self] st in
            guard let self else { return }
            switch st {
            case .ready:
                guard let port = self.listener?.port?.rawValue else { return }
                DispatchQueue.main.async { NSWorkspace.shared.open(self.authorizeURL(port: port)) }
            case .failed(let e):
                self.finish(.failure(OwnLogin.Failure.listener(e.localizedDescription)))
            default: break
            }
        }
        listener?.newConnectionHandler = { [weak self] conn in self?.handle(conn) }
        listener?.start(queue: queue)
        queue.asyncAfter(deadline: .now() + 300) { [weak self] in self?.finish(.failure(OwnLogin.Failure.timedOut)) }
    }

    func cancel() { queue.async { [weak self] in self?.finished = true; self?.listener?.cancel() } }

    private func authorizeURL(port: UInt16) -> URL {
        let challenge = OwnLogin.base64URL(Data(SHA256.hash(data: Data(verifier.utf8))))
        var c = URLComponents(url: OwnLogin.authorizeURL, resolvingAgainstBaseURL: false)!
        c.queryItems = [
            URLQueryItem(name: "code", value: "true"),
            URLQueryItem(name: "client_id", value: OwnLogin.clientID),
            URLQueryItem(name: "response_type", value: "code"),
            URLQueryItem(name: "redirect_uri", value: "http://localhost:\(port)/callback"),
            URLQueryItem(name: "scope", value: OwnLogin.scope),
            URLQueryItem(name: "code_challenge", value: challenge),
            URLQueryItem(name: "code_challenge_method", value: "S256"),
            URLQueryItem(name: "state", value: state),
        ]
        return c.url!
    }

    private func handle(_ conn: NWConnection) {
        conn.start(queue: queue)
        conn.receive(minimumIncompleteLength: 1, maximumLength: 16 * 1024) { [weak self] data, _, _, _ in
            guard let self else { conn.cancel(); return }
            let text = data.flatMap { String(data: $0, encoding: .utf8) } ?? ""
            // Request line: "GET /callback?code=…&state=… HTTP/1.1"
            let target = text.split(separator: "\r\n").first?.split(separator: " ").dropFirst().first.map(String.init) ?? ""
            guard let comps = URLComponents(string: "http://localhost" + target), comps.path == "/callback" else {
                self.reply(conn, status: "404 Not Found", body: "Not found"); return   // favicon etc.
            }
            let q = Dictionary((comps.queryItems ?? []).map { ($0.name, $0.value ?? "") }, uniquingKeysWith: { a, _ in a })
            let port = self.listener?.port?.rawValue ?? 0
            if let err = q["error"] {
                self.reply(conn, status: "200 OK", body: "Sign‑in cancelled. You can close this tab.")
                self.finish(.failure(OwnLogin.Failure.denied(err))); return
            }
            guard q["state"] == self.state else {
                self.reply(conn, status: "400 Bad Request", body: "State mismatch.")
                self.finish(.failure(OwnLogin.Failure.stateMismatch)); return
            }
            guard var code = q["code"], !code.isEmpty else {
                self.reply(conn, status: "400 Bad Request", body: "No code.")
                self.finish(.failure(OwnLogin.Failure.denied("no code"))); return
            }
            if let hash = code.firstIndex(of: "#") { code = String(code[..<hash]) }
            self.reply(conn, status: "200 OK", body: "Tank Tick is signed in. You can close this tab.")
            self.listener?.cancel()
            OwnLogin.exchange(code: code, verifier: self.verifier, state: self.state, port: port) { r in
                self.queue.async { self.finish(r) }
            }
        }
    }

    private func reply(_ conn: NWConnection, status: String, body: String) {
        let html = "<!doctype html><meta charset=utf-8><title>Tank Tick</title>" +
            "<body style=\"font:15px -apple-system;padding:40px\">\(body)</body>"
        let resp = "HTTP/1.1 \(status)\r\nContent-Type: text/html; charset=utf-8\r\n" +
            "Content-Length: \(html.utf8.count)\r\nConnection: close\r\n\r\n" + html
        conn.send(content: Data(resp.utf8), completion: .contentProcessed { _ in conn.cancel() })
    }

    private func finish(_ r: Result<Void, Error>) {
        guard !finished else { return }
        finished = true
        listener?.cancel()
        done(r)
    }
}
