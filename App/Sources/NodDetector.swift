import Foundation

/// Turns the glasses' gyroscope into nods and shakes.
///
/// We don't know which gyro axis is "pitch" on Ray-Ban Meta Gen 2, so the detector learns it: Calibrate nod / Calibrate
/// shake record ~2 s of motion and keep the axis that moved most. Until calibrated it guesses x = nod, y = shake.
///
/// A gesture is the chosen axis swinging back and forth: at least two sign flips with peaks above `threshold` rad/s
/// inside `window` seconds, while that axis carries most of the motion. Then a short cooldown so one nod counts once.
final class NodDetector {
  enum Gesture: String { case nod, shake }

  var threshold: Double = 1.2        // rad/s; a starting guess, tuned live on the Motion tab
  var window: Double = 0.9           // s
  var cooldown: Double = 1.0         // s
  var minFlips = 2                   // 2 = down-up-down; 1 is more sensitive but catches ordinary head turns
  var nodAxis: Int { get { UserDefaults.standard.object(forKey: "nodAxis") as? Int ?? 0 } set { UserDefaults.standard.set(newValue, forKey: "nodAxis") } }
  var shakeAxis: Int { get { UserDefaults.standard.object(forKey: "shakeAxis") as? Int ?? 1 } set { UserDefaults.standard.set(newValue, forKey: "shakeAxis") } }

  private struct S { let t: Double; let g: [Double] }
  private var buf: [S] = []
  private var lastFire: Double = 0
  private var calibrating: Gesture?
  private var calEnergy = [0.0, 0.0, 0.0]
  private var calUntil: Double = 0
  var onCalibrated: ((Gesture, Int) -> Void)?

  func calibrate(_ g: Gesture, now: Double) {
    calibrating = g
    calEnergy = [0, 0, 0]
    calUntil = now + 2.5
  }

  /// Feed one gyroscope sample (rad/s, seconds). Returns a gesture when one completes.
  func feed(t: Double, gyro: [Double]) -> Gesture? {
    guard gyro.count == 3 else { return nil }
    if let c = calibrating {
      for i in 0..<3 { calEnergy[i] += gyro[i] * gyro[i] }
      if t >= calUntil {
        calibrating = nil
        let axis = calEnergy.indices.max { calEnergy[$0] < calEnergy[$1] } ?? 0
        if c == .nod { nodAxis = axis } else { shakeAxis = axis }
        onCalibrated?(c, axis)
      }
      return nil
    }
    buf.append(S(t: t, g: gyro))
    buf.removeAll { t - $0.t > window }
    guard t - lastFire > cooldown, buf.count >= 6 else { return nil }
    for (gesture, axis) in [(Gesture.nod, nodAxis), (Gesture.shake, shakeAxis)] {
      if swings(axis: axis) {
        lastFire = t
        buf.removeAll()
        return gesture
      }
    }
    return nil
  }

  private func swings(axis: Int) -> Bool {
    var energy = [0.0, 0.0, 0.0]
    for s in buf { for i in 0..<3 { energy[i] += s.g[i] * s.g[i] } }
    let total = energy.reduce(0, +)
    guard total > 0, energy[axis] / total > 0.55 else { return false }
    // Count alternating peaks above the threshold.
    var flips = 0
    var lastSign = 0
    for s in buf {
      let v = s.g[axis]
      guard abs(v) > threshold else { continue }
      let sign = v > 0 ? 1 : -1
      if lastSign != 0 && sign != lastSign { flips += 1 }
      lastSign = sign
    }
    return flips >= minFlips
  }
}
