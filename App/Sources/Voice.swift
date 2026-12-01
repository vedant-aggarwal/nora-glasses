import AVFoundation
import AudioToolbox
import Foundation

/// Speaks text in his ear (the glasses are the Bluetooth headset) and records short voice commands from the glasses'
/// mics. Both use the shared audio session with Bluetooth on; a live Nora call owns the session while it runs.
@MainActor
final class Voice: NSObject, ObservableObject, AVSpeechSynthesizerDelegate, AVAudioRecorderDelegate {
  @Published private(set) var speaking = false
  @Published private(set) var recording = false
  @Published private(set) var micLevel: Double = 0
  @Published var voiceId: String = UserDefaults.standard.string(forKey: "voiceId") ?? "" {
    didSet { UserDefaults.standard.set(voiceId, forKey: "voiceId") }
  }

  private let synth = AVSpeechSynthesizer()
  private var recorder: AVAudioRecorder?
  private var meterTimer: Timer?
  private var recordDone: ((URL?) -> Void)?
  private var heardSpeech = false
  private var silenceSince: Date?
  private var startedAt = Date()
  private var maxSeconds: Double = 10

  override init() {
    super.init()
    synth.delegate = self
  }

  static var voices: [AVSpeechSynthesisVoice] {
    AVSpeechSynthesisVoice.speechVoices().filter { $0.language.hasPrefix("en") || $0.language.hasPrefix("hi") }
      .sorted { $0.language + $0.name < $1.language + $1.name }
  }

  private func activate() {
    let s = AVAudioSession.sharedInstance()
    try? s.setCategory(.playAndRecord, mode: .default, options: [.allowBluetooth, .allowBluetoothA2DP, .duckOthers])
    try? s.setActive(true)
    try? s.overrideOutputAudioPort(.none)
  }

  var route: String {
    AVAudioSession.sharedInstance().currentRoute.outputs.map { $0.portName }.joined(separator: ", ")
  }

  // MARK: Speak

  func say(_ text: String) {
    let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !t.isEmpty else { return }
    activate()
    let u = AVSpeechUtterance(string: t)
    if !voiceId.isEmpty, let v = AVSpeechSynthesisVoice(identifier: voiceId) {
      u.voice = v
    } else {
      u.voice = AVSpeechSynthesisVoice(language: "en-IN") ?? AVSpeechSynthesisVoice(language: "en-US")
    }
    u.rate = AVSpeechUtteranceDefaultSpeechRate * 1.05
    speaking = true
    synth.speak(u)
  }

  func stopSpeaking() { synth.stopSpeaking(at: .immediate) }

  nonisolated func speechSynthesizer(_ s: AVSpeechSynthesizer, didFinish u: AVSpeechUtterance) {
    Task { @MainActor in self.speaking = s.isSpeaking }
  }

  nonisolated func speechSynthesizer(_ s: AVSpeechSynthesizer, didCancel u: AVSpeechUtterance) {
    Task { @MainActor in self.speaking = false }
  }

  // MARK: Record

  static func beep(start: Bool) { AudioServicesPlaySystemSound(start ? 1113 : 1114) }

  /// Records until he stops talking (about 1.2 s of quiet after speech) or `maxSeconds`. Calls back with an m4a file.
  func record(maxSeconds: Double = 10, done: @escaping (URL?) -> Void) {
    guard !recording else { return }
    AVAudioApplication.requestRecordPermission { ok in
      Task { @MainActor in
        guard ok else { done(nil); return }
        self.beginRecording(maxSeconds: maxSeconds, done: done)
      }
    }
  }

  private func beginRecording(maxSeconds: Double, done: @escaping (URL?) -> Void) {
    let s = AVAudioSession.sharedInstance()
    try? s.setCategory(.playAndRecord, mode: .default, options: [.allowBluetooth])
    try? s.setActive(true)
    // Prefer the glasses' mic (Bluetooth HFP input) when it's there.
    if let bt = s.availableInputs?.first(where: { $0.portType == .bluetoothHFP }) { try? s.setPreferredInput(bt) }
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("cmd-\(Int(Date().timeIntervalSince1970)).m4a")
    let settings: [String: Any] = [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 16000, AVNumberOfChannelsKey: 1,
                                   AVEncoderAudioQualityKey: AVAudioQuality.medium.rawValue]
    do {
      let r = try AVAudioRecorder(url: url, settings: settings)
      r.isMeteringEnabled = true
      r.delegate = self
      Voice.beep(start: true)
      // The beep plays first, then recording starts, so the beep isn't in the clip.
      DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
        r.record()
        self.recorder = r
        self.recordDone = done
        self.recording = true
        self.heardSpeech = false
        self.silenceSince = nil
        self.startedAt = Date()
        self.maxSeconds = maxSeconds
        self.meterTimer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
          Task { @MainActor in self?.meter() }
        }
      }
    } catch {
      done(nil)
    }
  }

  private func meter() {
    guard let r = recorder, recording else { return }
    r.updateMeters()
    let db = Double(r.averagePower(forChannel: 0))   // about -160 (silence) to 0
    let level = max(0, min(1, (db + 55) / 45))
    micLevel = level
    let elapsed = Date().timeIntervalSince(startedAt)
    if level > 0.35 { heardSpeech = true; silenceSince = nil } else if heardSpeech, silenceSince == nil { silenceSince = Date() }
    let quietLongEnough = heardSpeech && (silenceSince.map { Date().timeIntervalSince($0) > 1.2 } ?? false)
    let nothingSaid = !heardSpeech && elapsed > 5
    if quietLongEnough || nothingSaid || elapsed > maxSeconds { finishRecording(keep: heardSpeech) }
  }

  /// Ends the recording now (a second press of the same button).
  func finishRecording(keep: Bool = true) {
    guard let r = recorder, recording else { return }
    meterTimer?.invalidate(); meterTimer = nil
    recording = false
    micLevel = 0
    let url = r.url
    r.stop()
    recorder = nil
    Voice.beep(start: false)
    let done = recordDone
    recordDone = nil
    done?(keep ? url : nil)
  }
}
