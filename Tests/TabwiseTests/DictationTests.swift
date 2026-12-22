import AVFoundation
import XCTest
@testable import Tabwise

final class DictationTests: XCTestCase {
    func testOnlyClaudesRecordingIsTakenOver() {
        XCTAssertTrue(VoiceRecorder.isClaudes("-q --buffer 1024 -t raw -r 16000 -e signed -b 16 -c 1 -".components(separatedBy: " ")))
        XCTAssertFalse(VoiceRecorder.isClaudes(["note.wav"]))
        XCTAssertFalse(VoiceRecorder.isClaudes(["--version"]))
    }

    /// A 440 Hz tone at 48 kHz stereo comes out as the same tone at 16 kHz mono. The converter works
    /// in uneven portions, but over three seconds nothing may go missing.
    func testSoundIsConverted() throws {
        let from = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)!
        let convert = try XCTUnwrap(Dictation.converter(from: from))
        var out = Data()
        for part in 0..<31 {
            if part == 1 { out = Data() }
            let b = AVAudioPCMBuffer(pcmFormat: from, frameCapacity: 4800)!
            b.frameLength = 4800
            for c in 0..<2 { for i in 0..<4800 { b.floatChannelData![c][i] = 0.5 * sin(2 * .pi * 440 * Float(part * 4800 + i) / 48_000) } }
            out += try XCTUnwrap(convert(b))
        }
        let samples = out.withUnsafeBytes { Array($0.bindMemory(to: Int16.self)) }
        XCTAssertEqual(Double(samples.count), 48_000, accuracy: 300)
        XCTAssertGreaterThan(samples.max()!, 14_000)
        let crossings = zip(samples, samples.dropFirst()).filter { $0 < 0 && $1 >= 0 }.count
        XCTAssertEqual(Double(crossings), 1320, accuracy: 10)
    }

    func testSoundFrames() {
        var b = Live.frame(Live.soundFrame, Data([1, 2]))
        XCTAssertEqual(Live.frames(&b)?.first?.payload, Data([1, 2]))
    }
}
