import FluidAudio
import Foundation

// MARK: - Kokoro TTS C FFI
//
// Native Rust binding for FluidAudio's KokoroAneManager. Mirrors the ASR/diarize
// @_cdecl pattern in FluidAudioBridge.swift: recover the bridge from the opaque
// pointer, call the (synchronous) internal method, marshal the result out.

/// Emit a diagnostic to stderr. `synthesize` returns raw WAV bytes that callers
/// typically stream to stdout (see examples/kokoro.rs), so diagnostics must not
/// go to stdout or they corrupt the audio stream.
private func kokoroLog(_ message: String) {
    FileHandle.standardError.write(Data((message + "\n").utf8))
}

/// Shared body of both init entry points. `computeUnits` is the kebab-case preset
/// name `TtsComputeUnitPreset(cliValue:)` accepts (`default`, `all-ane`,
/// `cpu-and-gpu`, `cpu-only`). NULL or empty keeps the backend's empirical
/// per-stage mapping. An unrecognised value is a caller bug, so it fails rather
/// than silently synthesising on units the caller did not ask for.
private func initializeKokoro(
    _ ptr: UnsafeMutableRawPointer?,
    _ defaultVoice: UnsafePointer<CChar>?,
    _ lang: UnsafePointer<CChar>?,
    _ computeUnits: UnsafePointer<CChar>?
) -> Int32 {
    guard let ptr = ptr else { return -1 }
    let bridge = Unmanaged<FluidAudioBridgeInternal>.fromOpaque(ptr).takeUnretainedValue()
    let voice = defaultVoice.map { String(cString: $0) } ?? "af_heart"
    let langString = lang.map { String(cString: $0) } ?? ""
    let unitsString = computeUnits.map { String(cString: $0) } ?? ""

    let preset: TtsComputeUnitPreset
    if unitsString.isEmpty {
        preset = .default
    } else if let parsed = TtsComputeUnitPreset(cliValue: unitsString) {
        preset = parsed
    } else {
        kokoroLog(
            "Kokoro init error: unknown compute-units preset '\(unitsString)' "
                + "(expected one of: \(TtsComputeUnitPreset.allCases.map(\.cliValue).joined(separator: ", ")))")
        return -1
    }

    do {
        try bridge.initializeKokoro(defaultVoice: voice, lang: langString, computeUnits: preset)
        return 0
    } catch {
        kokoroLog("Kokoro init error: \(error)")
        return -1
    }
}

/// Initialize on FluidAudio's empirical per-stage compute-unit mapping.
///
/// Kept at three parameters so the existing C symbol's arity is unchanged —
/// anything linking these entry points from an older build keeps working.
@_cdecl("fluidaudio_initialize_kokoro")
public func fluidaudio_initialize_kokoro(
    _ ptr: UnsafeMutableRawPointer?,
    _ defaultVoice: UnsafePointer<CChar>?,
    _ lang: UnsafePointer<CChar>?
) -> Int32 {
    initializeKokoro(ptr, defaultVoice, lang, nil)
}

/// Same, but pins every pipeline stage to an explicit preset. See
/// `initializeKokoro` for the accepted spellings and the failure contract.
@_cdecl("fluidaudio_initialize_kokoro_with_compute_units")
public func fluidaudio_initialize_kokoro_with_compute_units(
    _ ptr: UnsafeMutableRawPointer?,
    _ defaultVoice: UnsafePointer<CChar>?,
    _ lang: UnsafePointer<CChar>?,
    _ computeUnits: UnsafePointer<CChar>?
) -> Int32 {
    initializeKokoro(ptr, defaultVoice, lang, computeUnits)
}

/// Synthesize `text` with `voice` at `speed`; returns a complete WAV byte buffer
/// (24 kHz mono 16-bit PCM (i16), peak-normalized) via `outBytes`/`outLen`. The caller owns the buffer and must
/// free it with `fluidaudio_kokoro_free_bytes`.
@_cdecl("fluidaudio_kokoro_synthesize")
public func fluidaudio_kokoro_synthesize(
    _ ptr: UnsafeMutableRawPointer?,
    _ text: UnsafePointer<CChar>?,
    _ voice: UnsafePointer<CChar>?,
    _ speed: Float,
    _ outBytes: UnsafeMutablePointer<UnsafeMutablePointer<UInt8>?>?,
    _ outLen: UnsafeMutablePointer<UInt>?
) -> Int32 {
    // Both output pointers are required: without them the caller can neither
    // receive the buffer nor its length, and allocating anyway would leak.
    guard let ptr = ptr, let text = text, let outBytes = outBytes, let outLen = outLen else {
        return -1
    }
    outBytes.pointee = nil
    outLen.pointee = 0
    let bridge = Unmanaged<FluidAudioBridgeInternal>.fromOpaque(ptr).takeUnretainedValue()
    let textString = String(cString: text)
    let voiceString = voice.map { String(cString: $0) } ?? "af_heart"
    do {
        let data = try bridge.synthesizeKokoro(text: textString, voice: voiceString, speed: speed)
        let count = data.count
        let buf = UnsafeMutablePointer<UInt8>.allocate(capacity: count)
        data.copyBytes(to: buf, count: count)
        outBytes.pointee = buf
        outLen.pointee = UInt(count)
        return 0
    } catch {
        kokoroLog("Kokoro synthesize error: \(error)")
        return -1
    }
}

@_cdecl("fluidaudio_kokoro_free_bytes")
public func fluidaudio_kokoro_free_bytes(_ p: UnsafeMutablePointer<UInt8>?) {
    p?.deallocate()
}

@_cdecl("fluidaudio_is_kokoro_available")
public func fluidaudio_is_kokoro_available(_ ptr: UnsafeMutableRawPointer?) -> Int32 {
    guard let ptr = ptr else { return 0 }
    let bridge = Unmanaged<FluidAudioBridgeInternal>.fromOpaque(ptr).takeUnretainedValue()
    return bridge.isKokoroAvailable() ? 1 : 0
}

// MARK: - Kokoro with a model folder, errors and samples

/// Writes `message` into `out`, which has room for `len` bytes, cut to fit and
/// NUL-terminated.
private func writeError(_ message: String, _ out: UnsafeMutablePointer<CChar>?, _ len: UInt) {
    guard let out = out, len > 0 else { return }
    let bytes = Array(message.utf8.prefix(Int(len) - 1))
    for (i, byte) in bytes.enumerated() {
        out[i] = CChar(bitPattern: byte)
    }
    out[bytes.count] = 0
}

/// Initialize Kokoro with its models in `directory`, downloading any that are
/// missing there. On failure returns -1 and writes why into `error`.
/// `computeUnits` is as for `fluidaudio_initialize_kokoro_with_compute_units`.
@_cdecl("fluidaudio_initialize_kokoro_in")
public func fluidaudio_initialize_kokoro_in(
    _ ptr: UnsafeMutableRawPointer?,
    _ directory: UnsafePointer<CChar>?,
    _ defaultVoice: UnsafePointer<CChar>?,
    _ lang: UnsafePointer<CChar>?,
    _ computeUnits: UnsafePointer<CChar>?,
    _ error: UnsafeMutablePointer<CChar>?,
    _ errorLen: UInt
) -> Int32 {
    guard let ptr = ptr, let directory = directory else {
        writeError("no bridge or no model folder", error, errorLen)
        return -1
    }
    let bridge = Unmanaged<FluidAudioBridgeInternal>.fromOpaque(ptr).takeUnretainedValue()
    let voice = defaultVoice.map { String(cString: $0) } ?? "af_heart"
    let langString = lang.map { String(cString: $0) } ?? ""
    let unitsString = computeUnits.map { String(cString: $0) } ?? ""
    let preset: TtsComputeUnitPreset
    if unitsString.isEmpty {
        preset = .default
    } else if let parsed = TtsComputeUnitPreset(cliValue: unitsString) {
        preset = parsed
    } else {
        writeError("unknown compute-units preset '\(unitsString)'", error, errorLen)
        return -1
    }
    let url = URL(fileURLWithPath: String(cString: directory), isDirectory: true)
    do {
        try bridge.initializeKokoro(
            defaultVoice: voice, lang: langString, computeUnits: preset, directory: url)
        return 0
    } catch let failure {
        writeError("\(failure)", error, errorLen)
        return -1
    }
}

/// Synthesize `text` with `voice` at `speed` into 24 kHz mono 16-bit samples,
/// handed over through `outSamples` and `outCount`. The caller frees them with
/// `fluidaudio_kokoro_free_samples`. On failure returns -1, hands over nothing
/// and writes why into `error`.
@_cdecl("fluidaudio_kokoro_synthesize_samples")
public func fluidaudio_kokoro_synthesize_samples(
    _ ptr: UnsafeMutableRawPointer?,
    _ text: UnsafePointer<CChar>?,
    _ voice: UnsafePointer<CChar>?,
    _ speed: Float,
    _ outSamples: UnsafeMutablePointer<UnsafeMutablePointer<Int16>?>?,
    _ outCount: UnsafeMutablePointer<UInt>?,
    _ error: UnsafeMutablePointer<CChar>?,
    _ errorLen: UInt
) -> Int32 {
    guard let ptr = ptr, let text = text, let outSamples = outSamples, let outCount = outCount else {
        writeError("a required argument is missing", error, errorLen)
        return -1
    }
    outSamples.pointee = nil
    outCount.pointee = 0
    let bridge = Unmanaged<FluidAudioBridgeInternal>.fromOpaque(ptr).takeUnretainedValue()
    let voiceString = voice.map { String(cString: $0) } ?? "af_heart"
    do {
        let samples = try bridge.synthesizeKokoroSamples(
            text: String(cString: text), voice: voiceString, speed: speed)
        guard !samples.isEmpty else {
            writeError("Kokoro returned no audio", error, errorLen)
            return -1
        }
        let buffer = UnsafeMutablePointer<Int16>.allocate(capacity: samples.count)
        for (i, sample) in samples.enumerated() {
            buffer[i] = Int16((max(-1, min(1, sample)) * 32767).rounded())
        }
        outSamples.pointee = buffer
        outCount.pointee = UInt(samples.count)
        return 0
    } catch let failure {
        writeError("\(failure)", error, errorLen)
        return -1
    }
}

/// Frees samples from `fluidaudio_kokoro_synthesize_samples`.
@_cdecl("fluidaudio_kokoro_free_samples")
public func fluidaudio_kokoro_free_samples(_ p: UnsafeMutablePointer<Int16>?) {
    p?.deallocate()
}
