import Foundation
import SwiftUI
import UIKit
import simd
import MWDATCore
import MWDATCamera
import MWDATInputs
import MWDATMotion
import MWDATSpeech

/// Everything that talks to the glasses through Meta's Device Access Toolkit: registration with the Meta AI app, the
/// device session, touchpad/capture-button input, head motion, photos and the live camera stream.
/// Patterns follow Meta's CameraAccess and BirdSpotter samples (DAT iOS 1.1).
///
/// Events go out through `onEvent` as plain strings ("doubleTap", "swipeForward", "captureHold", "nod"...), so the
/// app's router (and the PC bridge's config) decide what each one does.
@MainActor
final class GlassesController: ObservableObject {
  // Status
  @Published var registrationState: RegistrationState
  @Published var deviceIds: [DeviceIdentifier] = []
  @Published var sessionState: DeviceSessionState = .idle
  @Published var inputsState: InputsState = .inactive
  @Published var motionState: MotionState = .stopped
  @Published var deviceName = ""
  @Published var compatibility = ""
  @Published var battery: Int?
  @Published var events: [String] = []
  @Published var errorMessage: String?

  // Motion
  @Published var motionOn = true
  @Published var motionError: String?
  @Published var gyro: [Double] = [0, 0, 0]
  @Published var accel: [Double] = [0, 0, 0]
  @Published var motionSamples = 0
  @Published var motionRate: Double = 0
  @Published var nods = 0
  @Published var shakes = 0
  @Published var lastGesture: String?
  @Published var calibrationNote: String?
  @Published var threshold: Double = 1.2 { didSet { detector.threshold = threshold } }
  @Published var minFlips = 2 { didSet { detector.minFlips = minFlips } }
  @Published var speakGestures = false
  let detector = NodDetector()

  // Speech (on-device recognition on the glasses)
  @Published var speechOn = false
  @Published var speechState = "stopped"
  @Published var speechPartial = ""
  @Published var speechLocale: String?
  /// A final transcript from the glasses' own recognizer.
  var onTranscript: ((String) -> Void)?
  private var speech: Speech?
  private let speechTokens = ListenerTokenBag()
  private var speechWatchdog: Task<Void, Never>?

  // Camera
  @Published var photo: UIImage?
  @Published var previewFrame: UIImage?
  @Published var streaming = false

  /// Every glasses event, as a name the router understands.
  var onEvent: ((String) -> Void)?
  /// A photo arrived (JPEG data) for whoever asked for it.
  private var photoWaiters: [(Data?) -> Void] = []

  var connected: Bool { sessionState == .started }
  var registered: Bool { registrationState == .registered }

  var statusLine: String {
    if registrationState != .registered { return "Not connected to Meta AI yet" }
    if deviceIds.isEmpty { return "Registered. No glasses found" }
    switch sessionState {
    case .started: return "Session live"
    case .starting: return "Starting session…"
    case .paused: return "Paused (single tap on glasses resumes)"
    case .stopping, .stopped: return "Session stopped"
    case .idle: return "Ready. Start a session"
    @unknown default: return "Session: \(sessionState)"
    }
  }

  private let wearables: any WearablesInterface
  private var session: DeviceSession?
  private var inputs: Inputs?
  private var motion: Motion?
  private var camera: Camera?
  private var pendingCapture = false
  private var keepStreaming = false
  private var pendingShortPress: Task<Void, Never>?

  private var registrationTask: Task<Void, Never>?
  private var devicesTask: Task<Void, Never>?
  private var sessionStateTask: Task<Void, Never>?
  private var sessionErrorTask: Task<Void, Never>?
  private var inputsTask: Task<Void, Never>?
  private var motionTask: Task<Void, Never>?
  private var attachTask: Task<Void, Never>?

  private let inputsTokens = ListenerTokenBag()
  private let motionTokens = ListenerTokenBag()
  private let cameraTokens = ListenerTokenBag()
  private let deviceTokens = ListenerTokenBag()

  private var rateCount = 0
  private var rateStart = Date()
  private var lastSampleNs: Int64 = 0

  init() {
    let w = Wearables.shared
    wearables = w
    registrationState = w.registrationState
    deviceIds = w.devices
    detector.onCalibrated = { [weak self] g, axis in
      Task { @MainActor in
        self?.calibrationNote = "\(g == .nod ? "Nod" : "Shake") is axis \(["x", "y", "z"][axis])."
      }
    }
    registrationTask = Task { [weak self] in
      for await state in w.registrationStateStream() {
        self?.registrationState = state
        if state == .registered { self?.autoStart() }
      }
    }
    devicesTask = Task { [weak self] in
      for await ids in w.devicesStream() {
        self?.deviceIds = ids
        self?.watchDevice()
        self?.autoStart()
      }
    }
  }

  func log(_ s: String) {
    let f = DateFormatter()
    f.dateFormat = "HH:mm:ss"
    events.insert("\(f.string(from: Date())) \(s)", at: 0)
    if events.count > 200 { events.removeLast(events.count - 200) }
  }

  // MARK: Registration

  func register() {
    guard registrationState != .registering else { return }
    Task {
      do {
        try await wearables.startRegistration()
      } catch let error as RegistrationError {
        errorMessage = "Registration: \(error.description)"
        log("registration error: \(error.description)")
      } catch {
        errorMessage = "Registration: \(error.localizedDescription)"
      }
    }
  }

  func unregister() {
    Task {
      do { try await wearables.startUnregistration() } catch { errorMessage = "Unregister: \(error.localizedDescription)" }
    }
  }

  func handleOpenURL(_ url: URL) {
    Task {
      do {
        _ = try await wearables.handleUrl(url, onRegistrationRequest: { request in
          Task {
            do { try await request.continueRegistration() } catch { NSLog("[Glasses] continueRegistration failed: \(error)") }
          }
        })
      } catch let error as WearablesHandleURLError {
        errorMessage = "Meta AI callback: \(error.description)"
      } catch {
        errorMessage = "Meta AI callback: \(error.localizedDescription)"
      }
    }
  }

  func requestMicrophonePermission() {
    Task {
      do {
        let s = try await wearables.requestPermission(.microphone)
        log("glasses microphone permission: \(s == .granted ? "granted" : "denied")")
      } catch {
        log("microphone permission error: \(error)")
      }
    }
  }

  private func watchDevice() {
    guard let id = deviceIds.first, let d = wearables.deviceForIdentifier(id) else { return }
    deviceName = d.nameOrId()
    compatibility = "\(d.compatibility())"
    battery = d.batteryLevel
    deviceTokens.clear()
    d.addDeviceStateListener { [weak self] state in
      Task { @MainActor in
        guard let self else { return }
        self.battery = state.batteryLevel
        if state.donState == .donned, self.connected { self.reattachSensors() } // known issue: inputs stop after re-wear
      }
    }.store(in: deviceTokens)
    d.addCompatibilityListener { [weak self] c in
      Task { @MainActor in self?.compatibility = "\(c)" }
    }.store(in: deviceTokens)
  }

  // MARK: Session

  private func autoStart() {
    guard registered, session == nil, !deviceIds.isEmpty else { return }
    startSession()
  }

  func startSession() {
    guard session == nil else { reattachSensors(); return }
    guard registrationState == .registered else { errorMessage = "Connect to Meta AI first."; return }
    let ids = wearables.devices
    let live = ids.first { wearables.deviceForIdentifier($0)?.linkState == .connected }
    guard let deviceId = live ?? ids.first else { errorMessage = "No glasses found. Open Meta AI and connect them."; return }
    do {
      let s = try wearables.createSession(deviceSelector: SpecificDeviceSelector(device: deviceId))
      session = s
      let states = s.stateStream()
      let errors = s.errorStream()
      sessionStateTask = Task { [weak self] in for await st in states { self?.onSessionState(st) } }
      sessionErrorTask = Task { [weak self] in for await e in errors { self?.onSessionError(e) } }
      try s.start()
      log("session starting")
    } catch {
      errorMessage = "Session: \(error)"
      log("session error: \(error)")
      session = nil
    }
  }

  func stopSession() { session?.stop() }

  private func onSessionState(_ state: DeviceSessionState) {
    sessionState = state
    log("session \(state)")
    switch state {
    case .started:
      reattachSensors()
      if keepStreaming && camera == nil { startStream() }
    case .stopped:
      teardownCapabilities()
      sessionStateTask = nil
      sessionErrorTask?.cancel(); sessionErrorTask = nil
      session = nil
    default:
      break
    }
  }

  private func onSessionError(_ error: DeviceSessionError) {
    log("session error: \(error.description)")
    switch error {
    case .datAppOnTheGlassesUpdateRequired:
      errorMessage = "The glasses app needs an update."
      Task { try? await wearables.openDATGlassesAppUpdate() }
    case .dwaOutOfStuRange:
      break
    default:
      errorMessage = "Session: \(error.description)"
    }
  }

  // MARK: Inputs + Motion

  func reattachSensors() {
    attachTask?.cancel()
    attachTask = Task { [weak self] in
      guard let self else { return }
      for _ in 0..<20 {
        if Task.isCancelled { return }
        if self.session?.device?.linkState == .connected { break }
        try? await Task.sleep(for: .milliseconds(250))
      }
      try? await Task.sleep(for: .milliseconds(500))
      if Task.isCancelled { return }
      self.detachInputs()
      self.detachMotion()
      self.attachInputs()
      if self.motionOn { self.attachMotion() }
      if self.speechOn { self.detachSpeech(); self.attachSpeech() }
    }
  }

  private func attachInputs() {
    guard let session, inputs == nil else { return }
    let attached: Inputs?
    do {
      attached = try session.addInputs(configuration: InputsConfiguration(sources: [.captouch, .captureButton], consumeBack: true))
    } catch {
      log("addInputs failed: \(error)")
      return
    }
    guard let i = attached else { log("inputs unavailable"); return }
    inputs = i
    i.statePublisher.listen { [weak self] st in
      Task { @MainActor in self?.inputsState = st; self?.log("inputs \(st)") }
    }.store(in: inputsTokens)
    i.errorPublisher.listen { [weak self] e in
      Task { @MainActor in self?.log("inputs error: \(e.description)") }
    }.store(in: inputsTokens)
    let stream = i.events
    inputsTask = Task { [weak self] in for await e in stream { self?.handle(e) } }
  }

  private func detachInputs() {
    inputsTask?.cancel(); inputsTask = nil
    inputsTokens.clear()
    if inputs != nil { try? session?.removeInputs() }
    inputs = nil
  }

  private func handle(_ event: InputEvent) {
    switch event {
    case let .nav(direction, _, _):
      let name: String
      switch direction {
      case .up: name = "swipeUp"
      case .down: name = "swipeDown"
      case .left: name = "swipeBack"
      case .right: name = "swipeForward"
      @unknown default: name = "swipe"
      }
      emit(name)
    case .select:
      emit("doubleTap")
    case .back:
      emit("back")
    case .button:
      emit("actionButton")
    case let .capture(press, _, _):
      switch press {
      case .shortPress:
        pendingShortPress?.cancel()
        pendingShortPress = Task { [weak self] in
          try? await Task.sleep(for: .milliseconds(450))
          guard !Task.isCancelled else { return }
          self?.emit("capturePress")
        }
      case .doublePress:
        pendingShortPress?.cancel(); pendingShortPress = nil
        emit("captureDouble")
      case .hold:
        pendingShortPress?.cancel(); pendingShortPress = nil
        emit("captureHold")
      @unknown default:
        emit("capture")
      }
    case let .drag(action, x, y, _, _, _, _):
      log(String(format: "drag \(action) %.2f,%.2f", x, y))
    @unknown default:
      log("unknown input \(event)")
    }
  }

  private func emit(_ name: String) {
    log(name)
    onEvent?(name)
  }

  func startMotion() {
    motionOn = true
    motionError = nil
    if connected { detachMotion(); attachMotion() } else { startSession() }
  }

  func stopMotion() {
    motionOn = false
    detachMotion()
  }

  func calibrate(_ g: NodDetector.Gesture) {
    calibrationNote = "Calibrating \(g == .nod ? "nod" : "shake")… keep going for 2 seconds."
    detector.calibrate(g, now: CFAbsoluteTimeGetCurrent())
  }

  private func attachMotion() {
    guard let session, motion == nil else { return }
    let attached: Motion?
    do {
      attached = try session.addMotion(configuration: MotionConfiguration(samplingRate: .hz30))
    } catch {
      motionError = "addMotion: \(error)"
      log("addMotion failed: \(error)")
      return
    }
    guard let m = attached else { motionError = "Motion unavailable on this session"; return }
    motion = m
    m.statePublisher.listen { [weak self] st in
      Task { @MainActor in self?.motionState = st; self?.log("motion \(st)") }
    }.store(in: motionTokens)
    m.errorPublisher.listen { [weak self] e in
      Task { @MainActor in
        self?.motionError = "Motion: \(e.description)"
        self?.log("motion error: \(e.description)")
      }
    }.store(in: motionTokens)
    let samples = m.samples
    motionTask = Task { [weak self] in for await s in samples { self?.handle(s) } }
    rateStart = Date(); rateCount = 0
    m.start()
  }

  private func detachMotion() {
    motionTask?.cancel(); motionTask = nil
    motionTokens.clear()
    motion?.stop()
    if motion != nil { try? session?.removeMotion() }
    motion = nil
  }

  private func handle(_ s: MotionSample) {
    motionSamples += 1
    rateCount += 1
    let el = Date().timeIntervalSince(rateStart)
    if el >= 1 { motionRate = Double(rateCount) / el; rateCount = 0; rateStart = Date() }
    if let a = s.accelerometer { accel = [Double(a.x), Double(a.y), Double(a.z)] }
    guard let g = s.gyroscope else { return }
    let v = [Double(g.x), Double(g.y), Double(g.z)]
    gyro = v
    let t = Double(s.timestampNs) / 1e9
    if let gesture = detector.feed(t: t, gyro: v) {
      if gesture == .nod { nods += 1 } else { shakes += 1 }
      lastGesture = gesture.rawValue
      Task { [weak self] in
        try? await Task.sleep(for: .milliseconds(700))
        self?.lastGesture = nil
      }
      emit(gesture.rawValue)
    }
  }

  // MARK: Speech

  func startSpeech() {
    speechOn = true
    guard let session, session.state == .started else { startSession(); return }
    Task {
      do {
        var st = try await wearables.checkPermissionStatus(.microphone)
        if st != .granted { st = try await wearables.requestPermission(.microphone) }
        guard st == .granted else { log("glasses microphone permission denied"); speechOn = false; return }
      } catch {
        log("microphone permission error: \(error)")
      }
      detachSpeech()
      attachSpeech()
    }
  }

  func stopSpeech() {
    speechOn = false
    detachSpeech()
  }

  private func attachSpeech() {
    guard let session, speech == nil else { return }
    let attached: Speech?
    do { attached = try session.addSpeech() } catch { log("addSpeech failed: \(error)"); return }
    guard let sp = attached else { log("speech unavailable"); return }
    speech = sp
    sp.statePublisher.listen { [weak self] st in
      Task { @MainActor in self?.speechState = "\(st)" }
    }.store(in: speechTokens)
    sp.localePublisher.listen { [weak self] l in
      Task { @MainActor in self?.speechLocale = l }
    }.store(in: speechTokens)
    sp.errorPublisher.listen { [weak self] e in
      Task { @MainActor in self?.log("speech error: \(e.description)") }
    }.store(in: speechTokens)
    sp.transcriptionPublisher.listen { [weak self] r in
      Task { @MainActor in
        guard let self else { return }
        if r.isFinal {
          self.speechPartial = ""
          let t = r.text.trimmingCharacters(in: .whitespacesAndNewlines)
          guard !t.isEmpty else { return }
          self.log("heard: \(t)")
          self.onTranscript?(t)
        } else {
          self.speechPartial = r.text
        }
      }
    }.store(in: speechTokens)
    sp.start()
    // Known issue: text silently stops after about a minute. Restart every 50 s while it's on.
    speechWatchdog?.cancel()
    speechWatchdog = Task { [weak self] in
      while !Task.isCancelled {
        try? await Task.sleep(for: .seconds(50))
        guard let self, self.speechOn, let sp = self.speech else { return }
        sp.stop()
        try? await Task.sleep(for: .milliseconds(600))
        sp.start()
      }
    }
  }

  private func detachSpeech() {
    speechWatchdog?.cancel(); speechWatchdog = nil
    speechTokens.clear()
    speech?.stop()
    if speech != nil { try? session?.removeSpeech() }
    speech = nil
  }

  // MARK: Camera

  /// One still from the glasses. Calls back with JPEG data, or nil when it failed.
  func capturePhoto(_ done: ((Data?) -> Void)? = nil) {
    if let done { photoWaiters.append(done) }
    guard let session, session.state == .started else {
      log("photo: no live session")
      flushPhoto(nil)
      return
    }
    Task {
      guard await ensureCameraPermission() else { flushPhoto(nil); return }
      if let cam = camera, streaming {
        if !cam.stream.capturePhoto(format: .jpeg) { log("capture refused"); flushPhoto(nil) }
      } else {
        pendingCapture = true
        beginStream(on: session)
      }
    }
  }

  /// Live camera preview on the phone (and frames for "look" features).
  func startStream() {
    keepStreaming = true
    guard let session, session.state == .started, camera == nil else { return }
    Task {
      guard await ensureCameraPermission() else { return }
      beginStream(on: session)
    }
  }

  func stopStream() {
    keepStreaming = false
    finishCamera()
  }

  private func ensureCameraPermission() async -> Bool {
    do {
      var st = try await wearables.checkPermissionStatus(.camera)
      if st != .granted { st = try await wearables.requestPermission(.camera) }
      if st != .granted { log("camera permission denied") }
      return st == .granted
    } catch {
      log("camera permission error: \(error)")
      return false
    }
  }

  private func beginStream(on session: DeviceSession) {
    guard camera == nil else { return }
    let cam: Camera?
    do {
      cam = try session.addCamera(config: StreamConfiguration(videoCodec: .raw, resolution: .medium, frameRate: 15))
    } catch {
      log("addCamera failed: \(error)")
      flushPhoto(nil)
      return
    }
    guard let c = cam else { log("camera unavailable"); flushPhoto(nil); return }
    camera = c
    let stream = c.stream
    stream.statePublisher.listen { [weak self] st in
      Task { @MainActor in self?.onStreamState(st) }
    }.store(in: cameraTokens)
    stream.photoDataPublisher.listen { [weak self] p in
      Task { @MainActor in self?.onPhoto(p.data) }
    }.store(in: cameraTokens)
    stream.videoFramePublisher.listen { [weak self] frame in
      let img = frame.makeUIImage()
      Task { @MainActor in if let img { self?.previewFrame = img } }
    }.store(in: cameraTokens)
    stream.errorPublisher.listen { [weak self] e in
      Task { @MainActor in
        self?.log("camera error: \(e.description)")
        self?.flushPhoto(nil)
        self?.finishCamera()
      }
    }.store(in: cameraTokens)
    stream.start()
  }

  private func onStreamState(_ st: StreamState) {
    streaming = st == .streaming
    log("camera \(st)")
    switch st {
    case .streaming:
      guard pendingCapture, let cam = camera else { return }
      pendingCapture = false
      if !cam.stream.capturePhoto(format: .jpeg) { log("capture refused"); flushPhoto(nil); if !keepStreaming { finishCamera() } }
    case .stopped:
      if camera != nil { finishCamera() }
    default:
      break
    }
  }

  private func onPhoto(_ data: Data) {
    photo = UIImage(data: data)
    log("photo \(data.count / 1024) KB")
    flushPhoto(data)
    if !keepStreaming { finishCamera() }
  }

  /// The latest frame of the live stream as JPEG, if streaming.
  func currentFrameJPEG() -> Data? { previewFrame?.jpegData(compressionQuality: 0.7) }

  private func flushPhoto(_ data: Data?) {
    let w = photoWaiters
    photoWaiters.removeAll()
    for done in w { done(data) }
  }

  private func finishCamera() {
    pendingCapture = false
    cameraTokens.clear()
    camera?.stop()
    camera = nil
    streaming = false
    reattachSensors() // a capture stops inputs and motion on Gen 2 (BirdSpotter notes)
  }

  private func teardownCapabilities() {
    attachTask?.cancel(); attachTask = nil
    pendingShortPress?.cancel(); pendingShortPress = nil
    detachInputs()
    detachMotion()
    detachSpeech()
    cameraTokens.clear()
    camera?.stop(); camera = nil
    streaming = false
    inputsState = .inactive
    motionState = .stopped
  }
}
