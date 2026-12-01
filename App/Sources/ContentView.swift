import SwiftUI

struct ContentView: View {
  @EnvironmentObject var glasses: GlassesController
  @EnvironmentObject var call: NoraCall

  var body: some View {
    TabView {
      NoraTab().tabItem { Label("Nora", systemImage: "waveform") }
      LookTab().tabItem { Label("Look", systemImage: "eye") }
      MotionTab().tabItem { Label("Motion", systemImage: "gyroscope") }
      SetupTab().tabItem { Label("Setup", systemImage: "gearshape") }
    }
  }
}

// MARK: Nora

struct NoraTab: View {
  @EnvironmentObject var glasses: GlassesController
  @EnvironmentObject var call: NoraCall
  @EnvironmentObject var router: Router

  var body: some View {
    VStack(spacing: 22) {
      HStack {
        Circle().fill(glasses.connected ? .green : .orange).frame(width: 10, height: 10)
        Text(glasses.connected ? "Glasses connected: \(glasses.deviceName)" : glasses.statusLine)
          .font(.footnote).foregroundStyle(.secondary)
      }
      Spacer()
      Button { call.toggle() } label: {
        ZStack {
          Circle().fill(call.isOn ? Color.red.opacity(0.85) : Color.accentColor)
            .frame(width: 190 + call.level * 60, height: 190 + call.level * 60)
            .animation(.easeOut(duration: 0.12), value: call.level)
          VStack(spacing: 6) {
            Image(systemName: call.isOn ? "phone.down.fill" : "waveform").font(.system(size: 44, weight: .semibold))
            Text(callLabel).font(.headline)
          }.foregroundStyle(.white)
        }
      }.buttonStyle(.plain)
      Text(callHint).font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center).padding(.horizontal)
      if !call.route.isEmpty { Text("Audio: \(call.route)").font(.caption).foregroundStyle(.secondary) }
      Spacer()
      if let b = router.busy { Text(b).font(.headline) }
      if let h = router.lastHeard { Text("You: \(h)").font(.footnote).multilineTextAlignment(.center) }
      if let r = router.lastSaid { Text("Nora: \(r)").font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center) }
      Toggle("Hands-free: say \"Nora, …\"", isOn: Binding(get: { glasses.speechOn }, set: { $0 ? glasses.startSpeech() : glasses.stopSpeech() }))
        .font(.footnote).padding(.horizontal, 40)
      if glasses.speechOn && !glasses.speechPartial.isEmpty {
        Text(glasses.speechPartial).font(.caption).foregroundStyle(.secondary)
      }
      HStack(spacing: 12) {
        Button("Quick question") { router.listen(task: false) }
        Button("Task") { router.listen(task: true) }
      }.buttonStyle(.bordered)
      if let last = glasses.events.first {
        Text("Last from glasses: \(last)").font(.caption.monospaced()).foregroundStyle(.secondary).lineLimit(1)
      }
    }.padding()
  }

  var callLabel: String {
    switch call.status {
    case .idle, .failed: return "Talk to Nora"
    case .connecting: return "Connecting…"
    case .live: return "Live. Tap to hang up"
    }
  }

  var callHint: String {
    if case .failed(let why) = call.status { return why }
    if call.status == .connecting { return "Nora takes about 10 seconds to pick up." }
    if call.isOn { return "Speak normally. Her voice plays on the glasses." }
    return "Or double-tap the glasses' touchpad. Capture button: press = quick question, double = ask about what you see, hold = give Nora a task."
  }
}

// MARK: Look

struct LookTab: View {
  @EnvironmentObject var glasses: GlassesController
  @EnvironmentObject var router: Router

  var body: some View {
    VStack(spacing: 14) {
      ZStack {
        RoundedRectangle(cornerRadius: 16).fill(.quaternary)
        if let f = glasses.previewFrame, glasses.streaming {
          Image(uiImage: f).resizable().scaledToFit()
        } else if let p = glasses.photo {
          Image(uiImage: p).resizable().scaledToFit()
        } else {
          Text("No picture yet").foregroundStyle(.secondary)
        }
      }
      .frame(maxHeight: 420)
      .clipShape(RoundedRectangle(cornerRadius: 16))
      if let b = router.busy { Text(b).font(.headline) }
      if let r = router.lastSaid { Text(r).font(.callout).multilineTextAlignment(.center) }
      HStack(spacing: 10) {
        Button("Ask about this") { router.look(withQuestion: true) }
        Button("Describe") { router.look(withQuestion: false) }
      }.buttonStyle(.borderedProminent)
      HStack(spacing: 10) {
        Button(glasses.streaming ? "Stop live view" : "Live view") { glasses.streaming ? glasses.stopStream() : glasses.startStream() }
        Button("Photo only") { glasses.capturePhoto() }
      }.buttonStyle(.bordered)
      Text("The camera needs the glasses' Wi-Fi link; the first time, Meta AI asks for camera permission.")
        .font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.center)
    }.padding()
  }
}

// MARK: Motion

struct MotionTab: View {
  @EnvironmentObject var glasses: GlassesController

  var body: some View {
    List {
      Section {
        Toggle("Stream head motion", isOn: Binding(get: { glasses.motionOn }, set: { $0 ? glasses.startMotion() : glasses.stopMotion() }))
        if let err = glasses.motionError { Text(err).foregroundStyle(.red).font(.footnote) }
        LabeledContent("Samples", value: "\(glasses.motionSamples)")
        LabeledContent("Rate", value: String(format: "%.0f / s", glasses.motionRate))
      } footer: { Text("If samples stay at 0 while streaming, Gen 2 isn't sending motion data.") }

      Section("Gyroscope (rad/s)") {
        AxisBar(name: "x", value: glasses.gyro[0], scale: 4)
        AxisBar(name: "y", value: glasses.gyro[1], scale: 4)
        AxisBar(name: "z", value: glasses.gyro[2], scale: 4)
      }
      Section("Accelerometer (m/s²)") {
        AxisBar(name: "x", value: glasses.accel[0], scale: 15)
        AxisBar(name: "y", value: glasses.accel[1], scale: 15)
        AxisBar(name: "z", value: glasses.accel[2], scale: 15)
      }
      Section {
        HStack {
          Counter(title: "Nods", n: glasses.nods, hot: glasses.lastGesture == "nod")
          Counter(title: "Shakes", n: glasses.shakes, hot: glasses.lastGesture == "shake")
        }
        Button("Calibrate nod (nod for 2 s)") { glasses.calibrate(.nod) }
        Button("Calibrate shake (shake for 2 s)") { glasses.calibrate(.shake) }
        Text("Nod axis: \(axis(glasses.detector.nodAxis))  ·  Shake axis: \(axis(glasses.detector.shakeAxis))")
          .font(.footnote).foregroundStyle(.secondary)
        Stepper(String(format: "Sensitivity threshold %.1f rad/s", glasses.threshold), value: $glasses.threshold, in: 0.4...4, step: 0.2)
        Stepper("Swings needed: \(glasses.minFlips)", value: $glasses.minFlips, in: 1...4)
        Toggle("Speak \"yes\"/\"no\" on nod/shake", isOn: $glasses.speakGestures)
      } header: { Text("Nod and shake") } footer: {
        Text(glasses.calibrationNote ?? "Calibrate first so it knows which axis is your nod.")
      }
    }
  }

  func axis(_ i: Int) -> String { ["x", "y", "z"][max(0, min(2, i))] }
}

struct AxisBar: View {
  let name: String
  let value: Double
  let scale: Double
  var body: some View {
    HStack {
      Text(name).font(.caption.monospaced()).frame(width: 14)
      GeometryReader { g in
        let w = g.size.width / 2
        let len = min(w, abs(value) / scale * w)
        ZStack(alignment: .leading) {
          Rectangle().fill(.quaternary).frame(height: 8)
          Rectangle().fill(value >= 0 ? Color.blue : Color.orange)
            .frame(width: len, height: 8).offset(x: value >= 0 ? w : w - len)
          Rectangle().fill(.secondary).frame(width: 1, height: 14).offset(x: w)
        }
      }.frame(height: 14)
      Text(String(format: "%+.2f", value)).font(.caption.monospaced()).frame(width: 56, alignment: .trailing)
    }
  }
}

struct Counter: View {
  let title: String
  let n: Int
  let hot: Bool
  var body: some View {
    VStack {
      Text("\(n)").font(.system(size: 40, weight: .bold, design: .rounded))
      Text(title).font(.caption).foregroundStyle(.secondary)
    }
    .frame(maxWidth: .infinity).padding(.vertical, 8)
    .background(hot ? Color.green.opacity(0.25) : Color.clear, in: RoundedRectangle(cornerRadius: 12))
    .animation(.easeOut(duration: 0.3), value: hot)
  }
}

// MARK: Setup

struct SetupTab: View {
  @EnvironmentObject var glasses: GlassesController
  @EnvironmentObject var router: Router
  @EnvironmentObject var voice: Voice
  @State private var tokenField = ""
  @State private var hasToken = Settings.token != nil

  var body: some View {
    List {
      Section("Glasses (Meta AI app)") {
        LabeledContent("Status", value: glasses.statusLine)
        if !glasses.deviceName.isEmpty { LabeledContent("Glasses", value: glasses.deviceName) }
        if !glasses.compatibility.isEmpty { LabeledContent("Compatibility", value: glasses.compatibility) }
        if let b = glasses.battery { LabeledContent("Battery", value: "\(b)%") }
        LabeledContent("Inputs", value: "\(glasses.inputsState)")
        LabeledContent("Motion", value: "\(glasses.motionState)")
        if let e = glasses.errorMessage { Text(e).font(.footnote).foregroundStyle(.red) }
        Button(glasses.registered ? "Re-connect in Meta AI app" : "Connect glasses (opens Meta AI app)") { glasses.register() }
        Button("Start glasses session") { glasses.startSession() }
        Button("Take a test photo") { glasses.capturePhoto() }
        Button("Allow glasses microphone") { glasses.requestMicrophonePermission() }
        Button("Disconnect from Meta AI", role: .destructive) { glasses.unregister() }
        if let img = glasses.photo {
          Image(uiImage: img).resizable().scaledToFit().clipShape(RoundedRectangle(cornerRadius: 10))
        }
      }
      Section {
        LabeledContent("Nora", value: hasToken ? "Connected" : "Not connected")
        LabeledContent("Server", value: Settings.server).font(.footnote)
        TextField("Paste token", text: $tokenField).textInputAutocapitalization(.never).autocorrectionDisabled()
        Button("Save token") { Settings.token = tokenField.trimmingCharacters(in: .whitespacesAndNewlines); tokenField = ""; hasToken = Settings.token != nil }
          .disabled(tokenField.isEmpty)
      } header: { Text("Nora") } footer: { Text("Easiest: scan the QR on your PC with the iPhone camera.") }

      Section {
        LabeledContent("Bridge", value: router.bridgeOnline ? "Online" : "Offline")
        LabeledContent("Address", value: Settings.bridge).font(.footnote)
        Button("Refresh") { router.refresh() }
        ForEach(router.config.actions.sorted(by: { $0.key < $1.key }), id: \.key) { pair in
          LabeledContent(pair.key, value: pair.value).font(.footnote)
        }
      } header: { Text("PC bridge") } footer: { Text("What each gesture does comes from the PC, so it can change without a new build.") }

      Section("Voice in your ear") {
        Picker("Voice", selection: $voice.voiceId) {
          Text("Default (English India)").tag("")
          ForEach(Voice.voices, id: \.identifier) { v in Text("\(v.name) · \(v.language)").tag(v.identifier) }
        }
        Button("Test voice") { voice.say("Hi Vedant, I'm in your glasses now.") }
        LabeledContent("Audio route", value: voice.route).font(.footnote)
      }

      Section("Events from the glasses") {
        if glasses.events.isEmpty { Text("Tap or swipe the touchpad, press the capture button.").foregroundStyle(.secondary) }
        ForEach(Array(glasses.events.prefix(40).enumerated()), id: \.offset) { _, e in
          Text(e).font(.caption.monospaced())
        }
      }
    }
    .onAppear { hasToken = Settings.token != nil }
  }
}
