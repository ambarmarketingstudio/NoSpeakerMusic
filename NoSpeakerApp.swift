import Accelerate
import AppKit
import AVFoundation
import CoreAudio
import Foundation
import SwiftUI
import UniformTypeIdentifiers

// MARK: - MultitouchSupport (Private Haptic Motor API)

final class HapticMotor: @unchecked Sendable {
    typealias CreateListFn = @convention(c) () -> Unmanaged<CFArray>?
    typealias GetIDFn = @convention(c) (UnsafeMutableRawPointer, UnsafeMutablePointer<UInt64>) -> Int32
    typealias IsBuiltInFn = @convention(c) (UnsafeMutableRawPointer) -> Bool
    typealias ActuatorCreateFn = @convention(c) (UInt64) -> Unmanaged<AnyObject>?
    typealias ActuatorOpenFn = @convention(c) (CFTypeRef) -> Int32
    typealias ActuatorCloseFn = @convention(c) (CFTypeRef) -> Int32
    typealias ActuationCreateFn = @convention(c) (CFDictionary, UInt32) -> UnsafeMutableRawPointer?
    typealias ActuationPlayFn = @convention(c) (UnsafeMutableRawPointer, UnsafeMutableRawPointer, UInt32, Float, UInt32) -> Int32

    private var createList: CreateListFn?
    private var getID: GetIDFn?
    private var isBuiltIn: IsBuiltInFn?
    private var actuatorCreate: ActuatorCreateFn?
    private var actuatorOpen: ActuatorOpenFn?
    private var actuatorClose: ActuatorCloseFn?
    private var actuationCreate: ActuationCreateFn?
    private var actuationPlay: ActuationPlayFn?

    private var deviceList: CFArray?
    private var motor: CFTypeRef?
    private var motorPointer: UnsafeMutableRawPointer?
    private(set) var isOpen = false
    private(set) var builtIn = true

    init() {
        let path = "/System/Library/PrivateFrameworks/MultitouchSupport.framework/MultitouchSupport"
        guard let handle = dlopen(path, RTLD_NOW) else { return }
        func sym<T>(_ name: String, _: T.Type) -> T? {
            guard let p = dlsym(handle, name) else { return nil }
            return unsafeBitCast(p, to: T.self)
        }
        createList = sym("MTDeviceCreateList", CreateListFn.self)
        getID = sym("MTDeviceGetDeviceID", GetIDFn.self)
        isBuiltIn = sym("MTDeviceIsBuiltIn", IsBuiltInFn.self)
        actuatorCreate = sym("MTActuatorCreateFromDeviceID", ActuatorCreateFn.self)
        actuatorOpen = sym("MTActuatorOpen", ActuatorOpenFn.self)
        actuatorClose = sym("MTActuatorClose", ActuatorCloseFn.self)
        actuationCreate = sym("MTActuationCreateFromDictionary", ActuationCreateFn.self)
        actuationPlay = sym("MTActuationActuate", ActuationPlayFn.self)
    }

    func open(preferExternal: Bool) -> String? {
        close()
        guard let createList, let getID, let actuatorCreate, let actuatorOpen,
              actuationCreate != nil, actuationPlay != nil else {
            return "Esta versión de macOS no tiene las funciones de trackpad necesarias."
        }
        guard let list = createList()?.takeRetainedValue(), CFArrayGetCount(list) > 0 else {
            return "No se encontró ningún trackpad Force Touch conectado."
        }
        deviceList = list
        var ids: [(id: UInt64, builtIn: Bool)] = []
        for i in 0..<CFArrayGetCount(list) {
            guard let raw = CFArrayGetValueAtIndex(list, i) else { continue }
            let dev = UnsafeMutableRawPointer(mutating: raw)
            var id: UInt64 = 0
            if getID(dev, &id) == 0 { ids.append((id, isBuiltIn?(dev) ?? false)) }
        }
        if preferExternal {
            for d in ids where !d.builtIn {
                if let ref = actuatorCreate(d.id)?.takeRetainedValue(), actuatorOpen(ref) == 0 {
                    motor = ref
                    motorPointer = Unmanaged.passUnretained(ref as AnyObject).toOpaque()
                    builtIn = false
                    isOpen = true
                    return nil
                }
            }
            return "No se encontró un Magic Trackpad externo conectado."
        }
        for d in ids.sorted(by: { $0.builtIn && !$1.builtIn }) {
            if let ref = actuatorCreate(d.id)?.takeRetainedValue(), actuatorOpen(ref) == 0 {
                motor = ref
                motorPointer = Unmanaged.passUnretained(ref as AnyObject).toOpaque()
                builtIn = d.builtIn
                isOpen = true
                return nil
            }
        }
        return "No se pudo abrir el motor háptico del trackpad."
    }

    func close() {
        if let motor { _ = actuatorClose?(motor) }
        motor = nil
        motorPointer = nil
        isOpen = false
    }

    func play(_ tones: [(hz: Double, amp: Double)], ms: Double, level: Float) {
        guard let motorPointer, let actuationCreate, let actuationPlay, !tones.isEmpty else { return }
        let sum = max(tones.reduce(0) { $0 + $1.amp }, 0.0001)
        let shape: [String: Any] = [
            "BaseWaveform": ["Type": "Gaussian", "Amplitude": 0.0, "DurationMS": ms],
            "Tones": tones.map {
                ["Type": "Sine", "Amplitude": $0.amp / sum, "DurationMS": ms, "DelayMS": 0.0, "FrequencykHz": $0.hz / 1000.0]
            },
        ]
        guard let act = actuationCreate(shape as CFDictionary, 0) else { return }
        _ = actuationPlay(act, motorPointer, 0, min(1, max(0, level)), 0)
        Unmanaged<AnyObject>.fromOpaque(act).release()
    }
}

// MARK: - Audio Ring Buffer & DSP Settings

final class RingBuffer: @unchecked Sendable {
    private var buf: [Float]
    private var writeIdx = 0
    private var filled = 0
    private let lock: UnsafeMutablePointer<os_unfair_lock>

    init(capacity: Int = 32768) {
        buf = [Float](repeating: 0, count: capacity)
        lock = .allocate(capacity: 1)
        lock.initialize(to: os_unfair_lock())
    }

    deinit {
        lock.deinitialize(count: 1)
        lock.deallocate()
    }

    func push(_ samples: UnsafePointer<Float>, count: Int) {
        guard count > 0 else { return }
        os_unfair_lock_lock(lock)
        let cap = buf.count
        for i in 0..<count {
            buf[writeIdx] = samples[i]
            writeIdx = (writeIdx + 1) % cap
        }
        filled = min(cap, filled + count)
        os_unfair_lock_unlock(lock)
    }

    func pushBuffers(_ list: UnsafePointer<AudioBufferList>, frameCount: Int) {
        let abl = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: list))
        guard let first = abl.first, let data = first.mData else { return }
        let ch = Int(first.mNumberChannels)
        os_unfair_lock_lock(lock)
        let cap = buf.count
        if abl.count == 1 {
            let ptr = data.assumingMemoryBound(to: Float.self)
            let channels = max(1, ch)
            for i in 0..<frameCount {
                var sum: Float = 0
                let base = i * channels
                for c in 0..<channels { sum += ptr[base + c] }
                buf[writeIdx] = sum / Float(channels)
                writeIdx = (writeIdx + 1) % cap
            }
        } else {
            let nBuf = abl.count
            for i in 0..<frameCount {
                var sum: Float = 0
                for b in 0..<nBuf {
                    if let bd = abl[b].mData {
                        sum += bd.assumingMemoryBound(to: Float.self)[i]
                    }
                }
                buf[writeIdx] = sum / Float(nBuf)
                writeIdx = (writeIdx + 1) % cap
            }
        }
        filled = min(cap, filled + frameCount)
        os_unfair_lock_unlock(lock)
    }

    func latest(_ out: inout [Float]) -> Bool {
        let n = out.count
        os_unfair_lock_lock(lock)
        guard filled >= n else {
            os_unfair_lock_unlock(lock)
            return false
        }
        let cap = buf.count
        var idx = (writeIdx - n + cap) % cap
        for i in 0..<n {
            out[i] = buf[idx]
            idx = (idx + 1) % cap
        }
        os_unfair_lock_unlock(lock)
        return true
    }
}

enum MusicMode: String, CaseIterable, Identifiable, Codable {
    case epicenter, bass, highs, both, full
    var id: String { rawValue }
    var title: String {
        switch self {
        case .epicenter: return "Epicenter"
        case .bass: return "Bajos"
        case .highs: return "Agudos"
        case .both: return "Ambos"
        case .full: return "Full"
        }
    }
    var subtitle: String {
        switch self {
        case .epicenter: return "Restaurador de sub-graves tipo auto (Sweep / Wide / Restore)"
        case .bass: return "Sub-grave y bombo directo"
        case .highs: return "Brillo y platillos"
        case .both: return "Bajos + Agudos"
        case .full: return "Espectro completo"
        }
    }
}

struct AudioPreset: Identifiable, Codable, Equatable {
    var id: String
    var name: String
    var icon: String
    var isBuiltIn: Bool
    var mode: MusicMode
    var gain: Double
    var detectLowHz: Double
    var detectHighHz: Double
    var outLowHz: Double
    var outHighHz: Double
    var gate: Double
    var epiSweepHz: Double
    var epiWideHz: Double
    var epiRestore: Double
    var epiLogoBoost: Double

    static let builtIn: [AudioPreset] = [
        AudioPreset(
            id: "banda", name: "Banda / Corridos", icon: "guitars.fill", isBuiltIn: true,
            mode: .epicenter, gain: 0.75, detectLowHz: 35, detectHighHz: 110,
            outLowHz: 98, outHighHz: 130, gate: 0.16,
            epiSweepHz: 115, epiWideHz: 70, epiRestore: 0.85, epiLogoBoost: 1.1
        ),
        AudioPreset(
            id: "edm", name: "Electrónica / EDM", icon: "bolt.fill", isBuiltIn: true,
            mode: .bass, gain: 0.80, detectLowHz: 35, detectHighHz: 105,
            outLowHz: 98, outHighHz: 125, gate: 0.14,
            epiSweepHz: 100, epiWideHz: 60, epiRestore: 0.80, epiLogoBoost: 1.2
        ),
        AudioPreset(
            id: "hiphop", name: "Hip-Hop / Urbano", icon: "flame.fill", isBuiltIn: true,
            mode: .epicenter, gain: 0.85, detectLowHz: 30, detectHighHz: 100,
            outLowHz: 96, outHighHz: 125, gate: 0.15,
            epiSweepHz: 95, epiWideHz: 60, epiRestore: 0.90, epiLogoBoost: 1.3
        ),
        AudioPreset(
            id: "rock", name: "Rock / Metal", icon: "music.quarternote.3", isBuiltIn: true,
            mode: .epicenter, gain: 0.70, detectLowHz: 40, detectHighHz: 120,
            outLowHz: 102, outHighHz: 140, gate: 0.17,
            epiSweepHz: 125, epiWideHz: 80, epiRestore: 0.75, epiLogoBoost: 1.2
        ),
        AudioPreset(
            id: "movies", name: "Películas / Cine", icon: "film.fill", isBuiltIn: true,
            mode: .epicenter, gain: 0.85, detectLowHz: 30, detectHighHz: 95,
            outLowHz: 95, outHighHz: 128, gate: 0.22,
            epiSweepHz: 85, epiWideHz: 65, epiRestore: 0.95, epiLogoBoost: 1.4
        ),
        AudioPreset(
            id: "night", name: "Suave / Nocturno", icon: "moon.stars.fill", isBuiltIn: true,
            mode: .bass, gain: 0.35, detectLowHz: 35, detectHighHz: 95,
            outLowHz: 98, outHighHz: 120, gate: 0.20,
            epiSweepHz: 105, epiWideHz: 55, epiRestore: 0.60, epiLogoBoost: 0.8
        ),
    ]
}

struct LiveDSPParams {
    var mode: MusicMode = .epicenter
    var gain: Float = 0.70
    var detectLowHz: Double = 35.0
    var detectHighHz: Double = 110.0
    var outLowHz: Double = 98.0
    var outHighHz: Double = 130.0
    var gate: Double = 0.16
    // Epicenter Para-Bass controls
    var epiSweepHz: Double = 115.0   // Center frequency for harmonic detection (70–180 Hz)
    var epiWideHz: Double = 70.0     // Bandwidth around Sweep (30–140 Hz)
    var epiRestore: Double = 0.80    // Sub-harmonic restoration intensity (0.1–1.0)
    var epiLogoBoost: Double = 1.0   // Sub-punch boost (0.5–1.5)
    var autoEQ: Bool = false
    var syncSystemVolume: Bool = false
    var stopped: Bool = false
}

final class SharedParams: @unchecked Sendable {
    private var params = LiveDSPParams()
    private let lock: UnsafeMutablePointer<os_unfair_lock>

    init() {
        lock = .allocate(capacity: 1)
        lock.initialize(to: os_unfair_lock())
    }

    deinit {
        lock.deinitialize(count: 1)
        lock.deallocate()
    }

    func update(_ body: (inout LiveDSPParams) -> Void) {
        os_unfair_lock_lock(lock)
        body(&params)
        os_unfair_lock_unlock(lock)
    }

    func snapshot() -> LiveDSPParams {
        os_unfair_lock_lock(lock)
        let copy = params
        os_unfair_lock_unlock(lock)
        return copy
    }
}

final class MusicAnalyzer {
    let fftSize = 2048
    let sampleRate: Double
    private let fftSetup: FFTSetup
    private let log2n: vDSP_Length
    private var window: [Float]
    private var windowed: [Float]
    private var realp: [Float]
    private var imagp: [Float]
    private var mags: [Float]
    private var agcPeak: Double = 0.04
    private var bassAvg: Double = 0.0
    private var kickEnv: Double = 0.0
    private var autoSubAvg: Double = 0.0
    private var autoHarmAvg: Double = 0.0
    private var autoSweep: Double = 115.0
    private var autoWide: Double = 70.0
    private var autoRestore: Double = 0.80

    init(sampleRate: Double) {
        self.sampleRate = sampleRate
        self.log2n = vDSP_Length(log2(Double(fftSize)))
        self.fftSetup = vDSP_create_fftsetup(log2n, FFTRadix(kFFTRadix2))!
        self.window = [Float](repeating: 0, count: fftSize)
        vDSP_hann_window(&self.window, vDSP_Length(fftSize), Int32(vDSP_HANN_NORM))
        self.windowed = [Float](repeating: 0, count: fftSize)
        let half = fftSize / 2
        self.realp = [Float](repeating: 0, count: half)
        self.imagp = [Float](repeating: 0, count: half)
        self.mags = [Float](repeating: 0, count: half)
    }

    deinit {
        vDSP_destroy_fftsetup(fftSetup)
    }

    func analyse(_ samples: [Float], params p: LiveDSPParams) -> (tones: [(hz: Double, amp: Double)], level: Float, bass: Double) {
        var rmsSq: Float = 0
        vDSP_measqv(samples, 1, &rmsSq, vDSP_Length(fftSize))
        let rms = Double(sqrt(rmsSq))
        guard rms > 0.0015 else {
            agcPeak = max(0.04, agcPeak * 0.995)
            kickEnv *= 0.7
            return ([], 0, 0)
        }

        agcPeak = max(rms, max(0.04, agcPeak * 0.992))
        let baseLevel = min(1.0, max(0.05, pow(rms / agcPeak, 0.6)))

        vDSP_vmul(samples, 1, window, 1, &windowed, 1, vDSP_Length(fftSize))
        let half = fftSize / 2
        realp.withUnsafeMutableBufferPointer { rBuf in
            imagp.withUnsafeMutableBufferPointer { iBuf in
                var split = DSPSplitComplex(realp: rBuf.baseAddress!, imagp: iBuf.baseAddress!)
                windowed.withUnsafeBufferPointer { wBuf in
                    wBuf.baseAddress!.withMemoryRebound(to: DSPComplex.self, capacity: half) { cPtr in
                        vDSP_ctoz(cPtr, 2, &split, 1, vDSP_Length(half))
                    }
                }
                vDSP_fft_zrip(fftSetup, &split, 1, log2n, FFTDirection(FFT_FORWARD))
                vDSP_zvmags(&split, 1, &mags, 1, vDSP_Length(half))
            }
        }

        let binHz = sampleRate / Double(fftSize)
        for k in 0..<half { mags[k] = sqrt(mags[k]) }

        let bLo = max(1, Int(p.detectLowHz / binHz))
        var effDetectHigh = p.detectHighHz
        var effOutHigh = p.outHighHz
        if p.autoEQ && p.mode != .epicenter {
            let subLo = max(1, Int(35.0 / binHz)), subHi = min(half - 2, Int(85.0 / binHz))
            let hrmLo = max(subHi + 1, Int(85.0 / binHz)), hrmHi = min(half - 2, Int(165.0 / binHz))
            var subS = 0.0, hrmS = 0.0
            for k in subLo...subHi { let m = Double(mags[k]); subS += m * m }
            for k in hrmLo...hrmHi { let m = Double(mags[k]); hrmS += m * m }
            autoSubAvg = autoSubAvg * 0.96 + sqrt(subS / Double(max(1, subHi - subLo + 1))) * 0.04
            autoHarmAvg = autoHarmAvg * 0.96 + sqrt(hrmS / Double(max(1, hrmHi - hrmLo + 1))) * 0.04
            let ratio = autoHarmAvg / max(autoSubAvg, 0.2)
            effDetectHigh = ratio > 1.25 ? 130.0 : (ratio < 0.8 ? 95.0 : 110.0)
            effOutHigh = ratio > 1.25 ? 140.0 : (ratio < 0.8 ? 122.0 : 130.0)
        }
        let bHi = min(half - 2, max(bLo + 1, Int(effDetectHigh / binHz)))
        var bassSum = 0.0
        var bestBassBin = bLo
        var bestBassMag: Float = 0
        for k in bLo...bHi {
            let m = Double(mags[k])
            bassSum += m * m
            if mags[k] > bestBassMag { bestBassMag = mags[k]; bestBassBin = k }
        }
        let bassEnergy = sqrt(bassSum / Double(max(1, bHi - bLo + 1)))
        bassAvg = bassAvg * 0.88 + bassEnergy * 0.12
        if bassEnergy > bassAvg * 1.35 && bassEnergy > 0.45 {
            kickEnv = 1.0
        } else {
            kickEnv *= 0.72
        }

        var bassHz = Double(bestBassBin) * binHz
        if bassHz < 65 { bassHz *= 2 }
        let loOut = min(p.outLowHz, effOutHigh)
        let hiOut = max(p.outLowHz, effOutHigh)
        bassHz = min(hiOut, max(loOut, bassHz))
        let normBass = min(1.0, bassEnergy / max(bassAvg * 1.8, 1.0))

        let hLo = max(2, Int(2400.0 / binHz))
        let hHi = min(half - 2, Int(3950.0 / binHz))
        var highCandidates: [(hz: Double, mag: Double)] = []
        if hLo < hHi {
            for k in hLo...hHi where mags[k] > mags[k - 1] && mags[k] >= mags[k + 1] {
                highCandidates.append((Double(k) * binHz, Double(mags[k])))
            }
            highCandidates.sort { $0.mag > $1.mag }
        }

        var tones: [(hz: Double, amp: Double)] = []
        var modeLevel = baseLevel

        switch p.mode {
        case .epicenter:
            // Optional Auto-EQ: slowly tracks sub-bass vs upper-bass ratio to adapt Sweep, Wide, and Restore
            var effSweep = p.epiSweepHz
            var effWide = p.epiWideHz
            var effRestore = p.epiRestore
            if p.autoEQ {
                let subLo = max(1, Int(35.0 / binHz)), subHi = min(half - 2, Int(80.0 / binHz))
                let hrmLo = max(subHi + 1, Int(80.0 / binHz)), hrmHi = min(half - 2, Int(170.0 / binHz))
                var subS = 0.0, hrmS = 0.0, wSum = 0.0, wFreq = 0.0
                for k in subLo...subHi { let m = Double(mags[k]); subS += m * m }
                for k in hrmLo...hrmHi {
                    let m = Double(mags[k])
                    hrmS += m * m
                    wSum += m
                    wFreq += m * (Double(k) * binHz)
                }
                let subE = sqrt(subS / Double(max(1, subHi - subLo + 1)))
                let hrmE = sqrt(hrmS / Double(max(1, hrmHi - hrmLo + 1)))
                autoSubAvg = autoSubAvg * 0.96 + subE * 0.04
                autoHarmAvg = autoHarmAvg * 0.96 + hrmE * 0.04
                if wSum > 1e-4 {
                    let centroid = min(160, max(80, wFreq / wSum))
                    autoSweep = autoSweep * 0.94 + centroid * 0.06
                }
                let ratio = autoHarmAvg / max(autoSubAvg, 0.2)
                let targetRestore = ratio > 1.3 ? 0.92 : (ratio < 0.8 ? 0.60 : 0.78)
                let targetWide = ratio > 1.3 ? 85.0 : (ratio < 0.8 ? 55.0 : 70.0)
                autoRestore = autoRestore * 0.95 + targetRestore * 0.05
                autoWide = autoWide * 0.95 + targetWide * 0.05
                effSweep = autoSweep
                effWide = autoWide
                effRestore = autoRestore
            }

            // Car-audio Epicenter: scan upper bass harmonics around Sweep ± Wide/2, synthesize 1-octave-down sub-bass
            let eLo = max(2, Int(max(45.0, effSweep - effWide * 0.5) / binHz))
            let eHi = min(half - 2, max(eLo + 1, Int(min(260.0, effSweep + effWide * 0.5) / binHz)))
            var harmSum = 0.0
            var bestHarmBin = eLo
            var bestHarmMag: Float = 0
            for k in eLo...eHi {
                let m = Double(mags[k])
                harmSum += m * m
                if mags[k] > bestHarmMag { bestHarmMag = mags[k]; bestHarmBin = k }
            }
            let harmEnergy = sqrt(harmSum / Double(max(1, eHi - eLo + 1)))
            let harmNorm = min(1.0, harmEnergy / max(bassAvg * 1.6, 1.0))
            let harmHz = Double(bestHarmBin) * binHz
            // Sub-harmonic synthesis (1 octave down, clamped to trackpad's deep sub-punch band)
            let synthSubHz = min(hiOut, max(loOut, harmHz * 0.5 < loOut ? harmHz : harmHz * 0.5))
            let restoredDrive = min(1.0, max(normBass * 0.65, harmNorm * effRestore) * p.epiLogoBoost)
            let totalDrive = max(kickEnv * 0.9, restoredDrive)
            guard totalDrive > p.gate else { return ([], 0, restoredDrive) }
            tones.append((synthSubHz, 1.0))
            modeLevel = min(1.0, baseLevel * (0.4 + 0.6 * totalDrive))

        case .bass:
            let bassDrive = max(kickEnv, normBass * 0.7)
            guard bassDrive > p.gate else { return ([], 0, normBass) }
            tones.append((bassHz, 1.0))
            modeLevel = min(1.0, baseLevel * (0.45 + 0.55 * bassDrive))

        case .highs:
            guard let topH = highCandidates.first, topH.mag > 0.4 else { return ([], 0, normBass) }
            tones.append((topH.hz, 1.0))
            if let secondH = highCandidates.dropFirst().first(where: { abs($0.hz - topH.hz) > 180 }),
               secondH.mag > topH.mag * 0.45 {
                tones.append((secondH.hz, secondH.mag / topH.mag))
            }
            modeLevel = min(1.0, baseLevel * 0.75)

        case .both:
            let bassDrive = max(kickEnv, normBass * 0.7)
            let highWeight = p.autoEQ ? (autoSubAvg > autoHarmAvg * 1.1 ? 0.45 : 0.30) : 0.35
            if bassDrive > p.gate {
                tones.append((bassHz, 0.7 + 0.3 * kickEnv))
            }
            if let topH = highCandidates.first, topH.mag > (p.autoEQ ? 0.35 : 0.5) {
                tones.append((topH.hz, highWeight))
            }
            guard !tones.isEmpty else { return ([], 0, normBass) }
            modeLevel = min(1.0, baseLevel * (0.45 + 0.55 * max(bassDrive, 0.3)))

        case .full:
            let mLo = max(2, Int(180.0 / binHz))
            let mHi = min(half - 2, Int(2400.0 / binHz))
            var candidates: [(hz: Double, score: Double)] = []
            for k in mLo...mHi where mags[k] > mags[k - 1] && mags[k] >= mags[k + 1] {
                let prev = Double(mags[k - 1]), curr = Double(mags[k]), next = Double(mags[k + 1])
                let denom = prev - 2 * curr + next
                let delta = abs(denom) > 1e-9 ? 0.5 * (prev - next) / denom : 0
                let freq = (Double(k) + max(-0.5, min(0.5, delta))) * binHz
                let weight = (freq >= 500 && freq <= 2000) ? 1.25 : 1.0
                candidates.append((freq, curr * weight))
            }
            candidates.sort { $0.score > $1.score }
            var pickedMids: [(hz: Double, score: Double)] = []
            for c in candidates where pickedMids.allSatisfy({ abs($0.hz - c.hz) >= max(70, c.hz * 0.12) }) {
                pickedMids.append(c)
                if pickedMids.count == 2 { break }
            }
            let topMid = pickedMids.first?.score ?? 1.0
            for pMid in pickedMids {
                tones.append((pMid.hz, max(0.15, pMid.score / max(topMid, 1e-6))))
            }
            if kickEnv > 0.15 || Double(bestBassMag) > topMid * 0.45 {
                tones.append((bassHz, 0.45 + 0.55 * kickEnv))
            }
            if let topH = highCandidates.first, topH.mag > topMid * 0.22 {
                tones.append((topH.hz, min(0.5, topH.mag / max(topMid, 1e-6))))
            }
            if tones.isEmpty { tones.append((bassHz, 1.0)) }
        }

        return (tones, Float(modeLevel) * p.gain, normBass)
    }
}

// MARK: - App ViewModel

enum AudioSourceKind: String, CaseIterable, Identifiable {
    case speakers, file
    var id: String { rawValue }
    var title: String {
        switch self {
        case .speakers: return "Bocinas en vivo"
        case .file: return "Archivo de música"
        }
    }
}

enum AdjustableControl: String, CaseIterable {
    case sweep, wide, restore, gain, punch, gate
    var title: String {
        switch self {
        case .sweep: return "SWEEP"
        case .wide: return "WIDE"
        case .restore: return "RESTORE"
        case .gain: return "Fuerza"
        case .punch: return "Punch"
        case .gate: return "Umbral"
        }
    }
}

@MainActor
final class HapticEngineModel: ObservableObject {
    @Published var isRunning = false
    @Published var sourceKind: AudioSourceKind = .speakers
    @Published var selectedFileURL: URL?
    @Published var mode: MusicMode = .epicenter { didSet { syncParams() } }
    @Published var gain: Double = 0.70 { didSet { syncParams() } }
    @Published var detectLowHz: Double = 35 { didSet { syncParams() } }
    @Published var detectHighHz: Double = 110 { didSet { syncParams() } }
    @Published var outLowHz: Double = 98 { didSet { syncParams() } }
    @Published var outHighHz: Double = 130 { didSet { syncParams() } }
    @Published var gate: Double = 0.16 { didSet { syncParams() } }
    @Published var epiSweepHz: Double = 115 { didSet { syncParams() } }
    @Published var epiWideHz: Double = 70 { didSet { syncParams() } }
    @Published var epiRestore: Double = 0.80 { didSet { syncParams() } }
    @Published var epiLogoBoost: Double = 1.0 { didSet { syncParams() } }
    @Published var autoEQ: Bool = false { didSet { syncParams() } }
    @Published var syncSystemVolume: Bool = false { didSet { syncParams() } }
    @Published var preferExternal: Bool = false

    @Published var statusMessage = "Listo para sincronizar"
    @Published var errorMessage: String?
    @Published var liveHzText = "—"
    @Published var liveBass: Double = 0
    @Published var liveLevel: Double = 0
    @Published var liveHistory: [Double] = Array(repeating: 0, count: 28)

    @Published var customPresets: [AudioPreset] = []
    @Published var selectedPresetID: String = "banda"
    @Published var baseline: AudioPreset = AudioPreset.builtIn[0]
    @Published var selectedControl: AdjustableControl = .gain
    var isTextInputActive = false

    private let customPresetsKey = "com.a90.nospeaker.customPresets.v1"
    private let motor = HapticMotor()
    private let sharedParams = SharedParams()
    private var workerThread: Thread?
    private var shouldStop = false
    private var stopCleanup: (() -> Void)?
    private var keyMonitor: Any?

    private var ticksPerSecond: Double = 0

    init() {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        ticksPerSecond = 1e9 * Double(info.denom) / Double(info.numer)
        loadCustomPresets()
        applyPreset(AudioPreset.builtIn[0])
        setupKeyboardShortcuts()
    }

    private func setupKeyboardShortcuts() {
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, !self.isTextInputActive else { return event }
            let chars = event.charactersIgnoringModifiers ?? ""
            switch event.keyCode {
            case 126: // Up arrow
                self.adjustSelected(sign: 1); return nil
            case 125: // Down arrow
                self.adjustSelected(sign: -1); return nil
            case 123: // Left arrow
                self.cycleControl(step: -1); return nil
            case 124: // Right arrow
                self.cycleControl(step: 1); return nil
            case 49:  // Space
                self.toggle(); return nil
            default: break
            }
            if chars == "+" || chars == "=" {
                self.adjustSelected(sign: 1); return nil
            } else if chars == "-" || chars == "_" {
                self.adjustSelected(sign: -1); return nil
            } else if chars.lowercased() == "r" {
                self.resetSelected(); return nil
            }
            return event
        }
    }

    private var availableControls: [AdjustableControl] {
        mode == .epicenter
            ? [.sweep, .wide, .restore, .gain, .punch, .gate]
            : [.gain, .gate]
    }

    func cycleControl(step: Int) {
        let list = availableControls
        guard !list.isEmpty else { return }
        let idx = list.firstIndex(of: selectedControl) ?? 0
        let next = (idx + step + list.count) % list.count
        selectedControl = list[next]
    }

    func adjustSelected(sign: Double) {
        switch selectedControl {
        case .gain:
            gain = min(1.0, max(0.05, gain + sign * 0.05))
        case .sweep:
            epiSweepHz = min(180, max(70, epiSweepHz + sign * 5))
        case .wide:
            epiWideHz = min(140, max(30, epiWideHz + sign * 5))
        case .restore:
            epiRestore = min(1.0, max(0.1, epiRestore + sign * 0.05))
        case .punch:
            epiLogoBoost = min(1.5, max(0.5, epiLogoBoost + sign * 0.1))
        case .gate:
            gate = min(0.40, max(0.05, gate + sign * 0.02))
        }
    }

    func resetSelected() {
        switch selectedControl {
        case .gain: gain = baseline.gain
        case .sweep: epiSweepHz = baseline.epiSweepHz
        case .wide: epiWideHz = baseline.epiWideHz
        case .restore: epiRestore = baseline.epiRestore
        case .punch: epiLogoBoost = baseline.epiLogoBoost
        case .gate: gate = baseline.gate
        }
    }

    var allPresets: [AudioPreset] {
        AudioPreset.builtIn + customPresets
    }

    var isModifiedFromPreset: Bool {
        abs(gain - baseline.gain) > 0.01 ||
        abs(epiSweepHz - baseline.epiSweepHz) > 0.5 ||
        abs(epiWideHz - baseline.epiWideHz) > 0.5 ||
        abs(epiRestore - baseline.epiRestore) > 0.01 ||
        abs(epiLogoBoost - baseline.epiLogoBoost) > 0.02 ||
        abs(detectLowHz - baseline.detectLowHz) > 0.5 ||
        abs(detectHighHz - baseline.detectHighHz) > 0.5 ||
        abs(outLowHz - baseline.outLowHz) > 0.5 ||
        abs(outHighHz - baseline.outHighHz) > 0.5 ||
        abs(gate - baseline.gate) > 0.005 ||
        mode != baseline.mode
    }

    func applyPreset(_ p: AudioPreset) {
        selectedPresetID = p.id
        baseline = p
        mode = p.mode
        gain = p.gain
        detectLowHz = p.detectLowHz
        detectHighHz = p.detectHighHz
        outLowHz = p.outLowHz
        outHighHz = p.outHighHz
        gate = p.gate
        epiSweepHz = p.epiSweepHz
        epiWideHz = p.epiWideHz
        epiRestore = p.epiRestore
        epiLogoBoost = p.epiLogoBoost
        syncParams()
    }

    func saveCustomPreset(name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let preset = AudioPreset(
            id: "custom-\(UUID().uuidString)",
            name: trimmed,
            icon: "slider.horizontal.3",
            isBuiltIn: false,
            mode: mode,
            gain: gain,
            detectLowHz: detectLowHz,
            detectHighHz: detectHighHz,
            outLowHz: outLowHz,
            outHighHz: outHighHz,
            gate: gate,
            epiSweepHz: epiSweepHz,
            epiWideHz: epiWideHz,
            epiRestore: epiRestore,
            epiLogoBoost: epiLogoBoost
        )
        customPresets.append(preset)
        persistCustomPresets()
        selectedPresetID = preset.id
        baseline = preset
    }

    func deleteCustomPreset(id: String) {
        customPresets.removeAll { $0.id == id }
        persistCustomPresets()
        if selectedPresetID == id {
            applyPreset(AudioPreset.builtIn[0])
        }
    }

    private func loadCustomPresets() {
        guard let data = UserDefaults.standard.data(forKey: customPresetsKey),
              let decoded = try? JSONDecoder().decode([AudioPreset].self, from: data) else { return }
        customPresets = decoded
    }

    private func persistCustomPresets() {
        if let data = try? JSONEncoder().encode(customPresets) {
            UserDefaults.standard.set(data, forKey: customPresetsKey)
        }
    }

    func syncParams() {
        let m = mode
        let g = Float(gain)
        let dLo = detectLowHz
        let dHi = detectHighHz
        let oLo = outLowHz
        let oHi = outHighHz
        let gt = gate
        let sw = epiSweepHz
        let wd = epiWideHz
        let rs = epiRestore
        let lb = epiLogoBoost
        let ae = autoEQ
        let sv = syncSystemVolume
        sharedParams.update {
            $0.mode = m
            $0.gain = g
            $0.detectLowHz = dLo
            $0.detectHighHz = dHi
            $0.outLowHz = oLo
            $0.outHighHz = oHi
            $0.gate = gt
            $0.epiSweepHz = sw
            $0.epiWideHz = wd
            $0.epiRestore = rs
            $0.epiLogoBoost = lb
            $0.autoEQ = ae
            $0.syncSystemVolume = sv
        }
    }

    func resetDefaults() {
        applyPreset(baseline)
    }

    func pickFile() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.audio, .mp3, .wav, .aiff, .mpeg4Audio]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        if panel.runModal() == .OK, let url = panel.url {
            selectedFileURL = url
            sourceKind = .file
            if isRunning {
                stop()
                start()
            }
        }
    }

    func toggle() {
        if isRunning { stop() } else { start() }
    }

    func start() {
        guard !isRunning else { return }
        errorMessage = nil

        if let err = motor.open(preferExternal: preferExternal) {
            errorMessage = err
            return
        }

        sharedParams.update { $0.stopped = false }
        if sourceKind == .file {
            guard let url = selectedFileURL else {
                motor.close()
                errorMessage = "Elige un archivo de música primero."
                return
            }
            startFilePlayback(url: url)
        } else {
            if #available(macOS 14.2, *) {
                startLiveSpeakers()
            } else {
                motor.close()
                errorMessage = "Escuchar bocinas en vivo requiere macOS 14.2 o superior."
            }
        }
    }

    func stop() {
        sharedParams.update { $0.stopped = true }
        stopCleanup?()
        stopCleanup = nil
        motor.close()
        isRunning = false
        liveHzText = "—"
        liveBass = 0
        liveLevel = 0
        liveHistory = Array(repeating: 0, count: 28)
        statusMessage = "Detenido"
    }

    private func startFilePlayback(url: URL) {
        let file: AVAudioFile
        do {
            file = try AVAudioFile(forReading: url)
        } catch {
            motor.close()
            errorMessage = "No se pudo leer el archivo: \(url.lastPathComponent)"
            return
        }

        let engine = AVAudioEngine()
        let player = AVAudioPlayerNode()
        engine.attach(player)
        engine.connect(player, to: engine.mainMixerNode, format: file.processingFormat)

        let mixerFormat = engine.mainMixerNode.outputFormat(forBus: 0)
        let ring = RingBuffer(capacity: Int(mixerFormat.sampleRate * 2))

        engine.mainMixerNode.installTap(onBus: 0, bufferSize: 1024, format: mixerFormat) { buf, _ in
            guard let chData = buf.floatChannelData else { return }
            let frames = Int(buf.frameLength)
            let chCount = Int(buf.format.channelCount)
            if chCount == 1 {
                ring.push(chData[0], count: frames)
            } else {
                var mono = [Float](repeating: 0, count: frames)
                for c in 0..<chCount {
                    let p = chData[c]
                    for i in 0..<frames { mono[i] += p[i] }
                }
                let inv = 1.0 / Float(chCount)
                for i in 0..<frames { mono[i] *= inv }
                mono.withUnsafeBufferPointer { ring.push($0.baseAddress!, count: frames) }
            }
        }

        do {
            try engine.start()
        } catch {
            motor.close()
            errorMessage = "Error iniciando bocinas: \(error.localizedDescription)"
            return
        }

        player.scheduleFile(file, at: nil) { [weak self] in
            DispatchQueue.main.async { self?.stop() }
        }
        player.play()

        isRunning = true
        statusMessage = "Reproduciendo: \(url.lastPathComponent)"

        stopCleanup = {
            player.stop()
            engine.mainMixerNode.removeTap(onBus: 0)
            engine.stop()
        }

        launchHapticThread(ring: ring, sampleRate: mixerFormat.sampleRate)
    }

    @available(macOS 14.2, *)
    private func startLiveSpeakers() {
        var outDevice = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &outDevice) == noErr,
              outDevice != kAudioObjectUnknown else {
            motor.close()
            errorMessage = "No se encontró salida de audio (bocinas)."
            return
        }

        var uidRef: Unmanaged<CFString>?
        size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceUID,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectGetPropertyData(outDevice, &addr, 0, nil, &size, &uidRef) == noErr,
              let outputUID = uidRef?.takeRetainedValue() as String? else {
            motor.close()
            errorMessage = "No se pudo leer el dispositivo de salida."
            return
        }

        let tapDesc = CATapDescription(stereoGlobalTapButExcludeProcesses: [])
        tapDesc.name = "nospeaker-music-tap"
        tapDesc.muteBehavior = .unmuted

        var tapID: AudioObjectID = kAudioObjectUnknown
        let tapErr = AudioHardwareCreateProcessTap(tapDesc, &tapID)
        guard tapErr == noErr, tapID != kAudioObjectUnknown else {
            motor.close()
            errorMessage = "Permiso requerido: Ajustes del Sistema > Privacidad y seguridad > Grabación de audio del sistema (error \(tapErr))."
            return
        }

        let aggDesc: [String: Any] = [
            kAudioAggregateDeviceNameKey: "nospeaker-music-agg",
            kAudioAggregateDeviceUIDKey: UUID().uuidString,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceMainSubDeviceKey: outputUID,
            kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: outputUID]],
            kAudioAggregateDeviceTapListKey: [[
                kAudioSubTapUIDKey: tapDesc.uuid.uuidString,
                kAudioSubTapDriftCompensationKey: true,
            ]],
            kAudioAggregateDeviceTapAutoStartKey: true,
        ]
        var aggID: AudioObjectID = kAudioObjectUnknown
        let aggErr = AudioHardwareCreateAggregateDevice(aggDesc as CFDictionary, &aggID)
        guard aggErr == noErr, aggID != kAudioObjectUnknown else {
            AudioHardwareDestroyProcessTap(tapID)
            motor.close()
            errorMessage = "No se pudo crear el tap de audio (error \(aggErr))."
            return
        }

        var streamFmt = AudioStreamBasicDescription()
        size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamFormat,
            mScope: kAudioObjectPropertyScopeInput,
            mElement: kAudioObjectPropertyElementMain
        )
        _ = AudioObjectGetPropertyData(aggID, &addr, 0, nil, &size, &streamFmt)
        let sr = streamFmt.mSampleRate > 0 ? streamFmt.mSampleRate : 48000.0

        let ring = RingBuffer(capacity: Int(sr * 2))
        var procID: AudioDeviceIOProcID?
        let ioErr = AudioDeviceCreateIOProcIDWithBlock(&procID, aggID, nil) { _, inInputData, _, _, _ in
            let abl = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: inInputData))
            guard let first = abl.first, first.mDataByteSize > 0 else { return }
            let frames = Int(first.mDataByteSize) / max(1, Int(MemoryLayout<Float>.size) * max(1, Int(first.mNumberChannels)))
            if frames > 0 { ring.pushBuffers(inInputData, frameCount: frames) }
        }
        guard ioErr == noErr, let procID else {
            AudioHardwareDestroyAggregateDevice(aggID)
            AudioHardwareDestroyProcessTap(tapID)
            motor.close()
            errorMessage = "No se pudo iniciar el listener (error \(ioErr))."
            return
        }

        guard AudioDeviceStart(aggID, procID) == noErr else {
            AudioDeviceDestroyIOProcID(aggID, procID)
            AudioHardwareDestroyAggregateDevice(aggID)
            AudioHardwareDestroyProcessTap(tapID)
            motor.close()
            errorMessage = "No se pudo iniciar la captura de audio."
            return
        }

        isRunning = true
        statusMessage = "Escuchando bocinas en vivo (\(motor.builtIn ? "Trackpad integrado" : "Magic Trackpad"))"

        stopCleanup = {
            AudioDeviceStop(aggID, procID)
            AudioDeviceDestroyIOProcID(aggID, procID)
            AudioHardwareDestroyAggregateDevice(aggID)
            AudioHardwareDestroyProcessTap(tapID)
        }

        launchHapticThread(ring: ring, sampleRate: sr)
    }

    private nonisolated static func systemOutputVolume() -> Float {
        var device = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &device) == noErr,
              device != kAudioObjectUnknown else { return 1.0 }

        var muted: UInt32 = 0
        size = 4
        addr = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyMute, mScope: kAudioObjectPropertyScopeOutput, mElement: kAudioObjectPropertyElementMain)
        if AudioObjectHasProperty(device, &addr),
           AudioObjectGetPropertyData(device, &addr, 0, nil, &size, &muted) == noErr,
           muted != 0 {
            return 0.0
        }

        for element in [kAudioObjectPropertyElementMain, 1] {
            var vol: Float32 = 1.0
            size = 4
            addr = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyVolumeScalar, mScope: kAudioObjectPropertyScopeOutput, mElement: element)
            if AudioObjectHasProperty(device, &addr),
               AudioObjectGetPropertyData(device, &addr, 0, nil, &size, &vol) == noErr {
                return min(1.0, max(0.0, Float(vol)))
            }
        }
        return 1.0
    }

    private func launchHapticThread(ring: RingBuffer, sampleRate: Double) {
        let motorRef = self.motor
        let paramsRef = self.sharedParams
        let tps = self.ticksPerSecond
        let thread = Thread { [weak self] in
            pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0)
            let analyzer = MusicAnalyzer(sampleRate: sampleRate)
            var samples = [Float](repeating: 0, count: analyzer.fftSize)
            let hopSec = 0.020
            let start = mach_absolute_time()
            var t = 0.0
            var lastUI = 0.0
            var lastVolCheck = -1.0
            var sysVol: Float = 1.0

            while true {
                let p = paramsRef.snapshot()
                if p.stopped { break }
                if p.syncSystemVolume && t - lastVolCheck >= 0.15 {
                    lastVolCheck = t
                    sysVol = HapticEngineModel.systemOutputVolume()
                }
                let volScale: Float = p.syncSystemVolume ? sysVol : 1.0
                if ring.latest(&samples) {
                    let res = analyzer.analyse(samples, params: p)
                    let outLevel = res.level * volScale
                    if !res.tones.isEmpty && outLevel > 0.005 {
                        motorRef.play(res.tones, ms: hopSec * 1000, level: outLevel)
                    }
                    if t - lastUI >= 0.06 {
                        lastUI = t
                        let hzText = res.tones.isEmpty ? "Silencio" : res.tones.prefix(2).map { "\(Int($0.hz.rounded())) Hz" }.joined(separator: " · ")
                        let bassVal = res.bass
                        let lvlVal = Double(outLevel)
                        DispatchQueue.main.async {
                            guard let self else { return }
                            self.liveHzText = hzText
                            self.liveBass = bassVal
                            self.liveLevel = lvlVal
                            self.liveHistory.removeFirst()
                            self.liveHistory.append(max(bassVal, lvlVal * 0.8))
                        }
                    }
                }
                t += hopSec
                let target = start + UInt64(t * tps)
                let cur = mach_absolute_time()
                if cur < target {
                    let ns = UInt64(Double(target - cur) * 1e9 / tps)
                    if ns > 200_000 { usleep(UInt32((ns - 200_000) / 1000)) }
                    while mach_absolute_time() < target {}
                }
            }
        }
        thread.start()
        self.workerThread = thread
    }
}

// MARK: - Pro Audio Theme & Hardware Controls

private enum ProTheme {
    static let bgTop = Color(red: 0.095, green: 0.095, blue: 0.11)
    static let bgBottom = Color(red: 0.065, green: 0.065, blue: 0.075)
    static let cardBg = Color.white.opacity(0.045)
    static let cardBorder = Color.white.opacity(0.09)
    static let accent = Color(red: 1.0, green: 0.478, blue: 0.0) // #FF7A00
    static let coral = Color(red: 1.0, green: 0.27, blue: 0.23)  // subtle coral stop
}

struct ContentView: View {
    @ObservedObject var model: HapticEngineModel
    @State private var showAdvanced = false
    @State private var showSavePreset = false
    @State private var newPresetName = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            // 1. Compact Header + Source Switcher + Play/Stop
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text("NoSpeaker")
                            .font(.system(size: 17, weight: .bold, design: .rounded))
                            .foregroundStyle(.white)
                        Text("PRO")
                            .font(.system(size: 9, weight: .heavy, design: .monospaced))
                            .padding(.horizontal, 5)
                            .padding(.vertical, 2)
                            .background(ProTheme.accent.opacity(0.22), in: RoundedRectangle(cornerRadius: 4))
                            .foregroundStyle(ProTheme.accent)
                    }
                    Text(model.statusMessage)
                        .font(.system(size: 11))
                        .foregroundStyle(.white.opacity(0.55))
                        .lineLimit(1)
                        .truncationMode(.tail)
                }

                Spacer()

                // Compact Source Toggle in Header
                HStack(spacing: 2) {
                    ForEach(AudioSourceKind.allCases) { kind in
                        Button {
                            model.sourceKind = kind
                            if model.isRunning { model.stop() }
                        } label: {
                            Image(systemName: kind == .speakers ? "hifispeaker.fill" : "music.note")
                                .font(.system(size: 11, weight: .semibold))
                                .padding(.horizontal, 8)
                                .padding(.vertical, 5)
                                .background(
                                    model.sourceKind == kind ? Color.white.opacity(0.14) : Color.clear,
                                    in: RoundedRectangle(cornerRadius: 6)
                                )
                                .foregroundStyle(model.sourceKind == kind ? .white : .white.opacity(0.45))
                        }
                        .buttonStyle(.plain)
                        .help(kind.title)
                    }
                }
                .padding(3)
                .background(Color.black.opacity(0.35), in: RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(ProTheme.cardBorder, lineWidth: 1))

                Button(action: { model.toggle() }) {
                    Label(model.isRunning ? "Detener" : "Iniciar", systemImage: model.isRunning ? "stop.fill" : "play.fill")
                        .font(.system(size: 12, weight: .semibold))
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                }
                .buttonStyle(.plain)
                .background(model.isRunning ? ProTheme.coral : ProTheme.accent, in: RoundedRectangle(cornerRadius: 8))
                .foregroundStyle(.black.opacity(0.9))
            }

            if model.sourceKind == .file {
                HStack(spacing: 8) {
                    Image(systemName: "waveform")
                        .font(.caption)
                        .foregroundStyle(ProTheme.accent)
                    Text(model.selectedFileURL?.lastPathComponent ?? "Ningún archivo seleccionado")
                        .font(.system(size: 11))
                        .foregroundStyle(.white.opacity(0.75))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer()
                    Button("Elegir audio...") { model.pickFile() }
                        .font(.system(size: 11, weight: .medium))
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .background(ProTheme.cardBg, in: RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(ProTheme.cardBorder, lineWidth: 1))
            }

            if let err = model.errorMessage {
                Text(err)
                    .font(.caption)
                    .foregroundStyle(ProTheme.coral)
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(ProTheme.coral.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
                    .overlay(RoundedRectangle(cornerRadius: 8).stroke(ProTheme.coral.opacity(0.3), lineWidth: 1))
            }

            // 2. Hardware Display: Epicenter Badge + Waveform + Segmented LED VU Meters
            VStack(spacing: 10) {
                HStack(alignment: .center) {
                    HStack(spacing: 6) {
                        let lit = model.isRunning && model.liveBass > 0.15
                        Circle()
                            .fill(lit ? ProTheme.accent : Color.white.opacity(0.15))
                            .frame(width: 8, height: 8)
                            .shadow(color: lit ? ProTheme.accent : .clear, radius: 6)
                        Text(model.mode == .epicenter ? "EPICENTER PARA-BASS" : model.mode.title.uppercased())
                            .font(.system(size: 10, weight: .heavy, design: .monospaced))
                            .tracking(1.1)
                            .foregroundStyle(lit ? ProTheme.accent : .white.opacity(0.55))
                        if model.autoEQ {
                            Text("AUTO-EQ")
                                .font(.system(size: 8.5, weight: .heavy, design: .monospaced))
                                .padding(.horizontal, 5)
                                .padding(.vertical, 2)
                                .background(ProTheme.accent.opacity(0.22), in: RoundedRectangle(cornerRadius: 4))
                                .foregroundStyle(ProTheme.accent)
                        }
                    }
                    Spacer()
                    Text(model.liveHzText)
                        .font(.system(size: 12, weight: .bold, design: .monospaced))
                        .monospacedDigit()
                        .foregroundStyle(.white.opacity(0.9))
                }

                WaveformStrip(samples: model.liveHistory, active: model.isRunning)
                    .frame(height: 26)

                VStack(spacing: 6) {
                    SegmentedVUMeter(
                        label: model.mode == .epicenter ? "PARA-BASS" : "BAJOS",
                        value: model.liveBass,
                        accent: ProTheme.accent
                    )
                    SegmentedVUMeter(
                        label: "MOTOR OUT",
                        value: model.liveLevel,
                        accent: ProTheme.coral
                    )
                }
            }
            .padding(12)
            .background(Color.black.opacity(0.45), in: RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).stroke(ProTheme.cardBorder, lineWidth: 1))

            // 3. Presets Bar (Music & Movies + Custom)
            HStack(spacing: 8) {
                Menu {
                    Section("Preestablecidos") {
                        ForEach(AudioPreset.builtIn) { p in
                            Button {
                                model.applyPreset(p)
                            } label: {
                                Label(p.name, systemImage: p.icon)
                            }
                        }
                    }
                    if !model.customPresets.isEmpty {
                        Section("Personalizados") {
                            ForEach(model.customPresets) { p in
                                Button {
                                    model.applyPreset(p)
                                } label: {
                                    Label(p.name, systemImage: p.icon)
                                }
                            }
                        }
                    }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: model.baseline.icon)
                            .font(.system(size: 11))
                            .foregroundStyle(ProTheme.accent)
                        Text(model.baseline.name + (model.isModifiedFromPreset ? " *" : ""))
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(.white.opacity(0.9))
                        Spacer()
                        Image(systemName: "chevron.up.chevron.down")
                            .font(.system(size: 9))
                            .foregroundStyle(.white.opacity(0.45))
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(ProTheme.cardBg, in: RoundedRectangle(cornerRadius: 7))
                    .overlay(RoundedRectangle(cornerRadius: 7).stroke(ProTheme.cardBorder, lineWidth: 1))
                }
                .menuStyle(.borderlessButton)

                Button {
                    newPresetName = ""
                    showSavePreset = true
                } label: {
                    Label("Guardar", systemImage: "plus")
                        .font(.system(size: 11, weight: .medium))
                        .padding(.horizontal, 9)
                        .padding(.vertical, 6)
                        .background(ProTheme.cardBg, in: RoundedRectangle(cornerRadius: 7))
                        .overlay(RoundedRectangle(cornerRadius: 7).stroke(ProTheme.cardBorder, lineWidth: 1))
                        .foregroundStyle(.white.opacity(0.8))
                }
                .buttonStyle(.plain)
                .popover(isPresented: $showSavePreset, arrowEdge: .bottom) {
                    VStack(alignment: .leading, spacing: 10) {
                        Text("Guardar preset personalizado")
                            .font(.caption.bold())
                        TextField("Ej. Corridos tumbados, Cine...", text: $newPresetName)
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 210)
                            .onSubmit {
                                model.saveCustomPreset(name: newPresetName)
                                showSavePreset = false
                            }
                        HStack {
                            Spacer()
                            Button("Cancelar") { showSavePreset = false }
                                .controlSize(.small)
                            Button("Guardar") {
                                model.saveCustomPreset(name: newPresetName)
                                showSavePreset = false
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(ProTheme.accent)
                            .controlSize(.small)
                            .disabled(newPresetName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        }
                    }
                    .padding(12)
                }
                .onChange(of: showSavePreset) { open in
                    model.isTextInputActive = open
                }

                if !model.baseline.isBuiltIn {
                    Button {
                        model.deleteCustomPreset(id: model.baseline.id)
                    } label: {
                        Image(systemName: "trash")
                            .font(.system(size: 11))
                            .padding(6)
                            .background(ProTheme.coral.opacity(0.14), in: RoundedRectangle(cornerRadius: 7))
                            .foregroundStyle(ProTheme.coral)
                    }
                    .buttonStyle(.plain)
                    .help("Eliminar preset personalizado")
                }

                Button {
                    model.autoEQ.toggle()
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "wand.and.stars")
                            .font(.system(size: 10, weight: .semibold))
                        Text("Auto-EQ")
                            .font(.system(size: 11, weight: .semibold))
                    }
                    .padding(.horizontal, 9)
                    .padding(.vertical, 6)
                    .background(
                        model.autoEQ ? ProTheme.accent : ProTheme.cardBg,
                        in: RoundedRectangle(cornerRadius: 7)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 7)
                            .stroke(model.autoEQ ? ProTheme.accent : ProTheme.cardBorder, lineWidth: 1)
                    )
                    .foregroundStyle(model.autoEQ ? .black : .white.opacity(0.75))
                }
                .buttonStyle(.plain)
                .help("Ecualiza automáticamente según lo que esté sonando")
            }

            // 4. Symmetric Mode Selector (no redundant label)
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 4) {
                    ForEach(MusicMode.allCases) { m in
                        Button {
                            model.mode = m
                        } label: {
                            Text(m.title)
                                .font(.system(size: 11, weight: model.mode == m ? .semibold : .medium))
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 6)
                                .background(
                                    model.mode == m ? ProTheme.accent : Color.white.opacity(0.05),
                                    in: RoundedRectangle(cornerRadius: 7)
                                )
                                .foregroundStyle(model.mode == m ? .black : .white.opacity(0.75))
                        }
                        .buttonStyle(.plain)
                    }
                }
                Text(model.mode.subtitle)
                    .font(.system(size: 10))
                    .foregroundStyle(.white.opacity(0.45))
                    .frame(maxWidth: .infinity, alignment: .center)
            }

            // 5. Hardware Rotary Knobs (Epicenter) + Minimal Fuerza Slider
            VStack(spacing: 12) {
                if model.mode == .epicenter {
                    HStack(spacing: 16) {
                        RotaryKnob(
                            title: "SWEEP",
                            value: $model.epiSweepHz,
                            range: 70...180,
                            defaultValue: model.baseline.epiSweepHz,
                            valueText: "\(Int(model.epiSweepHz)) Hz",
                            isSelected: model.selectedControl == .sweep,
                            onSelect: { model.selectedControl = .sweep }
                        )
                        RotaryKnob(
                            title: "WIDE",
                            value: $model.epiWideHz,
                            range: 30...140,
                            defaultValue: model.baseline.epiWideHz,
                            valueText: "\(Int(model.epiWideHz)) Hz",
                            isSelected: model.selectedControl == .wide,
                            onSelect: { model.selectedControl = .wide }
                        )
                        RotaryKnob(
                            title: "RESTORE",
                            value: $model.epiRestore,
                            range: 0.1...1.0,
                            defaultValue: model.baseline.epiRestore,
                            valueText: "\(Int((model.epiRestore * 100).rounded()))%",
                            isSelected: model.selectedControl == .restore,
                            onSelect: { model.selectedControl = .restore }
                        )
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 4)
                    .opacity(model.autoEQ ? 0.55 : 1.0)
                }

                MinimalSliderRow(
                    title: "Fuerza",
                    valueText: "\(Int((model.gain * 100).rounded()))%",
                    value: $model.gain,
                    defaultValue: model.baseline.gain,
                    range: 0.05...1.0,
                    isSelected: model.selectedControl == .gain,
                    onSelect: { model.selectedControl = .gain }
                )

                if model.mode == .epicenter || model.mode == .bass || model.mode == .both {
                    DisclosureGroup(isExpanded: $showAdvanced) {
                        VStack(spacing: 9) {
                            if model.mode == .epicenter {
                                MinimalSliderRow(title: "Punch", valueText: String(format: "%.1fx", model.epiLogoBoost), value: $model.epiLogoBoost, defaultValue: model.baseline.epiLogoBoost, range: 0.5...1.5, isSelected: model.selectedControl == .punch, onSelect: { model.selectedControl = .punch })
                            } else {
                                MinimalSliderRow(title: "Detección mín", valueText: "\(Int(model.detectLowHz)) Hz", value: $model.detectLowHz, defaultValue: model.baseline.detectLowHz, range: 25...80)
                                MinimalSliderRow(title: "Detección máx", valueText: "\(Int(model.detectHighHz)) Hz", value: $model.detectHighHz, defaultValue: model.baseline.detectHighHz, range: 70...180)
                            }
                            MinimalSliderRow(title: "Salida mín", valueText: "\(Int(model.outLowHz)) Hz", value: $model.outLowHz, defaultValue: model.baseline.outLowHz, range: 90...120)
                            MinimalSliderRow(title: "Salida máx", valueText: "\(Int(model.outHighHz)) Hz", value: $model.outHighHz, defaultValue: model.baseline.outHighHz, range: 110...200)
                            MinimalSliderRow(title: "Umbral (gate)", valueText: String(format: "%.2f", model.gate), value: $model.gate, defaultValue: model.baseline.gate, range: 0.05...0.40, isSelected: model.selectedControl == .gate, onSelect: { model.selectedControl = .gate })
                        }
                        .padding(.top, 8)
                    } label: {
                        Text("Ajustes avanzados")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(.white.opacity(0.6))
                    }
                }
            }
            .padding(12)
            .background(ProTheme.cardBg, in: RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).stroke(ProTheme.cardBorder, lineWidth: 1))

            // 5. Polished Footer
            HStack(spacing: 6) {
                Button {
                    model.preferExternal.toggle()
                    if model.isRunning {
                        model.stop()
                        model.start()
                    }
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "rectangle.and.hand.point.up.left.filled")
                            .font(.system(size: 10))
                            .foregroundStyle(model.preferExternal ? ProTheme.accent : .white.opacity(0.45))
                        Text("Trackpad ext.")
                            .font(.system(size: 10.5))
                            .foregroundStyle(model.preferExternal ? .white : .white.opacity(0.55))
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .background(
                        model.preferExternal ? ProTheme.accent.opacity(0.16) : Color.white.opacity(0.04),
                        in: RoundedRectangle(cornerRadius: 7)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 7)
                            .stroke(model.preferExternal ? ProTheme.accent.opacity(0.6) : ProTheme.cardBorder, lineWidth: 1)
                    )
                }
                .buttonStyle(.plain)
                .help("Usar Magic Trackpad externo")

                Button {
                    model.syncSystemVolume.toggle()
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "speaker.wave.2.fill")
                            .font(.system(size: 10))
                            .foregroundStyle(model.syncSystemVolume ? ProTheme.accent : .white.opacity(0.45))
                        Text("Volumen Mac")
                            .font(.system(size: 10.5))
                            .foregroundStyle(model.syncSystemVolume ? .white : .white.opacity(0.55))
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .background(
                        model.syncSystemVolume ? ProTheme.accent.opacity(0.16) : Color.white.opacity(0.04),
                        in: RoundedRectangle(cornerRadius: 7)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 7)
                            .stroke(model.syncSystemVolume ? ProTheme.accent.opacity(0.6) : ProTheme.cardBorder, lineWidth: 1)
                    )
                }
                .buttonStyle(.plain)
                .help("Sincronizar la intensidad con el volumen del Mac")

                Spacer()

                Button {
                    model.resetDefaults()
                } label: {
                    Label("Restaurar", systemImage: "arrow.counterclockwise")
                        .font(.system(size: 11))
                        .foregroundStyle(.white.opacity(0.55))
                }
                .buttonStyle(.plain)

                Button {
                    model.stop()
                    NSApplication.shared.terminate(nil)
                } label: {
                    Image(systemName: "power")
                        .font(.system(size: 11, weight: .semibold))
                        .padding(5)
                        .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 6))
                        .foregroundStyle(.white.opacity(0.6))
                }
                .buttonStyle(.plain)
                .help("Salir de NoSpeaker Music")
            }

            Text("Teclado: [+/-] ajustar \(model.selectedControl.title) · [←/→] cambiar control · [Espacio] iniciar/detener")
                .font(.system(size: 9.5, design: .monospaced))
                .foregroundStyle(.white.opacity(0.38))
                .frame(maxWidth: .infinity, alignment: .center)
        }
        .padding(18)
        .frame(width: 430)
        .background(
            LinearGradient(colors: [ProTheme.bgTop, ProTheme.bgBottom], startPoint: .top, endPoint: .bottom)
        )
        .tint(ProTheme.accent)
        .preferredColorScheme(.dark)
    }
}

// MARK: - Custom Hardware UI Components

struct RotaryKnob: View {
    let title: String
    @Binding var value: Double
    let range: ClosedRange<Double>
    let defaultValue: Double
    let valueText: String
    var isSelected: Bool = false
    var onSelect: (() -> Void)? = nil

    @State private var dragStartValue: Double?

    private var norm: Double {
        let span = max(1e-6, range.upperBound - range.lowerBound)
        return min(1, max(0, (value - range.lowerBound) / span))
    }

    var body: some View {
        VStack(spacing: 6) {
            Text(title)
                .font(.system(size: 9, weight: .bold, design: .monospaced))
                .tracking(1.0)
                .foregroundStyle(isSelected ? ProTheme.accent : .white.opacity(0.6))

            ZStack {
                // Background arc (-135° to +135° -> 0.125 to 0.875)
                Circle()
                    .trim(from: 0.125, to: 0.875)
                    .stroke(Color.white.opacity(0.12), style: StrokeStyle(lineWidth: 4, lineCap: .round))
                    .rotationEffect(.degrees(90))
                    .frame(width: 62, height: 62)

                // Active amber arc
                Circle()
                    .trim(from: 0.125, to: 0.125 + 0.75 * norm)
                    .stroke(ProTheme.accent, style: StrokeStyle(lineWidth: 4, lineCap: .round))
                    .rotationEffect(.degrees(90))
                    .frame(width: 62, height: 62)
                    .shadow(color: ProTheme.accent.opacity(0.45), radius: 4)

                // Brushed dark metal dial
                Circle()
                    .fill(
                        LinearGradient(
                            colors: [Color(white: 0.22), Color(white: 0.11)],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    )
                    .frame(width: 48, height: 48)
                    .overlay(Circle().stroke(isSelected ? ProTheme.accent.opacity(0.8) : Color.white.opacity(0.14), lineWidth: isSelected ? 1.5 : 1))
                    .shadow(color: .black.opacity(0.6), radius: 4, y: 2)

                // Pointer notch
                Capsule()
                    .fill(ProTheme.accent)
                    .frame(width: 3, height: 11)
                    .offset(y: -15)
                    .rotationEffect(.degrees(-135 + norm * 270))
            }
            .contentShape(Circle())
            .onTapGesture(count: 2) {
                onSelect?()
                value = defaultValue
            }
            .onTapGesture(count: 1) {
                onSelect?()
            }
            .gesture(
                DragGesture(minimumDistance: 3)
                    .onChanged { g in
                        onSelect?()
                        if dragStartValue == nil { dragStartValue = value }
                        let delta = Double(-g.translation.height + g.translation.width * 0.5) / 140.0
                        let span = range.upperBound - range.lowerBound
                        let next = (dragStartValue ?? value) + delta * span
                        value = min(range.upperBound, max(range.lowerBound, next))
                    }
                    .onEnded { _ in dragStartValue = nil }
            )
            .help("Clic para controlar con +/- · Arrastra para girar · Doble clic para restaurar")

            Text(valueText)
                .font(.system(size: 11, weight: .semibold, design: .monospaced))
                .monospacedDigit()
                .foregroundStyle(.white.opacity(0.9))
        }
        .padding(.vertical, 4)
        .padding(.horizontal, 6)
        .background(isSelected ? ProTheme.accent.opacity(0.08) : Color.clear, in: RoundedRectangle(cornerRadius: 8))
        .frame(maxWidth: .infinity)
    }
}

struct SegmentedVUMeter: View {
    let label: String
    let value: Double
    let accent: Color
    private let segments = 18

    var body: some View {
        HStack(spacing: 8) {
            Text(label)
                .font(.system(size: 9, weight: .bold, design: .monospaced))
                .foregroundStyle(.white.opacity(0.5))
                .frame(width: 66, alignment: .leading)

            HStack(spacing: 3) {
                ForEach(0..<segments, id: \.self) { i in
                    let threshold = Double(i + 1) / Double(segments)
                    let lit = value >= threshold * 0.92
                    let segColor: Color = i >= segments - 3 ? ProTheme.coral : (i >= segments - 7 ? accent : Color(red: 0.2, green: 0.85, blue: 0.45))
                    RoundedRectangle(cornerRadius: 2)
                        .fill(lit ? segColor : Color.white.opacity(0.08))
                        .frame(height: 7)
                }
            }
        }
    }
}

struct WaveformStrip: View {
    let samples: [Double]
    let active: Bool

    var body: some View {
        HStack(alignment: .center, spacing: 3) {
            ForEach(Array(samples.enumerated()), id: \.offset) { _, v in
                let h = active ? max(3, min(24, v * 24)) : 3
                RoundedRectangle(cornerRadius: 1.5)
                    .fill(
                        v > 0.65 ? ProTheme.accent : Color.white.opacity(active ? 0.35 + v * 0.5 : 0.12)
                    )
                    .frame(maxWidth: .infinity)
                    .frame(height: h)
            }
        }
        .animation(.linear(duration: 0.06), value: samples)
    }
}

struct MinimalSliderRow: View {
    let title: String
    let valueText: String
    @Binding var value: Double
    let defaultValue: Double
    let range: ClosedRange<Double>
    var isSelected: Bool = false
    var onSelect: (() -> Void)? = nil

    private var norm: Double {
        let span = max(1e-6, range.upperBound - range.lowerBound)
        return min(1, max(0, (value - range.lowerBound) / span))
    }

    var body: some View {
        HStack(spacing: 10) {
            Text(title)
                .font(.system(size: 11, weight: isSelected ? .semibold : .regular))
                .foregroundStyle(isSelected ? ProTheme.accent : .white.opacity(0.75))
                .frame(width: 92, alignment: .leading)
                .contentShape(Rectangle())
                .onTapGesture(count: 2) { onSelect?(); value = defaultValue }
                .onTapGesture(count: 1) { onSelect?() }

            GeometryReader { geo in
                let w = max(1, geo.size.width)
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(Color.white.opacity(0.12))
                        .frame(height: 4)
                    Capsule()
                        .fill(ProTheme.accent)
                        .frame(width: max(4, w * norm), height: 4)
                    Circle()
                        .fill(.white)
                        .frame(width: 12, height: 12)
                        .shadow(color: .black.opacity(0.5), radius: 2)
                        .offset(x: max(0, min(w - 12, w * norm - 6)))
                }
                .frame(height: 16)
                .contentShape(Rectangle())
                .onTapGesture(count: 2) { onSelect?(); value = defaultValue }
                .onTapGesture(count: 1) { onSelect?() }
                .gesture(
                    DragGesture(minimumDistance: 2)
                        .onChanged { g in
                            onSelect?()
                            let pct = min(1, max(0, g.location.x / w))
                            value = range.lowerBound + pct * (range.upperBound - range.lowerBound)
                        }
                )
            }
            .frame(height: 16)

            Text(valueText)
                .font(.system(size: 11, design: .monospaced))
                .monospacedDigit()
                .foregroundStyle(.white.opacity(0.85))
                .frame(width: 52, alignment: .trailing)
        }
        .padding(.horizontal, 4)
        .padding(.vertical, 2)
        .background(isSelected ? ProTheme.accent.opacity(0.08) : Color.clear, in: RoundedRectangle(cornerRadius: 6))
        .help("Clic para controlar con +/- · Doble clic para restaurar")
    }
}

@main
struct NoSpeakerMusicApp: App {
    @StateObject private var model = HapticEngineModel()

    var body: some Scene {
        MenuBarExtra {
            ContentView(model: model)
        } label: {
            Image(systemName: model.isRunning ? "waveform.circle.fill" : "waveform")
                .symbolRenderingMode(.hierarchical)
        }
        .menuBarExtraStyle(.window)
    }
}
