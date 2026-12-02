import Foundation
import AudioToolbox
import CoreAudio
import AVFoundation
import AppKit

/// Records the default input device (the iMac microphone), mono, with echo cancellation where possible.
/// The MacBook side converts the sample rate.
final class MicCapture {
    /// Interleaved Float32 (mono), called on the audio IO thread.
    var onAudio: ((UnsafePointer<Float>, Int, Int, Double) -> Void)?

    private var unit: AudioUnit?
    private var sampleRate: Double = 48_000
    private let capacity = 8_192
    private let buffer: UnsafeMutablePointer<Float>

    init() {
        buffer = .allocate(capacity: capacity)
        buffer.initialize(repeating: 0, count: capacity)
    }

    deinit {
        stop()
        buffer.deallocate()
    }

    var isRunning: Bool { unit != nil }

    /// True while the running capture removes echo (voice processing); false for the plain fallback.
    private(set) var removesEcho = false

    /// Starts with Apple's voice processing (echo cancellation as in FaceTime); falls back to the plain microphone.
    func start() throws {
        stop()
        guard CA.defaultInputDevice != nil else { throw DDError("No microphone found") }
        do {
            unit = try makeUnit(voiceProcessing: true)
            removesEcho = true
        } catch {
            ddLog.error("mic: voice processing unavailable (\(error.localizedDescription, privacy: .public)), recording without echo cancellation")
            unit = try makeUnit(voiceProcessing: false)
            removesEcho = false
        }
    }

    /// Voice processing hears everything this Mac plays (the MacBook's sound included, from another output
    /// unit or app) and takes it out of the microphone signal. Without it the call app on the MacBook must
    /// cancel the echo itself, which fails: the sound crosses the network twice and two clocks, so its delay keeps shifting.
    private func makeUnit(voiceProcessing: Bool) throws -> AudioUnit {
        guard let device = CA.defaultInputDevice else { throw DDError("No microphone found") }

        var desc = AudioComponentDescription(componentType: kAudioUnitType_Output,
                                             componentSubType: voiceProcessing ? kAudioUnitSubType_VoiceProcessingIO : kAudioUnitSubType_HALOutput,
                                             componentManufacturer: kAudioUnitManufacturer_Apple, componentFlags: 0, componentFlagsMask: 0)
        guard let component = AudioComponentFindNext(nil, &desc) else { throw DDError("No audio input available") }
        var created: AudioUnit?
        try CA.check(AudioComponentInstanceNew(component, &created), "open microphone")
        guard let unit = created else { throw DDError("Could not open microphone") }

        do {
            var on: UInt32 = 1, off: UInt32 = 0
            let u32 = UInt32(MemoryLayout<UInt32>.size)
            let formatSize = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
            try CA.check(AudioUnitSetProperty(unit, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Input, 1, &on, u32), "enable input")
            try CA.check(AudioUnitSetProperty(unit, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Output, 0, &off, u32), "disable output")

            if voiceProcessing {
                // Uses the default input device. Mono 48 kHz out (it converts); level as the room gives it,
                // the call app runs its own gain control.
                sampleRate = 48_000
                // Not worth losing echo cancellation over: with gain control left on, the level just varies more.
                let agc = AudioUnitSetProperty(unit, kAUVoiceIOProperty_VoiceProcessingEnableAGC, kAudioUnitScope_Global, 0, &off, u32)
                if agc != noErr { ddLog.error("mic: could not turn off gain control (\(CA.fourCC(agc), privacy: .public))") }
                // Don't turn down the MacBook's sound (or anything else) while the microphone runs.
                var ducking = AUVoiceIOOtherAudioDuckingConfiguration(mEnableAdvancedDucking: false, mDuckingLevel: .min)
                let duck = AudioUnitSetProperty(unit, kAUVoiceIOProperty_OtherAudioDuckingConfiguration, kAudioUnitScope_Global, 0,
                                                &ducking, UInt32(MemoryLayout<AUVoiceIOOtherAudioDuckingConfiguration>.size))
                if duck != noErr { ddLog.error("mic: could not lower ducking (\(CA.fourCC(duck), privacy: .public))") }
                // The unused output side still needs a format, or initializing fails (-10875).
                var outFormat = Self.floatFormat(sampleRate, channels: 2)
                try CA.check(AudioUnitSetProperty(unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 0, &outFormat, formatSize),
                             "set output format")
            } else {
                var deviceID = device
                try CA.check(AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0,
                                                  &deviceID, UInt32(MemoryLayout<AudioObjectID>.size)), "select microphone")
                // AUHAL cannot resample on the input side: use the device's rate.
                var deviceFormat = AudioStreamBasicDescription()
                var size = formatSize
                try CA.check(AudioUnitGetProperty(unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 1, &deviceFormat, &size), "read microphone format")
                sampleRate = deviceFormat.mSampleRate > 0 ? deviceFormat.mSampleRate : 48_000
            }
            var format = Self.floatFormat(sampleRate, channels: 1)
            try CA.check(AudioUnitSetProperty(unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, 1, &format, formatSize),
                         "set microphone format")

            var frames: UInt32 = 256   // voice processing works in 10 ms blocks and keeps its own size
            AudioUnitSetProperty(unit, kAudioDevicePropertyBufferFrameSize, kAudioUnitScope_Global, 0, &frames, u32)

            var callback = AURenderCallbackStruct(inputProc: MicCapture.inputCallback,
                                                  inputProcRefCon: Unmanaged.passUnretained(self).toOpaque())
            try CA.check(AudioUnitSetProperty(unit, kAudioOutputUnitProperty_SetInputCallback, kAudioUnitScope_Global, 0,
                                              &callback, UInt32(MemoryLayout<AURenderCallbackStruct>.size)), "set microphone callback")
            try CA.check(AudioUnitInitialize(unit), "initialize microphone")
            try CA.check(AudioOutputUnitStart(unit), "start microphone")
        } catch {
            AudioUnitUninitialize(unit)
            AudioComponentInstanceDispose(unit)
            throw error
        }
        return unit
    }

    private static func floatFormat(_ rate: Double, channels: UInt32) -> AudioStreamBasicDescription {
        AudioStreamBasicDescription(
            mSampleRate: rate, mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 4 * channels, mFramesPerPacket: 1, mBytesPerFrame: 4 * channels,
            mChannelsPerFrame: channels, mBitsPerChannel: 32, mReserved: 0)
    }

    func stop() {
        removesEcho = false
        guard let unit else { return }
        self.unit = nil
        AudioOutputUnitStop(unit)
        AudioUnitUninitialize(unit)
        AudioComponentInstanceDispose(unit)
    }

    private static let inputCallback: AURenderCallback = { refCon, flags, timeStamp, bus, frames, _ in
        let capture = Unmanaged<MicCapture>.fromOpaque(refCon).takeUnretainedValue()
        guard let unit = capture.unit, Int(frames) <= capture.capacity else { return noErr }
        var list = AudioBufferList(mNumberBuffers: 1,
                                   mBuffers: AudioBuffer(mNumberChannels: 1, mDataByteSize: frames * 4,
                                                         mData: UnsafeMutableRawPointer(capture.buffer)))
        let status = AudioUnitRender(unit, flags, timeStamp, bus, frames, &list)
        if status == noErr { capture.onAudio?(capture.buffer, Int(frames), 1, capture.sampleRate) }
        return noErr
    }
}

/// Camera / microphone permission helpers (AVFoundation TCC).
enum MediaPermissions {
    static func status(_ type: AVMediaType) -> AVAuthorizationStatus { AVCaptureDevice.authorizationStatus(for: type) }

    static func request(_ type: AVMediaType, completion: @escaping (Bool) -> Void) {
        switch status(type) {
        case .authorized: completion(true)
        case .notDetermined: AVCaptureDevice.requestAccess(for: type) { granted in DispatchQueue.main.async { completion(granted) } }
        default: completion(false)
        }
    }

    static func openSettings(_ type: AVMediaType) {
        let pane = type == .video ? "Privacy_Camera" : "Privacy_Microphone"
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)") {
            NSWorkspace.shared.open(url)
        }
    }
}
