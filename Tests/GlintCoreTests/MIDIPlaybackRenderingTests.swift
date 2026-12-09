import Testing
import AVFAudio
import AudioToolbox
import Foundation

/// Hardware-independent evidence for the preview instrument choice. These probes bypass AVAudioEngine
/// and render Apple's DLS music device offline, so they remain valid on VMs with no default output device.
@Suite("DLS MIDI rendering behavior", .serialized)
struct MIDIPlaybackRenderingTests {
    private struct RawMIDIEvent {
        let frame: Int
        let status: UInt8
        let channel: UInt8
        let data1: UInt8
        let data2: UInt8
    }

    @Test("Apple DLSSynth renders distinct programs and honors volume, pitch bend, and channel 10 percussion")
    func dlsPerformanceEventsAreAudible() throws {
        _ = render(events: noteEvents(program: 0), seconds: 0.05) // warm the shared component cache before measurements
        let piano = render(events: noteEvents(program: 0))
        let violin = render(events: noteEvents(program: 40))
        let muted = render(events: noteEvents(program: 0, preEvents: [RawMIDIEvent(frame: 0, status: 0xB0, channel: 0, data1: 7, data2: 0)]))
        let halfVolume = render(events: noteEvents(program: 0, preEvents: [RawMIDIEvent(frame: 0, status: 0xB0, channel: 0, data1: 7, data2: 32)]))
        let bent = render(events: noteEvents(program: 0, preEvents: [RawMIDIEvent(frame: 2_205, status: 0xE0, channel: 0, data1: 0x7F, data2: 0x7F)]))
        let percussion = render(events: noteEvents(program: 0, channel: 9, pitch: 36))
        let bankedPiano = render(events: noteEvents(program: 0, preEvents: [RawMIDIEvent(frame: 0, status: 0xB0, channel: 0, data1: 0, data2: 127)]))
        let explicitDefaultReverb = render(events: noteEvents(program: 0, preEvents: [RawMIDIEvent(frame: 0, status: 0xB0, channel: 0, data1: 91, data2: 40)]))
        let raisedReverb = render(events: noteEvents(program: 0, preEvents: [RawMIDIEvent(frame: 0, status: 0xB0, channel: 0, data1: 91, data2: 127)]))
        let cutoffThenReset = render(events: noteEvents(program: 0, preEvents: [
            RawMIDIEvent(frame: 0, status: 0xB0, channel: 0, data1: 74, data2: 127),
            RawMIDIEvent(frame: 0, status: 0xB0, channel: 0, data1: 121, data2: 0)
        ]))
        let sustained = render(events: [
            RawMIDIEvent(frame: 0, status: 0xB0, channel: 0, data1: 64, data2: 127),
            RawMIDIEvent(frame: 0, status: 0x90, channel: 0, data1: 60, data2: 100),
            RawMIDIEvent(frame: 11_025, status: 0x80, channel: 0, data1: 60, data2: 0)
        ])
        let sustainReleased = render(events: [
            RawMIDIEvent(frame: 0, status: 0xB0, channel: 0, data1: 64, data2: 127),
            RawMIDIEvent(frame: 0, status: 0x90, channel: 0, data1: 60, data2: 100),
            RawMIDIEvent(frame: 11_025, status: 0x80, channel: 0, data1: 60, data2: 0),
            RawMIDIEvent(frame: 22_050, status: 0xB0, channel: 0, data1: 64, data2: 0)
        ])
        let allNotesOffSustained = render(events: [
            RawMIDIEvent(frame: 0, status: 0xB0, channel: 0, data1: 64, data2: 127),
            RawMIDIEvent(frame: 0, status: 0x90, channel: 0, data1: 60, data2: 100),
            RawMIDIEvent(frame: 11_025, status: 0xB0, channel: 0, data1: 123, data2: 0)
        ])
        let allSoundOffSustained = render(events: [
            RawMIDIEvent(frame: 0, status: 0xB0, channel: 0, data1: 64, data2: 127),
            RawMIDIEvent(frame: 0, status: 0x90, channel: 0, data1: 60, data2: 100),
            RawMIDIEvent(frame: 11_025, status: 0xB0, channel: 0, data1: 120, data2: 0)
        ])
        var crossChannelEvents = noteEvents(program: 0)
        crossChannelEvents.insert(RawMIDIEvent(frame: 0, status: 0xC0, channel: 1, data1: 40, data2: 0), at: 0)
        let crossChannel = render(events: crossChannelEvents)

        let base = rms(piano)
        #expect(base > 0.005)
        #expect(normalizedPeakDifference(piano, violin) > 0.5)
        #expect(normalizedPeakDifference(piano, bankedPiano) > 0.5)
        #expect(rms(muted) < base * 0.01)
        #expect(rms(halfVolume) > rms(muted))
        #expect(rms(halfVolume) < base * 0.5)
        #expect(normalizedPeakDifference(piano, bent) > 0.5)
        #expect(normalizedPeakDifference(piano, crossChannel) < 0.05)
        #expect(rms(percussion) > 0.005)
        // These two probes pin the reset defaults used by MIDIPlayer: a fresh DLS channel has
        // reverb send 40, while CC121 resets performance/sound controllers such as cutoff.
        #expect(normalizedPeakDifference(piano, explicitDefaultReverb) < 0.05)
        #expect(normalizedPeakDifference(piano, raisedReverb) > 0.5)
        #expect(normalizedPeakDifference(piano, cutoffThenReset) < 0.05)
        #expect(normalizedPeakDifference(sustained, sustainReleased) > 0.5)
        #expect(normalizedPeakDifference(sustained, allNotesOffSustained) < 0.05)
        #expect(normalizedPeakDifference(sustained, allSoundOffSustained) > 0.5)
    }

    private func noteEvents(program: UInt8, channel: UInt8 = 0, pitch: UInt8 = 60,
                            preEvents: [RawMIDIEvent] = []) -> [RawMIDIEvent] {
        preEvents + [
            RawMIDIEvent(frame: 0, status: 0xC0, channel: channel, data1: program, data2: 0),
            RawMIDIEvent(frame: 2_205, status: 0x90, channel: channel, data1: pitch, data2: 100),
            RawMIDIEvent(frame: 26_460, status: 0x80, channel: channel, data1: pitch, data2: 0)
        ]
    }

    private func render(events input: [RawMIDIEvent], seconds: TimeInterval = 1.0) -> [Float] {
        var description = AudioComponentDescription(
            componentType: kAudioUnitType_MusicDevice,
            componentSubType: kAudioUnitSubType_DLSSynth,
            componentManufacturer: kAudioUnitManufacturer_Apple,
            componentFlags: 0,
            componentFlagsMask: 0
        )
        guard let component = AudioComponentFindNext(nil, &description) else { return [] }
        var instance: AudioComponentInstance?
        guard AudioComponentInstanceNew(component, &instance) == noErr, let audioUnit = instance else { return [] }
        defer { AudioComponentInstanceDispose(audioUnit) }
        let sampleRate = 44_100.0
        let totalFrames = Int(sampleRate * seconds)
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, channels: 2, interleaved: false)!
        var streamFormat = format.streamDescription.pointee
        AudioUnitSetProperty(audioUnit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, 0,
                             &streamFormat, UInt32(MemoryLayout<AudioStreamBasicDescription>.size))
        var maximumFrames = UInt32(4_096)
        AudioUnitSetProperty(audioUnit, kAudioUnitProperty_MaximumFramesPerSlice, kAudioUnitScope_Global, 0,
                             &maximumFrames, UInt32(MemoryLayout<UInt32>.size))
        AudioUnitInitialize(audioUnit)
        defer { AudioUnitUninitialize(audioUnit) }

        let events = input.sorted { $0.frame < $1.frame }
        var output = [Float](repeating: 0, count: totalFrames)
        var frame = 0
        var eventIndex = 0
        while frame < totalFrames {
            let frameCount = min(UInt32(512), UInt32(totalFrames - frame))
            let endFrame = frame + Int(frameCount)
            while eventIndex < events.count && events[eventIndex].frame < endFrame {
                let event = events[eventIndex]
                MusicDeviceMIDIEvent(audioUnit, UInt32(event.status) | UInt32(event.channel),
                                     UInt32(event.data1), UInt32(event.data2), UInt32(max(0, event.frame - frame)))
                eventIndex += 1
            }
            guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCount) else { break }
            buffer.frameLength = frameCount
            var flags = AudioUnitRenderActionFlags()
            var timestamp = AudioTimeStamp()
            timestamp.mSampleTime = Double(frame)
            timestamp.mFlags = .sampleTimeValid
            guard AudioUnitRender(audioUnit, &flags, &timestamp, 0, frameCount, buffer.mutableAudioBufferList) == noErr else { break }
            let source = buffer.floatChannelData![0]
            for index in 0..<Int(frameCount) { output[frame + index] = source[index] }
            frame = endFrame
        }
        return output
    }

    private func rms(_ samples: [Float]) -> Float {
        sqrt(samples.reduce(0) { $0 + $1 * $1 } / Float(max(1, samples.count)))
    }

    private func normalizedPeakDifference(_ lhs: [Float], _ rhs: [Float]) -> Float {
        let base = max(rms(lhs), 0.000_001)
        return (zip(lhs, rhs).map { abs($0 - $1) }.max() ?? 0) / base
    }
}
