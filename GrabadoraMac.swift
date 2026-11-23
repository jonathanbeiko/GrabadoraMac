// Grabadora Mac — graba todo el audio que reproduce la Mac (Core Audio process tap).
// App de barra de menús. Formatos: MP3 (LAME), WAV, M4A. Modo automático por detección de audio.
// Requiere macOS 15+.

import SwiftUI
import AppKit
import CoreAudio
import AudioToolbox
import AVFoundation
import Accelerate
import ServiceManagement

// MARK: - Ajustes

enum K {
    static let format = "format"          // "mp3" | "wav" | "m4a"
    static let mp3Bitrate = "mp3Bitrate"  // kbps
    static let wavBits = "wavBits"        // 16 | 24
    static let m4aBitrate = "m4aBitrate"  // kbps
    static let folder = "folder"
    static let autoMode = "autoMode"
    static let threshold = "threshold"    // dBFS
    static let silenceSec = "silenceSec"
    static let prerollSec = "prerollSec"
    static let minSec = "minSec"
    static let listenOnLaunch = "listenOnLaunch"

    static var defaultFolder: String {
        FileManager.default.urls(for: .musicDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Grabaciones Mac").path
    }

    static func registerDefaults() {
        UserDefaults.standard.register(defaults: [
            format: "mp3", mp3Bitrate: 320, wavBits: 24, m4aBitrate: 256,
            folder: defaultFolder, autoMode: true, threshold: -50.0,
            silenceSec: 3.0, prerollSec: 0.5, minSec: 2.0, listenOnLaunch: false,
        ])
    }
}

private var ud: UserDefaults { .standard }

// MARK: - Writers

protocol AudioWriter: AnyObject {
    func write(_ buf: AVAudioPCMBuffer) throws
    func close()
}

final class AVFileWriter: AudioWriter {
    private var file: AVAudioFile?
    init(url: URL, format: AVAudioFormat, settings: [String: Any]) throws {
        file = try AVAudioFile(forWriting: url, settings: settings,
                               commonFormat: format.commonFormat, interleaved: format.isInterleaved)
    }
    func write(_ buf: AVAudioPCMBuffer) throws { try file?.write(from: buf) }
    func close() { file?.close(); file = nil }
}

final class MP3Writer: AudioWriter {
    private let gf: lame_t
    private let handle: FileHandle
    private let channels: Int
    private var out = [UInt8](repeating: 0, count: 16384)
    private var closed = false

    init(url: URL, sampleRate: Double, channels: Int, bitrate: Int) throws {
        guard let g = lame_init() else { throw NSError(domain: "MP3", code: 1) }
        gf = g
        self.channels = channels
        lame_set_in_samplerate(g, Int32(sampleRate))
        lame_set_num_channels(g, Int32(channels))
        lame_set_mode(g, channels == 1 ? MONO : JOINT_STEREO)
        lame_set_VBR(g, vbr_off)
        lame_set_brate(g, Int32(bitrate))
        lame_set_quality(g, 2)
        guard lame_init_params(g) >= 0 else {
            lame_close(g)
            throw NSError(domain: "MP3", code: 2, userInfo: [NSLocalizedDescriptionKey: "LAME no aceptó los parámetros"])
        }
        FileManager.default.createFile(atPath: url.path, contents: nil)
        handle = try FileHandle(forWritingTo: url)
    }

    func write(_ buf: AVAudioPCMBuffer) throws {
        guard let ch = buf.floatChannelData else { return }
        let n = Int(buf.frameLength)
        let cap = n * 5 / 4 + 7200
        if out.count < cap { out = [UInt8](repeating: 0, count: cap) }
        let interleavedStereo = buf.format.isInterleaved && channels > 1
        let r: Int32 = out.withUnsafeMutableBufferPointer { o in
            if interleavedStereo {
                return lame_encode_buffer_interleaved_ieee_float(gf, ch[0], Int32(n), o.baseAddress, Int32(cap))
            } else {
                return lame_encode_buffer_ieee_float(gf, ch[0], channels > 1 ? ch[1] : ch[0], Int32(n),
                                                     o.baseAddress, Int32(cap))
            }
        }
        if r > 0 { handle.write(Data(out[0..<Int(r)])) }
    }

    func close() {
        guard !closed else { return }
        closed = true
        if out.count < 7200 { out = [UInt8](repeating: 0, count: 7200) }
        let r = out.withUnsafeMutableBufferPointer { lame_encode_flush(gf, $0.baseAddress, Int32($0.count)) }
        if r > 0 { handle.write(Data(out[0..<Int(r)])) }
        // Cabecera Xing/LAME (duración correcta en reproductores)
        let tagSize = out.withUnsafeMutableBufferPointer { lame_get_lametag_frame(gf, $0.baseAddress, $0.count) }
        if tagSize > 0 && tagSize <= out.count {
            try? handle.seek(toOffset: 0)
            handle.write(Data(out[0..<tagSize]))
        }
        lame_close(gf)
        try? handle.close()
    }
    deinit { close() }
}

// MARK: - Captura (Core Audio process tap)

/// Tap estéreo global de todo lo que suena en la Mac, antes de la interfaz de audio
/// (no le afecta el número de canales ni el volumen de salida).
final class TapCapture {
    private var tapID = AudioObjectID(kAudioObjectUnknown)
    private var aggID = AudioObjectID(kAudioObjectUnknown)
    private var procID: AudioDeviceIOProcID?
    let format: AVAudioFormat

    private static func chk(_ e: OSStatus, _ what: String) throws {
        if e != noErr {
            throw NSError(domain: "CoreAudio", code: Int(e),
                          userInfo: [NSLocalizedDescriptionKey: "\(what) (error \(e))"])
        }
    }

    private(set) var sourceDescription = ""

    private static func defaultOutput() -> (id: AudioObjectID, uid: String, channels: Int, pair: (Int, Int))? {
        var dev = AudioObjectID(0)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice,
                                              mScope: kAudioObjectPropertyScopeGlobal,
                                              mElement: kAudioObjectPropertyElementMain)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &dev) == noErr else { return nil }
        var uid: CFString = "" as CFString
        size = UInt32(MemoryLayout<CFString>.size)
        addr.mSelector = kAudioDevicePropertyDeviceUID
        guard withUnsafeMutablePointer(to: &uid, { AudioObjectGetPropertyData(dev, &addr, 0, nil, &size, $0) }) == noErr else { return nil }
        // Canales del primer stream de salida
        addr = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreamConfiguration,
                                          mScope: kAudioDevicePropertyScopeOutput, mElement: kAudioObjectPropertyElementMain)
        var channels = 2
        if AudioObjectGetPropertyDataSize(dev, &addr, 0, nil, &size) == noErr, size > 0 {
            let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: 16)
            defer { raw.deallocate() }
            if AudioObjectGetPropertyData(dev, &addr, 0, nil, &size, raw) == noErr {
                let abl = UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self))
                if let f = abl.first { channels = Int(f.mNumberChannels) }
            }
        }
        // Par estéreo que usa macOS (1-based), p. ej. [1, 2]
        var pair = [UInt32](repeating: 0, count: 2)
        size = 8
        addr = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyPreferredChannelsForStereo,
                                          mScope: kAudioDevicePropertyScopeOutput, mElement: kAudioObjectPropertyElementMain)
        var p = (0, 1)
        if AudioObjectGetPropertyData(dev, &addr, 0, nil, &size, &pair) == noErr,
           pair[0] >= 1, pair[1] >= 1, Int(pair[0]) <= channels, Int(pair[1]) <= channels {
            p = (Int(pair[0]) - 1, Int(pair[1]) - 1)
        }
        return (dev, uid as String, channels, p)
    }

    init(queue: DispatchQueue, handler: @escaping (AVAudioPCMBuffer) -> Void) throws {
        // Interfaces multicanal (p. ej. 34 salidas): el tap "estéreo global" promedia todos los
        // canales y baja el nivel muchísimo. En ese caso se captura el stream de la interfaz sin
        // mezclar y se toma sólo el par estéreo que usa macOS.
        let out = Self.defaultOutput()
        let multichannel = (out?.channels ?? 2) > 2
        let desc = multichannel
            ? CATapDescription(excludingProcesses: [], deviceUID: out!.uid, stream: 0)
            : CATapDescription(stereoGlobalTapButExcludeProcesses: [])
        desc.uuid = UUID()
        desc.name = "Grabadora Mac"
        desc.isPrivate = true
        desc.muteBehavior = .unmuted
        try Self.chk(AudioHardwareCreateProcessTap(desc, &tapID), "No se pudo crear el tap de audio")

        var asbd = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        var addr = AudioObjectPropertyAddress(mSelector: kAudioTapPropertyFormat,
                                              mScope: kAudioObjectPropertyScopeGlobal,
                                              mElement: kAudioObjectPropertyElementMain)
        try Self.chk(AudioObjectGetPropertyData(tapID, &addr, 0, nil, &size, &asbd), "Formato del tap")
        let isFloat = asbd.mFormatID == kAudioFormatLinearPCM && (asbd.mFormatFlags & kAudioFormatFlagIsFloat) != 0
            && asbd.mBitsPerChannel == 32
        guard isFloat, asbd.mChannelsPerFrame >= 1,
              let fmt = AVAudioFormat(standardFormatWithSampleRate: asbd.mSampleRate, channels: 2) else {
            throw NSError(domain: "CoreAudio", code: -1, userInfo: [NSLocalizedDescriptionKey: "Formato de audio no soportado: \(asbd)"])
        }
        format = fmt
        let srcCh = Int(asbd.mChannelsPerFrame)
        let interleaved = (asbd.mFormatFlags & kAudioFormatFlagIsNonInterleaved) == 0
        var (li, ri) = multichannel ? out!.pair : (0, 1)
        if li >= srcCh { li = 0 }
        if ri >= srcCh { ri = min(1, srcCh - 1) }
        sourceDescription = "\(srcCh) ch \(interleaved ? "interleaved" : "planar") @ \(asbd.mSampleRate) Hz, canales \(li + 1)-\(ri + 1)"

        let agg: [String: Any] = [
            kAudioAggregateDeviceNameKey: "Grabadora Mac",
            kAudioAggregateDeviceUIDKey: "local.grabadoramac.tap." + UUID().uuidString,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceTapListKey: [[kAudioSubTapUIDKey: desc.uuid.uuidString,
                                               kAudioSubTapDriftCompensationKey: true]],
        ]
        try Self.chk(AudioHardwareCreateAggregateDevice(agg as CFDictionary, &aggID), "No se pudo crear el dispositivo de captura")

        let bytesPerFrame = Int(max(asbd.mBytesPerFrame, 1))
        try Self.chk(AudioDeviceCreateIOProcIDWithBlock(&procID, aggID, queue) { _, inData, _, _, _ in
            let src = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: inData))
            guard let first = src.first, first.mDataByteSize > 0 else { return }
            let frames = Int(first.mDataByteSize) / bytesPerFrame
            guard frames > 0, let buf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: AVAudioFrameCount(frames)),
                  let dst = buf.floatChannelData else { return }
            buf.frameLength = AVAudioFrameCount(frames)
            if interleaved {
                guard let s = first.mData?.assumingMemoryBound(to: Float.self) else { return }
                // copia con salto: canal li / ri de cada frame
                cblas_scopy(Int32(frames), s + li, Int32(srcCh), dst[0], 1)
                cblas_scopy(Int32(frames), s + ri, Int32(srcCh), dst[1], 1)
            } else {
                guard li < src.count, ri < src.count,
                      let l = src[li].mData, let r = src[ri].mData else { return }
                memcpy(dst[0], l, frames * 4)
                memcpy(dst[1], r, frames * 4)
            }
            handler(buf)
        }, "No se pudo preparar la captura")
    }

    func start() throws { try Self.chk(AudioDeviceStart(aggID, procID), "No se pudo iniciar la captura") }

    func stop() {
        if let p = procID {
            AudioDeviceStop(aggID, p)
            AudioDeviceDestroyIOProcID(aggID, p)
            procID = nil
        }
        if aggID != kAudioObjectUnknown { AudioHardwareDestroyAggregateDevice(aggID); aggID = kAudioObjectUnknown }
        if tapID != kAudioObjectUnknown { AudioHardwareDestroyProcessTap(tapID); tapID = kAudioObjectUnknown }
    }

    deinit { stop() }
}

func peaks(_ b: AVAudioPCMBuffer) -> (Float, Float) {
    guard let ch = b.floatChannelData else { return (0, 0) }
    let n = vDSP_Length(b.frameLength)
    let chans = Int(b.format.channelCount)
    var l: Float = 0, r: Float = 0
    if b.format.isInterleaved && chans > 1 {
        vDSP_maxmgv(ch[0], vDSP_Stride(chans), &l, n)
        vDSP_maxmgv(ch[0] + 1, vDSP_Stride(chans), &r, n)
    } else {
        vDSP_maxmgv(ch[0], 1, &l, n)
        if chans > 1 { vDSP_maxmgv(ch[1], 1, &r, n) } else { r = l }
    }
    return (l, r)
}

/// Prueba interna: `--selftest <archivo de audio> <archivo de salida>` reproduce el audio,
/// lo captura 4 s y escribe el pico en dBFS.
enum SelfTest {
    static func runIfRequested() {
        let args = CommandLine.arguments
        guard let i = args.firstIndex(of: "--selftest"), args.count > i + 2 else { return }
        let tone = args[i + 1], outPath = args[i + 2]
        let q = DispatchQueue(label: "selftest")
        var peak: Float = 0
        func finish(_ s: String) {
            try? s.write(toFile: outPath, atomically: true, encoding: .utf8)
            exit(0)
        }
        do {
            var info = ""
            let cap = try TapCapture(queue: q) { b in let (l, r) = peaks(b); peak = max(peak, l, r) }
            info = cap.sourceDescription
            try cap.start()
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/afplay")
            p.arguments = [tone]
            try p.run()
            DispatchQueue.main.asyncAfter(deadline: .now() + 4) {
                p.terminate()
                cap.stop()
                q.sync {}
                finish("format: \(info)\npeak dBFS: \(20 * log10(max(peak, 1e-9)))\n")
            }
        } catch {
            finish("error: \(error.localizedDescription)\n")
        }
    }
}

// MARK: - Recorder

enum Phase { case idle, listening, recording }

final class Recorder: NSObject, ObservableObject {
    @Published var phase: Phase = .idle
    @Published var elapsed: TimeInterval = 0
    @Published var levelL: Float = 0
    @Published var levelR: Float = 0
    @Published var errorMessage: String?
    @Published var lastFile: URL?
    @Published var sessionCount = 0

    var active: Bool { phase != .idle }

    private var capture: TapCapture?
    private var timer: Timer?
    private var activeSince: Date?
    private var warnedSilence = false
    private let audioQueue = DispatchQueue(label: "grabadora.audio")
    private var lastMeterUpdate = Date.distantPast

    // Estado del hilo de audio (sólo se toca en audioQueue)
    private var capturing = false
    private var autoMode = false
    private var writer: AudioWriter?
    private var writerURL: URL?
    private var writtenFrames: Int = 0
    private var sampleRate: Double = 48_000
    private var recStart: Date?
    private var lastLoud = Date()
    private var preroll: [AVAudioPCMBuffer] = []
    private var prerollFrames = 0
    private var pending: [AVAudioPCMBuffer] = []
    private var sessionPeak: Float = 0

    override init() {
        K.registerDefaults()
        super.init()
        if ud.bool(forKey: K.listenOnLaunch) {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { self.start() }
        }
    }

    var folder: URL { URL(fileURLWithPath: ud.string(forKey: K.folder) ?? K.defaultFolder) }

    func toggle() { active ? stop() : start() }

    func start() {
        guard !active else { return }
        errorMessage = nil
        let auto = ud.bool(forKey: K.autoMode)
        audioQueue.sync {
            self.autoMode = auto
            self.resetAudioState()
            self.sessionPeak = 0
            self.capturing = true
        }
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let cap = try TapCapture(queue: audioQueue) { [weak self] buf in self?.process(buf) }
            try cap.start()
            capture = cap
            sessionCount = 0
            phase = auto ? .listening : .recording
            elapsed = 0
            activeSince = Date()
            warnedSilence = false
            timer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in self?.tick() }
        } catch {
            audioQueue.sync { self.capturing = false }
            errorMessage = "No se pudo empezar: \(error.localizedDescription)"
        }
    }

    func stop() {
        capture?.stop()
        capture = nil
        timer?.invalidate()
        timer = nil
        phase = .idle
        levelL = 0; levelR = 0
        elapsed = 0
        activeSince = nil
        audioQueue.async {
            self.capturing = false
            let wasManual = !self.autoMode
            let had = self.writer != nil
            self.finishFile(keepTail: self.autoMode)
            self.resetAudioState()
            if wasManual && !had {
                DispatchQueue.main.async { self.errorMessage = "No llegó audio durante la grabación." }
            }
        }
    }

    private func tick() {
        audioQueue.async {
            let start = self.recStart
            let silentSession = self.sessionPeak == 0
            // Corte por silencio aunque no lleguen buffers
            if self.capturing, self.autoMode, self.writer != nil,
               Date().timeIntervalSince(self.lastLoud) >= ud.double(forKey: K.silenceSec) {
                self.finishFile(keepTail: true)
            }
            DispatchQueue.main.async {
                guard self.capture != nil else { return }
                self.elapsed = start.map { Date().timeIntervalSince($0) } ?? 0
                self.levelL *= 0.85; self.levelR *= 0.85
                // Silencio digital absoluto durante mucho rato = probablemente falta el permiso
                if silentSession, !self.warnedSilence, let since = self.activeSince,
                   Date().timeIntervalSince(since) > 15 {
                    self.warnedSilence = true
                    self.errorMessage = "No llega nada de audio. Si algo está sonando, revisa el permiso en Ajustes del Sistema → Privacidad y seguridad → Grabación de audio del sistema."
                }
            }
        }
    }

    // MARK: audio-queue helpers

    private func resetAudioState() {
        writer = nil; writerURL = nil; writtenFrames = 0; recStart = nil
        preroll = []; prerollFrames = 0; pending = []
    }

    private func makeURL(ext: String) -> URL {
        let fmt = DateFormatter()
        fmt.dateFormat = "yyyy-MM-dd 'a las' HH.mm.ss"
        var url = folder.appendingPathComponent("Grabación \(fmt.string(from: Date())).\(ext)")
        var i = 2
        while FileManager.default.fileExists(atPath: url.path) {
            url = folder.appendingPathComponent("Grabación \(fmt.string(from: Date())) (\(i)).\(ext)")
            i += 1
        }
        return url
    }

    private func openWriter(format: AVAudioFormat) {
        let kind = ud.string(forKey: K.format) ?? "mp3"
        let sr = format.sampleRate
        let ch = Int(format.channelCount)
        do {
            switch kind {
            case "wav":
                let url = makeURL(ext: "wav")
                writer = try AVFileWriter(url: url, format: format, settings: [
                    AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: sr, AVNumberOfChannelsKey: ch,
                    AVLinearPCMBitDepthKey: ud.integer(forKey: K.wavBits), AVLinearPCMIsFloatKey: false,
                    AVLinearPCMIsBigEndianKey: false, AVLinearPCMIsNonInterleaved: false,
                ])
                writerURL = url
            case "m4a":
                let url = makeURL(ext: "m4a")
                writer = try AVFileWriter(url: url, format: format, settings: [
                    AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: sr, AVNumberOfChannelsKey: ch,
                    AVEncoderBitRateKey: ud.integer(forKey: K.m4aBitrate) * 1000,
                ])
                writerURL = url
            default:
                let url = makeURL(ext: "mp3")
                writer = try MP3Writer(url: url, sampleRate: sr, channels: ch, bitrate: ud.integer(forKey: K.mp3Bitrate))
                writerURL = url
            }
            sampleRate = sr
            writtenFrames = 0
            recStart = Date()
            lastLoud = Date()
            if autoMode { DispatchQueue.main.async { if self.capture != nil { self.phase = .recording } } }
        } catch {
            writer = nil
            DispatchQueue.main.async { self.errorMessage = "No se pudo crear el archivo: \(error.localizedDescription)" }
        }
    }

    private func write(_ b: AVAudioPCMBuffer) {
        try? writer?.write(b)
        writtenFrames += Int(b.frameLength)
    }

    /// Cierra el archivo actual. En automático conserva ~0.5 s del silencio final y descarta lo demás.
    private func finishFile(keepTail: Bool) {
        guard let w = writer else { pending = []; return }
        if keepTail {
            var tail = Int(0.5 * sampleRate)
            for b in pending where tail > 0 { write(b); tail -= Int(b.frameLength) }
        } else {
            pending.forEach(write)
        }
        pending = []
        w.close()
        writer = nil
        let url = writerURL
        let seconds = Double(writtenFrames) / sampleRate
        recStart = nil
        writerURL = nil
        let minSec = autoMode ? ud.double(forKey: K.minSec) : 0
        if let url, seconds < minSec {
            try? FileManager.default.removeItem(at: url)
            DispatchQueue.main.async { if self.capture != nil { self.phase = .listening } }
            return
        }
        DispatchQueue.main.async {
            if let url { self.lastFile = url; self.sessionCount += 1 }
            if self.capture != nil && self.autoMode { self.phase = .listening }
        }
    }

    /// Llamado en audioQueue con cada bloque capturado.
    private func process(_ pcm: AVAudioPCMBuffer) {
        guard capturing else { return }
        let frames = Int(pcm.frameLength)
        let format = pcm.format
        let (pL, pR) = peaks(pcm)
        sessionPeak = max(sessionPeak, pL, pR)
        let peakDB = 20 * log10(max(max(pL, pR), 1e-7))

        if !autoMode {
            if writer == nil { openWriter(format: format) }
            write(pcm)
        } else {
            let loud = Double(peakDB) >= ud.double(forKey: K.threshold)
            if writer == nil {
                if loud {
                    openWriter(format: format)
                    preroll.forEach(write)
                    preroll = []; prerollFrames = 0
                    write(pcm)
                } else {
                    preroll.append(pcm)
                    prerollFrames += frames
                    let maxPre = Int(ud.double(forKey: K.prerollSec) * format.sampleRate)
                    while prerollFrames > maxPre, let first = preroll.first {
                        prerollFrames -= Int(first.frameLength)
                        preroll.removeFirst()
                    }
                }
            } else if loud {
                lastLoud = Date()
                pending.forEach(write)
                pending = []
                write(pcm)
            } else {
                pending.append(pcm)
                if Date().timeIntervalSince(lastLoud) >= ud.double(forKey: K.silenceSec) {
                    finishFile(keepTail: true)
                }
            }
        }

        let now = Date()
        if now.timeIntervalSince(lastMeterUpdate) > 0.05 {
            lastMeterUpdate = now
            DispatchQueue.main.async {
                self.levelL = max(pL, self.levelL)
                self.levelR = max(pR, self.levelR)
            }
        }
    }

    // MARK: Utilidades UI

    func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.directoryURL = folder
        panel.prompt = "Elegir"
        NSApp.activate(ignoringOtherApps: true)
        if panel.runModal() == .OK, let url = panel.url {
            ud.set(url.path, forKey: K.folder)
            objectWillChange.send()
        }
    }

    func openFolder() {
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        if let f = lastFile, FileManager.default.fileExists(atPath: f.path) {
            NSWorkspace.shared.activateFileViewerSelecting([f])
        } else {
            NSWorkspace.shared.open(folder)
        }
    }
}

// MARK: - UI

func formatTime(_ t: TimeInterval) -> String {
    let s = Int(t)
    return String(format: "%02d:%02d:%02d", s / 3600, (s / 60) % 60, s % 60)
}

/// Medidor en dBFS (-72…0) con marca opcional de umbral.
struct Meter: View {
    var level: Float
    var threshold: Double?
    static func frac(_ db: Double) -> CGFloat { CGFloat(max(0, min(1, (db + 72) / 72))) }
    var body: some View {
        GeometryReader { g in
            let db = Double(20 * log10(max(level, 1e-7)))
            ZStack(alignment: .leading) {
                RoundedRectangle(cornerRadius: 3).fill(Color.gray.opacity(0.2))
                RoundedRectangle(cornerRadius: 3)
                    .fill(LinearGradient(colors: [.green, .green, .yellow, .red], startPoint: .leading, endPoint: .trailing))
                    .mask(alignment: .leading) { Rectangle().frame(width: g.size.width * Meter.frac(db)) }
                if let t = threshold {
                    Rectangle().fill(Color.primary).frame(width: 2)
                        .offset(x: g.size.width * Meter.frac(t) - 1)
                }
            }
        }
        .frame(height: 7)
    }
}

struct PanelView: View {
    @EnvironmentObject var rec: Recorder
    @Environment(\.openWindow) private var openWindow
    @AppStorage(K.autoMode) private var autoMode = true
    @AppStorage(K.format) private var format = "mp3"
    @AppStorage(K.mp3Bitrate) private var mp3Bitrate = 320
    @AppStorage(K.threshold) private var threshold = -50.0

    var statusText: String {
        switch rec.phase {
        case .idle: return autoMode ? "Automático · inactivo" : "Listo"
        case .listening: return "Esperando audio…"
        case .recording: return "Grabando"
        }
    }

    var formatText: String {
        switch format {
        case "wav": return "WAV"
        case "m4a": return "M4A"
        default: return "MP3 \(mp3Bitrate)"
        }
    }

    var body: some View {
        VStack(spacing: 12) {
            HStack {
                Circle().fill(rec.phase == .recording ? Color.red : rec.phase == .listening ? Color.orange : Color.gray)
                    .frame(width: 8, height: 8)
                Text(statusText).font(.headline)
                Spacer()
                Text(formatText).font(.caption).padding(.horizontal, 6).padding(.vertical, 2)
                    .background(Capsule().fill(Color.gray.opacity(0.2)))
            }

            Button(action: rec.toggle) {
                ZStack {
                    Circle().stroke(Color.primary.opacity(0.15), lineWidth: 5).frame(width: 96, height: 96)
                    if rec.active {
                        RoundedRectangle(cornerRadius: 6).fill(Color.red).frame(width: 36, height: 36)
                    } else if autoMode {
                        Circle().fill(Color.orange).frame(width: 78, height: 78)
                            .overlay(VStack(spacing: 0) {
                                Image(systemName: "waveform").font(.system(size: 20, weight: .bold))
                                Text("AUTO").font(.system(size: 13, weight: .heavy))
                            }.foregroundColor(.white))
                    } else {
                        Circle().fill(Color.red).frame(width: 78, height: 78)
                            .overlay(Text("REC").font(.system(size: 18, weight: .heavy)).foregroundColor(.white))
                    }
                }
                .contentShape(Circle())
            }
            .buttonStyle(.plain)

            Text(formatTime(rec.elapsed))
                .font(.system(size: 24, weight: .medium, design: .monospaced))
                .foregroundColor(rec.phase == .recording ? .red : .secondary)

            VStack(spacing: 3) {
                Meter(level: rec.levelL, threshold: autoMode ? threshold : nil)
                Meter(level: rec.levelR, threshold: autoMode ? threshold : nil)
            }

            Toggle("Detectar audio (automático)", isOn: $autoMode)
                .toggleStyle(.switch).controlSize(.small)
                .disabled(rec.active)

            if let f = rec.lastFile {
                HStack {
                    Image(systemName: "checkmark.circle.fill").foregroundColor(.green)
                    Text(f.lastPathComponent).font(.caption).lineLimit(1).truncationMode(.middle)
                    Spacer()
                }
            }
            if rec.sessionCount > 1 {
                Text("\(rec.sessionCount) archivos en esta sesión").font(.caption).foregroundColor(.secondary)
            }

            if let err = rec.errorMessage {
                VStack(alignment: .leading, spacing: 4) {
                    Text(err).font(.caption).foregroundColor(.red).fixedSize(horizontal: false, vertical: true)
                    Button("Abrir ajustes de privacidad") {
                        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AudioCapture")!)
                    }.controlSize(.small)
                }
            }

            Divider()

            HStack {
                Button { rec.openFolder() } label: { Label("Grabaciones", systemImage: "folder") }
                Spacer()
                Button {
                    openWindow(id: "settings")
                    NSApp.activate(ignoringOtherApps: true)
                } label: { Label("Ajustes", systemImage: "gearshape") }
                Button { NSApp.terminate(nil) } label: { Image(systemName: "power") }.help("Salir")
            }
            .buttonStyle(.borderless)
        }
        .padding(16)
        .frame(width: 300)
    }
}

struct SettingsView: View {
    @EnvironmentObject var rec: Recorder
    @AppStorage(K.format) private var format = "mp3"
    @AppStorage(K.mp3Bitrate) private var mp3Bitrate = 320
    @AppStorage(K.wavBits) private var wavBits = 24
    @AppStorage(K.m4aBitrate) private var m4aBitrate = 256
    @AppStorage(K.folder) private var folder = K.defaultFolder
    @AppStorage(K.autoMode) private var autoMode = true
    @AppStorage(K.threshold) private var threshold = -50.0
    @AppStorage(K.silenceSec) private var silenceSec = 3.0
    @AppStorage(K.prerollSec) private var prerollSec = 0.5
    @AppStorage(K.minSec) private var minSec = 2.0
    @AppStorage(K.listenOnLaunch) private var listenOnLaunch = false
    @State private var launchAtLogin = SMAppService.mainApp.status == .enabled

    var body: some View {
        Form {
            Section("Formato") {
                Picker("Formato", selection: $format) {
                    Text("MP3").tag("mp3")
                    Text("WAV (sin pérdida)").tag("wav")
                    Text("M4A (AAC)").tag("m4a")
                }
                .pickerStyle(.segmented)
                if format == "mp3" {
                    Picker("Calidad MP3", selection: $mp3Bitrate) {
                        ForEach([128, 192, 256, 320], id: \.self) { Text("\($0) kbps").tag($0) }
                    }
                } else if format == "wav" {
                    Picker("Resolución", selection: $wavBits) {
                        Text("16-bit").tag(16)
                        Text("24-bit").tag(24)
                    }
                } else {
                    Picker("Calidad AAC", selection: $m4aBitrate) {
                        ForEach([128, 192, 256, 320], id: \.self) { Text("\($0) kbps").tag($0) }
                    }
                }
                Text("48 kHz · estéreo").font(.caption).foregroundColor(.secondary)
            }

            Section("Carpeta") {
                HStack {
                    Text(folder).lineLimit(1).truncationMode(.middle).font(.callout)
                    Spacer()
                    Button("Cambiar…") { rec.chooseFolder() }
                    Button("Abrir") { rec.openFolder() }
                }
            }

            Section("Detección automática") {
                Toggle("Empezar a grabar al detectar audio y parar cuando termine", isOn: $autoMode)
                    .disabled(rec.active)
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text("Umbral de detección")
                        Spacer()
                        Text("\(Int(threshold)) dB").monospacedDigit().foregroundColor(.secondary)
                    }
                    Slider(value: $threshold, in: -72...(-12), step: 1)
                    Meter(level: max(rec.levelL, rec.levelR), threshold: threshold)
                    Text(rec.active ? "Ajusta la marca justo por encima del ruido de fondo."
                                    : "El medidor se mueve cuando la grabadora está activa.")
                        .font(.caption).foregroundColor(.secondary)
                }
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text("Silencio para terminar")
                        Spacer()
                        Text(String(format: "%.1f s", silenceSec)).monospacedDigit().foregroundColor(.secondary)
                    }
                    Slider(value: $silenceSec, in: 0.5...30, step: 0.5)
                }
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text("Pre-grabación (antes del inicio)")
                        Spacer()
                        Text(String(format: "%.1f s", prerollSec)).monospacedDigit().foregroundColor(.secondary)
                    }
                    Slider(value: $prerollSec, in: 0...3, step: 0.1)
                }
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text("Descartar grabaciones más cortas de")
                        Spacer()
                        Text(String(format: "%.0f s", minSec)).monospacedDigit().foregroundColor(.secondary)
                    }
                    Slider(value: $minSec, in: 0...30, step: 1)
                }
                Text("Cada vez que el audio se detiene se cierra un archivo y vuelve a esperar: cada canción o clip queda en su propio archivo.")
                    .font(.caption).foregroundColor(.secondary)
            }

            Section("Inicio") {
                Toggle("Abrir Grabadora Mac al iniciar sesión", isOn: $launchAtLogin)
                    .onChange(of: launchAtLogin) { _, on in
                        do {
                            if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
                        } catch {
                            rec.errorMessage = "Inicio de sesión: \(error.localizedDescription)"
                            launchAtLogin = SMAppService.mainApp.status == .enabled
                        }
                    }
                Toggle("Activar la grabadora al abrir la app", isOn: $listenOnLaunch)
            }
        }
        .formStyle(.grouped)
        .frame(width: 460)
        .fixedSize(horizontal: false, vertical: true)
    }
}

// MARK: - App

@main
struct GrabadoraMacApp: App {
    @StateObject private var rec = Recorder()

    init() { SelfTest.runIfRequested() }

    var menuIcon: NSImage {
        let name: String
        var config = NSImage.SymbolConfiguration(pointSize: 14, weight: .regular)
        switch rec.phase {
        case .idle: name = "record.circle"
        case .listening: name = "waveform.circle"
        case .recording:
            name = "record.circle.fill"
            config = config.applying(.init(paletteColors: [.systemRed]))
        }
        let img = NSImage(systemSymbolName: name, accessibilityDescription: "Grabadora")!
            .withSymbolConfiguration(config)!
        img.isTemplate = rec.phase != .recording
        return img
    }

    var body: some Scene {
        MenuBarExtra {
            PanelView().environmentObject(rec)
        } label: {
            Image(nsImage: menuIcon)
        }
        .menuBarExtraStyle(.window)

        Window("Ajustes de Grabadora Mac", id: "settings") {
            SettingsView().environmentObject(rec)
        }
        .windowResizability(.contentSize)
        .defaultLaunchBehavior(.suppressed)
    }
}
