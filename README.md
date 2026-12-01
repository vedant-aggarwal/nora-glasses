# Nora Glasses

iPhone app that puts Nora on Ray-Ban Meta glasses through Meta's Wearables Device Access Toolkit (DAT 1.1).

- `App/Sources`: SwiftUI app. GlassesController (DAT session, touchpad and capture button, head motion, camera,
  glasses speech), NoraCall + NoraRelay (live voice call over the Agentic OS relay), Voice (speech out, short voice
  commands in), Router (what each gesture does, from the PC bridge's config), NodDetector (nods and shakes from the gyro).
- `bridge/`: the PC side. `glasses_bridge.py` on 127.0.0.1:8105, public through the Cloudflare tunnel.
- `project.yml`: XcodeGen spec. CI generates the Xcode project on a GitHub macOS runner.
- Ship: `.\scripts\push-ios.ps1 -Watch` (pushes to `release`, which builds and uploads to TestFlight).
- Connect the phone: `python tools/connect-qr.py`, then scan `state/connect-qr.png` with the iPhone camera.
