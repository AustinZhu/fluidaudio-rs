import AVFoundation
import Foundation
import FluidAudio

// MARK: - Hearing: the recogniser in a model folder, and the microphone

/// An error with a reason for the caller.
func hearingError(_ message: String) -> NSError {
    NSError(domain: "fluidaudio-rs", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
}

private func writeHearingError(_ message: String, _ out: UnsafeMutablePointer<CChar>?, _ len: UInt) {
    guard let out = out, len > 0 else { return }
    let bytes = Array(message.utf8.prefix(Int(len) - 1))
    for (i, byte) in bytes.enumerated() {
        out[i] = CChar(bitPattern: byte)
    }
    out[bytes.count] = 0
}

/// Captures the default audio input as 16 kHz mono floats with
/// `AVAudioEngine`, without voice processing or speech recognition.
final class MicCapture {
    private let engine = AVAudioEngine()
    private let lock = NSLock()
    private var samples: [Float] = []
    private let most: Int
    private var converter: AVAudioConverter?
    private let target = AVAudioFormat(
        commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)!
    private var running = false

    init(most: Int) {
        self.most = most
    }

    func start() throws {
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else {
            throw hearingError("there is no microphone")
        }
        guard let converter = AVAudioConverter(from: format, to: target) else {
            throw hearingError("the microphone's format cannot be converted")
        }
        self.converter = converter
        input.installTap(onBus: 0, bufferSize: 4_096, format: format) { [weak self] buffer, _ in
            self?.append(buffer)
        }
        engine.prepare()
        do {
            try engine.start()
        } catch {
            input.removeTap(onBus: 0)
            throw error
        }
        running = true
    }

    private func append(_ buffer: AVAudioPCMBuffer) {
        guard let converter = converter else { return }
        let ratio = target.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 32
        guard let out = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: capacity) else { return }
        var given = false
        var error: NSError?
        converter.convert(to: out, error: &error) { _, status in
            if given {
                status.pointee = .noDataNow
                return nil
            }
            given = true
            status.pointee = .haveData
            return buffer
        }
        guard error == nil, let data = out.floatChannelData else { return }
        lock.lock()
        defer { lock.unlock() }
        let room = max(0, most - samples.count)
        let count = min(Int(out.frameLength), room)
        samples.append(contentsOf: UnsafeBufferPointer(start: data[0], count: count))
    }

    /// Stops capture and hands over what it took.
    func stop() -> [Float] {
        if running {
            engine.inputNode.removeTap(onBus: 0)
            engine.stop()
            running = false
        }
        lock.lock()
        defer { lock.unlock() }
        let taken = samples
        samples = []
        return taken
    }
}

/// 1 when every Parakeet v3 model is in `directory`, 0 otherwise.
@_cdecl("fluidaudio_asr_models_exist_in")
public func fluidaudio_asr_models_exist_in(_ directory: UnsafePointer<CChar>?) -> Int32 {
    guard let directory = directory else { return 0 }
    let url = URL(fileURLWithPath: String(cString: directory), isDirectory: true)
    return FluidAudioBridgeInternal.asrModelsExist(in: url) ? 1 : 0
}

/// Loads Parakeet v3 from `directory`, downloading what is missing there only
/// when `download` is not 0. On failure returns -1 and writes why into
/// `errorOut`.
@_cdecl("fluidaudio_initialize_asr_in")
public func fluidaudio_initialize_asr_in(
    _ ptr: UnsafeMutableRawPointer?,
    _ directory: UnsafePointer<CChar>?,
    _ download: Int32,
    _ errorOut: UnsafeMutablePointer<CChar>?,
    _ errorLen: UInt
) -> Int32 {
    guard let ptr = ptr, let directory = directory else {
        writeHearingError("no bridge or no model folder", errorOut, errorLen)
        return -1
    }
    let bridge = Unmanaged<FluidAudioBridgeInternal>.fromOpaque(ptr).takeUnretainedValue()
    let url = URL(fileURLWithPath: String(cString: directory), isDirectory: true)
    do {
        try bridge.initializeAsr(in: url, download: download != 0)
        return 0
    } catch {
        writeHearingError(error.localizedDescription, errorOut, errorLen)
        return -1
    }
}

/// Whether the app may use the microphone, as `AVCaptureDevice` says,
/// without asking: 0 not asked yet, 1 restricted, 2 denied, 3 allowed.
@_cdecl("fluidaudio_microphone_permission")
public func fluidaudio_microphone_permission() -> Int32 {
    switch AVCaptureDevice.authorizationStatus(for: .audio) {
    case .notDetermined: return 0
    case .restricted: return 1
    case .denied: return 2
    case .authorized: return 3
    @unknown default: return 2
    }
}

/// Starts capturing the microphone at 16 kHz mono, keeping at most `most`
/// samples. macOS asks the user for permission the first time. On failure
/// returns -1 and writes why into `error`.
@_cdecl("fluidaudio_microphone_start")
public func fluidaudio_microphone_start(
    _ ptr: UnsafeMutableRawPointer?,
    _ most: UInt,
    _ errorOut: UnsafeMutablePointer<CChar>?,
    _ errorLen: UInt
) -> Int32 {
    guard let ptr = ptr else {
        writeHearingError("no bridge", errorOut, errorLen)
        return -1
    }
    let bridge = Unmanaged<FluidAudioBridgeInternal>.fromOpaque(ptr).takeUnretainedValue()
    do {
        try bridge.startMicrophone(most: Int(most))
        return 0
    } catch {
        writeHearingError(error.localizedDescription, errorOut, errorLen)
        return -1
    }
}

/// Stops capture and hands over what it took: `count` samples at `out`,
/// which `fluidaudio_microphone_free_samples` frees. `out` is null when none.
@_cdecl("fluidaudio_microphone_stop")
public func fluidaudio_microphone_stop(
    _ ptr: UnsafeMutableRawPointer?,
    _ out: UnsafeMutablePointer<UnsafeMutablePointer<Float>?>?,
    _ count: UnsafeMutablePointer<UInt>?
) {
    out?.pointee = nil
    count?.pointee = 0
    guard let ptr = ptr else { return }
    let bridge = Unmanaged<FluidAudioBridgeInternal>.fromOpaque(ptr).takeUnretainedValue()
    let samples = bridge.stopMicrophone()
    guard !samples.isEmpty else { return }
    let buffer = UnsafeMutablePointer<Float>.allocate(capacity: samples.count)
    buffer.initialize(from: samples, count: samples.count)
    out?.pointee = buffer
    count?.pointee = UInt(samples.count)
}

/// Frees what `fluidaudio_microphone_stop` handed over.
@_cdecl("fluidaudio_microphone_free_samples")
public func fluidaudio_microphone_free_samples(_ ptr: UnsafeMutablePointer<Float>?) {
    ptr?.deallocate()
}
