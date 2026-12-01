import AVFoundation
import Foundation

/// One live voice call with Nora (the same Nora as WhatsApp and her phone line), through the relay on the PC.
/// Audio goes through whatever headset iOS routes to: with the glasses connected, that's their mics and speakers.
@MainActor
final class NoraCall: ObservableObject {
  enum Status: Equatable { case idle, connecting, live, failed(String) }

  @Published private(set) var status: Status = .idle
  @Published private(set) var level: Double = 0
  @Published private(set) var route: String = ""

  private var relay: NoraRelay?

  var isOn: Bool { status == .connecting || status == .live }

  func toggle(reason: String = "glasses") {
    isOn ? stop() : start(reason: reason)
  }

  func start(reason: String = "glasses") {
    guard !isOn else { return }
    guard let url = Settings.relayURL, let token = Settings.token else {
      status = .failed("Connect to Nora first: scan the QR from your PC.")
      return
    }
    AVAudioApplication.requestRecordPermission { ok in
      Task { @MainActor in
        guard ok else { self.status = .failed("Microphone access is off. Turn it on in iPhone Settings → Nora Glasses."); return }
        self.open(url: url, token: token, reason: reason)
      }
    }
  }

  private func open(url: URL, token: String, reason: String) {
    let r = NoraRelay(url: url, token: token, incomingId: nil, reason: reason, ownsSession: true)
    r.setSpeaker(false) // keep the audio on the glasses, not the phone's loudspeaker
    r.onState = { [weak self, weak r] in
      guard let self, let r else { return }
      switch r.phase {
      case .connecting: self.status = .connecting
      case .ready: self.status = .live
      case .ended:
        self.status = r.problem.map { .failed($0) } ?? .idle
        self.relay = nil
        self.level = 0
      }
      self.route = AVAudioSession.sharedInstance().currentRoute.outputs.map { $0.portName }.joined(separator: ", ")
    }
    r.onLevel = { [weak self] l in self?.level = l }
    relay = r
    status = .connecting
    r.connect()
    r.whenOpen { @Sendable [weak r] problem in
      if problem == nil { r?.audioReady() }
    }
  }

  func stop() {
    relay?.stop()
    relay = nil
    status = .idle
    level = 0
  }
}
