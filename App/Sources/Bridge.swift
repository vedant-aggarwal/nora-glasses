import Foundation

/// The PC side (bridge/glasses_bridge.py). Every glasses event goes there, questions go to Nora through it, and it
/// sends back what to say. config.json on the PC decides what each glasses gesture does, so behaviour changes
/// without a new iPhone build.
struct BridgeReply: Decodable {
  var say: String?
  var heard: String?
  var error: String?
}

struct InboxItem: Decodable, Identifiable {
  var id: String
  var say: String
  var expect: String?
}

struct BridgeConfig: Decodable {
  /// glasses event name -> action name (call, listen, look, photo, event, task, none, stream)
  var actions: [String: String] = [:]
  var listenSeconds: Double?
  var lookPrompt: String?
  var speakReplies: Bool?
  var inboxWhileForegroundOnly: Bool?
  /// Glasses speech: a final transcript that starts with this word goes to Nora ("nora, what's next today").
  var wakeWord: String?

  static let fallback = BridgeConfig(actions: [
    "doubleTap": "call",
    "capturePress": "listen",
    "captureDouble": "look",
    "captureHold": "task",
    "swipeForward": "event",
    "swipeBack": "event",
    "nod": "event",
    "shake": "event",
  ], listenSeconds: 10, lookPrompt: "What am I looking at? Tell me what matters about it.", speakReplies: true, wakeWord: "nora")
}

actor BridgeClient {
  static let shared = BridgeClient()

  private func request(_ path: String, method: String = "GET", body: Data? = nil, headers: [String: String] = [:],
                       timeout: TimeInterval = 70) throws -> URLRequest {
    guard let url = URL(string: Settings.bridge + path), let token = Settings.token else {
      throw URLError(.userAuthenticationRequired)
    }
    var r = URLRequest(url: url, timeoutInterval: timeout)
    r.httpMethod = method
    r.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
    for (k, v) in headers { r.setValue(v, forHTTPHeaderField: k) }
    r.httpBody = body
    return r
  }

  private func send<T: Decodable>(_ r: URLRequest, as type: T.Type) async throws -> T {
    let (data, resp) = try await URLSession.shared.data(for: r)
    let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
    if code == 401 { throw URLError(.userAuthenticationRequired) }
    return try JSONDecoder().decode(T.self, from: data)
  }

  func health() async -> Bool {
    guard let url = URL(string: Settings.bridge + "/health") else { return false }
    guard let (_, resp) = try? await URLSession.shared.data(from: url) else { return false }
    return (resp as? HTTPURLResponse)?.statusCode == 200
  }

  func config() async -> BridgeConfig? {
    guard let r = try? request("/config", timeout: 10) else { return nil }
    return try? await send(r, as: BridgeConfig.self)
  }

  func event(_ type: String, detail: [String: String] = [:]) async -> BridgeReply? {
    let body = try? JSONSerialization.data(withJSONObject: ["type": type, "detail": detail])
    guard let r = try? request("/event", method: "POST", body: body, headers: ["Content-Type": "application/json"], timeout: 15) else { return nil }
    return try? await send(r, as: BridgeReply.self)
  }

  func ask(text: String, image: Data? = nil, task: Bool = false) async -> BridgeReply {
    var obj: [String: Any] = ["text": text, "task": task]
    if let image { obj["image"] = image.base64EncodedString() }
    do {
      let body = try JSONSerialization.data(withJSONObject: obj)
      let r = try request("/ask", method: "POST", body: body, headers: ["Content-Type": "application/json"], timeout: 90)
      return try await send(r, as: BridgeReply.self)
    } catch {
      return BridgeReply(say: "I couldn't reach your PC.", error: "\(error)")
    }
  }

  func audio(_ file: URL, task: Bool = false) async -> BridgeReply {
    do {
      let data = try Data(contentsOf: file)
      let r = try request("/audio", method: "POST", body: data,
                          headers: ["Content-Type": "audio/mp4", "X-Audio-Ext": "m4a", "X-Task": task ? "1" : "0"], timeout: 120)
      return try await send(r, as: BridgeReply.self)
    } catch {
      return BridgeReply(say: "I couldn't reach your PC.", error: "\(error)")
    }
  }

  struct Inbox: Decodable { var items: [InboxItem] }

  func inbox(wait: Int = 25) async -> [InboxItem]? {
    guard let r = try? request("/inbox?wait=\(wait)", timeout: TimeInterval(wait + 15)) else { return nil }
    return (try? await send(r, as: Inbox.self))?.items
  }
}
