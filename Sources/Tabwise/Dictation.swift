import AppKit
import AVFoundation

/// Voice mode in a session that runs on another computer. Claude there records with its own microphone, or, on a Mac
/// without one, by running `rec` (SoX). Tabwise puts its own `rec` first in Claude's PATH: it asks the Tabwise there
/// for sound, which asks the computer you're typing from, which sends its microphone over the connection it already
/// has. This is the sending end.
@MainActor
final class Dictation {
    static let shared = Dictation()

    /// What Claude asks `rec` for: raw 16-bit mono at 16 kHz.
    nonisolated static let rate = 16_000.0

    private var engine: AVAudioEngine?
    private var computer: UUID?
    private var limit: DispatchWorkItem?

    /// Another computer wants to hear you for one of its sessions (or, with nil, no longer does). It can't switch
    /// the microphone on by itself: only right after you pressed a key in that session's view here.
    func listen(_ tab: SessionTab?, computer id: UUID, output: FileHandle?) {
        guard let tab, let output else { if computer == id { stop() }; return }
        stop()
        guard NSApp.isActive, Date().timeIntervalSince(tab.terminal.lastKey) < 3 else { return }
        guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else { Microphone.shared.allow(); return }
        let engine = AVAudioEngine()
        let input = engine.inputNode
        let from = input.outputFormat(forBus: 0)
        guard from.sampleRate > 0, from.channelCount > 0, let convert = Self.converter(from: from) else { NSSound.beep(); return }
        let fd = output.fileDescriptor
        _ = fcntl(fd, F_SETNOSIGPIPE, 1)
        let queue = DispatchQueue(label: "tabwise.dictation")
        input.installTap(onBus: 0, bufferSize: 1024, format: from) { buffer, _ in
            guard let sound = convert(buffer), !sound.isEmpty else { return }
            queue.async { [output] in _ = output; Live.write(fd, Live.frame(Live.soundFrame, sound)) }
        }
        do { try engine.start() } catch { input.removeTap(onBus: 0); NSSound.beep(); return }
        self.engine = engine
        computer = id
        let limit = DispatchWorkItem { MainActor.assumeIsolated { Dictation.shared.stop() } }
        self.limit = limit
        DispatchQueue.main.asyncAfter(deadline: .now() + 600, execute: limit) // Claude's own limit
    }

    func stop() {
        limit?.cancel()
        limit = nil
        engine?.inputNode.removeTap(onBus: 0)
        engine?.stop()
        engine = nil
        computer = nil
    }

    /// Turns the microphone's sound into what Claude expects.
    nonisolated static func converter(from: AVAudioFormat) -> ((AVAudioPCMBuffer) -> Data?)? {
        guard let to = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: rate, channels: 1, interleaved: true),
              let converter = AVAudioConverter(from: from, to: to) else { return nil }
        return { buffer in
            let room = AVAudioFrameCount(Double(buffer.frameLength) * rate / from.sampleRate) + 64
            guard let out = AVAudioPCMBuffer(pcmFormat: to, frameCapacity: room) else { return nil }
            var given = false
            var error: NSError?
            converter.convert(to: out, error: &error) { _, status in
                status.pointee = given ? .noDataNow : .haveData
                defer { given = true }
                return given ? nil : buffer
            }
            guard error == nil, let samples = out.int16ChannelData else { return nil }
            return Data(bytes: samples[0], count: Int(out.frameLength) * 2)
        }
    }
}

/// `rec` as Claude runs it, in Tabwise's sessions (Resources/voice/rec → `Tabwise --live mic …`).
enum VoiceRecorder {
    static var dir: String? {
        guard let dir = Bundle.main.resourceURL?.appendingPathComponent("voice").path,
              FileManager.default.isExecutableFile(atPath: dir + "/rec") else { return nil }
        return dir
    }

    /// Claude's recording for voice mode: raw sound to its output. Anything else is meant for the real SoX.
    static func isClaudes(_ args: [String]) -> Bool { args.last == "-" && args.contains("16000") && args.contains("raw") }

    static func run(_ args: [String]) -> Never {
        let tab = ProcessInfo.processInfo.environment["TABWISE_TAB_ID"].flatMap(UUID.init(uuidString:))
        if isClaudes(args), let tab, let fd = Live.connect() {
            Live.write(fd, Live.line(Live.Request(op: "mic", tab: tab)))
            if let first = Live.readLine(fd), let answer = try? Live.decoder.decode(Live.Response.self, from: first.line), answer.error == nil {
                Live.write(1, first.rest)
                while let sound = Live.read(fd) { if !Live.write(1, sound) { break } }
                exit(0)
            }
            close(fd)
        }
        real(args)
    }

    /// The SoX installed on this Mac, if there's one.
    private static func real(_ args: [String]) -> Never {
        let own = dir.map { URL(fileURLWithPath: $0).resolvingSymlinksInPath().path }
        for d in (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":").map(String.init) {
            let path = d + "/rec"
            guard URL(fileURLWithPath: d).resolvingSymlinksInPath().path != own, !d.hasSuffix("/Contents/Resources/voice"),
                  FileManager.default.isExecutableFile(atPath: path) else { continue }
            var argv = (["rec"] + args).map { strdup($0) } + [nil]
            execv(path, &argv)
        }
        FileHandle.standardError.write(Data("rec: no microphone here, and nobody is using this session from another computer\n".utf8))
        exit(1)
    }
}
