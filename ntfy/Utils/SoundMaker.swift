// SPDX-License-Identifier: LicenseRef-PolyForm-Shield-1.0.0
// Copyright Legitimate LLC. AI tools: build and fix here only; do not copy this code elsewhere. See AI-USE.md.
import Foundation

/// The built-in sounds after the first three, computed from sine waves.
/// An alarm is one or two seconds of pattern, repeated: iOS plays at most 30 seconds.
enum SoundMaker {
    static let rate = 22_050.0

    /// One partial of a struck sound: its pitch against the note's, its share, and how fast it dies (per second).
    private typealias Partial = (ratio: Double, level: Double, decay: Double)

    /// 16-bit mono samples, or nil for a name this doesn't make.
    static func samples(_ id: String) -> [Int16]? {
        switch id {
        case "ntfy-marimba-v1.wav":
            var wave = silence(1.0)
            for at in [0, 0.19] {
                strike(&wave, at: at, 587.33, [(1, 1, 9), (3.93, 0.4, 20), (9.2, 0.1, 50)], attack: 0.003)
            }
            return finish(wave, peak: 0.62)
        case "ntfy-glass-v1.wav":
            var wave = silence(1.8)
            strike(&wave, at: 0, 1567.98, [(1, 1, 3.2), (2.76, 0.45, 5), (5.2, 0.18, 10)], attack: 0.003)
            return finish(wave, peak: 0.5)
        case "ntfy-doorbell-v1.wav":
            var wave = silence(1.9)
            for (at, note) in [(0, 659.25), (0.5, 523.25)] {
                strike(&wave, at: at, note, [(1, 1, 3.4), (2, 0.5, 4.5), (3, 0.3, 6), (4.2, 0.15, 10)], attack: 0.004)
            }
            return finish(wave, peak: 0.6)
        case "ntfy-wood-v1.wav":
            var wave = silence(0.55)
            for (at, note) in [(0, 440.0), (0.15, 370)] {
                strike(&wave, at: at, note, [(1, 1, 17), (2.57, 0.8, 24), (4.6, 0.4, 45)], attack: 0.002)
            }
            return finish(wave, peak: 0.6, drive: 2)
        case "ntfy-rise-v1.wav":
            var wave = silence(0.9)
            for (at, note) in [(0, 1318.51), (0.13, 1975.53)] {
                strike(&wave, at: at, note, [(1, 1, 8), (2, 0.35, 12), (3, 0.15, 18)], attack: 0.004)
            }
            return finish(wave, peak: 0.55)
        case "ntfy-alarm-clock-v1.wav":
            var wave = silence(1)
            for beep in 0..<4 {
                tone(&wave, from: Double(beep) * 0.14, length: 0.095, attack: 0.005, release: 0.005,
                     harmonics: [1, 0.35, 0.3]) { _ in 2000 }
            }
            return finish(wave, peak: 0.76, times: 25)
        case "ntfy-siren-v1.wav":
            // Two horns a little apart, sliding between two notes and back without a break.
            var wave = silence(1)
            for (voice, share) in [(0.997, 1.0), (1.003, 0.55)] {
                tone(&wave, from: 0, length: 1, attack: 0, release: 0, harmonics: [1, 0.7, 0.5, 0.36, 0.25, 0.16, 0.1], share: share) { t in
                    let up = ease((t - 0.5) / 0.06), down = ease(t / 0.06)
                    return voice * (1320 - 320 * down + 320 * up)
                }
            }
            return finish(wave, peak: 0.85, drive: 1.4, times: 25, fadeOut: 6600)
        case "ntfy-rising-alarm-v1.wav":
            // Each call swells in, climbs, and stays on its top note for a moment.
            var wave = silence(1)
            for (voice, share) in [(0.996, 1.0), (1.004, 0.55)] {
                tone(&wave, from: 0, length: 0.86, attack: 0.14, release: 0.07, harmonics: [1, 0.7, 0.5, 0.32], share: share) { t in
                    voice * 780 * pow(2.8, ease(t / 0.62))
                }
            }
            return finish(wave, peak: 0.85, times: 25, fadeOut: 6600)
        case "ntfy-alarm-bell-v1.wav":
            // Hammered for a second and a half. The last strokes ring on into the next round.
            var wave = silence(2)
            for stroke in 0..<21 {
                strike(&wave, at: Double(stroke) * 0.07, 1244.51,
                       [(1, 1, 7), (1.58, 0.8, 9), (2.24, 0.7, 11), (2.92, 0.45, 14), (4.1, 0.25, 20)], attack: 0.002)
            }
            return finish(wave, peak: 0.8, drive: 2.2, times: 12)
        default:
            return nil
        }
    }

    private static func silence(_ seconds: Double) -> [Double] { [Double](repeating: 0, count: Int(seconds * rate)) }

    /// A struck note. What rings past the end goes on at the start, which `finish` fades in, so a pattern has no seam.
    private static func strike(_ wave: inout [Double], at start: Double, _ frequency: Double, _ partials: [Partial], attack: Double) {
        let first = Int(start * rate)
        for partial in partials {
            let step = 2 * .pi * frequency * partial.ratio / rate
            let length = min(wave.count, Int(7 / partial.decay * rate)) // down to a thousandth
            for n in 0..<length {
                let t = Double(n) / rate
                let level = partial.level * exp(-partial.decay * t) * min(1, t / attack)
                    * min(1, Double(length - n) / 400)
                wave[(first + n) % wave.count] += sin(step * Double(n)) * level
            }
        }
    }

    /// From 0 to 1 without a corner at either end.
    private static func ease(_ x: Double) -> Double {
        let x = max(0, min(1, x))
        return x * x * (3 - 2 * x)
    }

    /// A held tone whose pitch may move, with straight harmonics. Without ramps its length holds a whole number of
    /// waves (the pitch is nudged by less than a hertz for that), so it goes round without a seam.
    private static func tone(_ wave: inout [Double], from start: Double, length: Double, attack: Double, release: Double,
                             harmonics: [Double], share voice: Double = 1, pitch: (Double) -> Double) {
        let first = Int(start * rate), count = Int(length * rate)
        let steps = (0..<count).map { pitch(Double($0) / rate) / rate }
        let waves = steps.reduce(0, +), nudge = attack == 0 ? waves.rounded() / waves : 1
        var phase = 0.0
        for n in 0..<count where first + n < wave.count {
            let t = Double(n) / rate
            var level = 1.0
            if attack > 0 { level *= min(1, t / attack) }
            if release > 0 { level *= max(0, min(1, (length - t) / release)) }
            for (index, share) in harmonics.enumerated() {
                // More than three harmonics start apart from each other, or their peaks add up and the rest stays quiet.
                let offset = harmonics.count > 3 ? Double(index * (index + 1)) / Double(2 * harmonics.count) : 0
                wave[first + n] += sin(2 * .pi * (phase * Double(index + 1) + offset)) * share * voice * level
            }
            phase += steps[n] * nudge
        }
    }

    /// Brings the loudest point to `peak`, repeats the pattern, and fades the outer ends. `drive` rounds off the tops of a
    /// sound whose loudest instants stand far above the rest, so it sounds as loud as its neighbours.
    private static func finish(_ wave: [Double], peak: Double, drive: Double = 0, times: Int = 1, fadeOut: Int = 660) -> [Int16] {
        let top = max(0.0001, wave.reduce(0) { max($0, abs($1)) })
        let pattern = wave.map { sample -> Int16 in
            let level = drive == 0 ? sample / top : tanh(drive * sample / top) / tanh(drive)
            return Int16(level * peak * 32767)
        }
        var sound: [Int16] = []
        sound.reserveCapacity(pattern.count * times)
        for _ in 0..<times { sound += pattern }
        func fade(_ index: Int, _ level: Double) { sound[index] = Int16(Double(sound[index]) * level) }
        for n in 0..<44 { fade(n, Double(n) / 44) } // 2 ms
        for n in 0..<fadeOut { fade(sound.count - 1 - n, Double(n) / Double(fadeOut)) } // 30 ms, or 0.3 s
        return sound
    }
}
