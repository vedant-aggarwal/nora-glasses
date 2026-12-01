import Foundation
import SwiftUI

/// Decides what each glasses event does. The mapping comes from the PC bridge's config.json (fallback built in):
///   call   - start or end a live voice call with Nora (her realtime voice, ~10 s to pick up)
///   listen - beep, record a short command from the glasses' mics, Nora answers in his ear (fast, no call)
///   task   - like listen, but it always becomes real work in her main session (she reports on WhatsApp)
///   look   - take a photo, beep, record his question about it, Nora answers about what he sees
///   photo  - take a photo and send it to Nora with the config's lookPrompt, no question
///   stream - toggle the live camera preview
///   event  - just tell the bridge (it may answer with something to say, or answer an open yes/no question)
///   none   - ignore
@MainActor
final class Router: ObservableObject {
  @Published var config = BridgeConfig.fallback
  @Published var bridgeOnline = false
  @Published var busy: String?
  @Published var lastHeard: String?
  @Published var lastSaid: String?
  @Published var pendingQuestion: InboxItem?

  let glasses: GlassesController
  let call: NoraCall
  let voice: Voice
  private var inboxTask: Task<Void, Never>?

  init(glasses: GlassesController, call: NoraCall, voice: Voice) {
    self.glasses = glasses
    self.call = call
    self.voice = voice
    glasses.onEvent = { [weak self] name in self?.handle(name) }
    glasses.onTranscript = { [weak self] text in self?.heard(text) }
  }

  // MARK: Bridge connection

  func refresh() {
    Task {
      bridgeOnline = await BridgeClient.shared.health()
      if let c = await BridgeClient.shared.config(), !c.actions.isEmpty { config = c }
    }
  }

  /// Long-polls the bridge for things Nora wants to say (and yes/no questions answered by nodding).
  func startInbox() {
    guard inboxTask == nil else { return }
    inboxTask = Task { [weak self] in
      while !Task.isCancelled {
        guard Settings.token != nil else { try? await Task.sleep(for: .seconds(5)); continue }
        guard let items = await BridgeClient.shared.inbox(wait: 25) else {
          await MainActor.run { self?.bridgeOnline = false }
          try? await Task.sleep(for: .seconds(5))
          continue
        }
        await MainActor.run {
          self?.bridgeOnline = true
          for it in items { self?.deliver(it) }
        }
      }
    }
  }

  func stopInbox() {
    inboxTask?.cancel()
    inboxTask = nil
  }

  private func deliver(_ item: InboxItem) {
    if item.expect == "yesno" {
      pendingQuestion = item
      speak(item.say + " Nod for yes, shake for no.")
    } else {
      speak(item.say)
    }
  }

  // MARK: Events

  func action(for event: String) -> String { config.actions[event] ?? "event" }

  func handle(_ event: String) {
    if (event == "nod" || event == "shake"), glasses.speakGestures, pendingQuestion == nil {
      voice.say(event == "nod" ? "yes" : "no")
    }
    let act = action(for: event)
    switch act {
    case "call": call.toggle(reason: "glasses")
    case "listen": listen(task: false)
    case "task": listen(task: true)
    case "look": look(withQuestion: true)
    case "photo": look(withQuestion: false)
    case "stream": glasses.streaming ? glasses.stopStream() : glasses.startStream()
    case "none": break
    default: sendEvent(event)
    }
  }

  private func sendEvent(_ event: String) {
    if event == "nod" || event == "shake" { pendingQuestion = nil }
    Task {
      if let r = await BridgeClient.shared.event(event), let s = r.say, !s.isEmpty { speak(s) }
    }
  }

  // MARK: Actions

  func listen(task: Bool) {
    if voice.recording { voice.finishRecording(); return }
    guard !call.isOn else { return } // the live call already hears him
    voice.stopSpeaking()
    busy = "Listening…"
    voice.record(maxSeconds: config.listenSeconds ?? 10) { [weak self] url in
      guard let self else { return }
      guard let url else { self.busy = nil; return }
      self.busy = "Thinking…"
      Task {
        let r = await BridgeClient.shared.audio(url, task: task)
        self.lastHeard = r.heard
        self.busy = nil
        if let s = r.say { self.speak(s) }
        try? FileManager.default.removeItem(at: url)
      }
    }
  }

  func look(withQuestion: Bool) {
    guard !call.isOn else { return }
    busy = "Taking a photo…"
    let useFrame = glasses.streaming ? glasses.currentFrameJPEG() : nil
    let afterPhoto: (Data?) -> Void = { [weak self] jpeg in
      guard let self else { return }
      guard let jpeg else { self.busy = nil; self.speak("I couldn't get a photo from the glasses."); return }
      if !withQuestion {
        self.busy = "Thinking…"
        Task {
          let r = await BridgeClient.shared.ask(text: self.config.lookPrompt ?? "What am I looking at?", image: jpeg)
          self.busy = nil
          if let s = r.say { self.speak(s) }
        }
        return
      }
      self.busy = "Ask about it…"
      self.voice.record(maxSeconds: self.config.listenSeconds ?? 10) { url in
        self.busy = "Thinking…"
        Task {
          var question = self.config.lookPrompt ?? "What am I looking at?"
          if let url {
            // Transcribe through the bridge, then ask with the photo.
            let heard = await BridgeClient.shared.audio(url, task: false)
            try? FileManager.default.removeItem(at: url)
            if let h = heard.heard, !h.isEmpty { question = h }
            self.lastHeard = heard.heard
          }
          let r = await BridgeClient.shared.ask(text: question, image: jpeg)
          self.busy = nil
          if let s = r.say { self.speak(s) }
        }
      }
    }
    if let useFrame { afterPhoto(useFrame) } else { glasses.capturePhoto(afterPhoto) }
  }

  /// A final transcript from the glasses' speech recognizer: anything after the wake word goes to Nora.
  func heard(_ text: String) {
    let wake = (config.wakeWord ?? "nora").lowercased()
    guard !call.isOn, let r = text.range(of: wake, options: .caseInsensitive) else { return }
    let command = String(text[r.upperBound...]).trimmingCharacters(in: CharacterSet(charactersIn: " ,.!?"))
    guard !command.isEmpty else { voice.say("Yes?"); return }
    lastHeard = command
    busy = "Thinking…"
    Task {
      let reply = await BridgeClient.shared.ask(text: command)
      busy = nil
      if let s = reply.say { speak(s) }
    }
  }

  func speak(_ text: String) {
    lastSaid = text
    guard config.speakReplies ?? true, !call.isOn else { return }
    voice.say(text)
  }
}
