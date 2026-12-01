import SwiftUI
import MWDATCore

@main
struct NoraGlassesApp: App {
  @StateObject private var glasses: GlassesController
  @StateObject private var call: NoraCall
  @StateObject private var voice: Voice
  @StateObject private var router: Router
  @Environment(\.scenePhase) private var phase

  init() {
    // Must run once, before anything touches Wearables.shared.
    do { try Wearables.configure() } catch { NSLog("[Glasses] Wearables.configure failed: \(error)") }
    let g = GlassesController()
    let c = NoraCall()
    let v = Voice()
    _glasses = StateObject(wrappedValue: g)
    _call = StateObject(wrappedValue: c)
    _voice = StateObject(wrappedValue: v)
    _router = StateObject(wrappedValue: Router(glasses: g, call: c, voice: v))
  }

  var body: some Scene {
    WindowGroup {
      ContentView()
        .environmentObject(glasses)
        .environmentObject(call)
        .environmentObject(voice)
        .environmentObject(router)
        .onOpenURL { url in
          if Settings.handle(url) {
            router.refresh()
            voice.say("Connected to Nora.")
          } else {
            glasses.handleOpenURL(url) // Meta AI's callback after registration and permission prompts
          }
        }
        .onAppear {
          router.refresh()
          router.startInbox()
        }
        .onChange(of: phase) { _, p in
          if p == .active { router.refresh(); router.startInbox() }
        }
    }
  }
}
