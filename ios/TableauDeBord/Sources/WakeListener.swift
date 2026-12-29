import AVFoundation
import Speech
import UIKit

/// Écoute permanente de « Claude » (désactivée par défaut). L'iPad mini 4 ne sait pas reconnaître la
/// parole sur l'appareil : pour limiter ce qui part chez Apple, le volume est surveillé localement et
/// la reconnaissance ne démarre que quand une voix se fait entendre (500 demandes par heure au plus).
/// Événements : "wake" (« Claude » entendu), "part", "final" (la question), "err".
final class WakeListener {
    private let recognizer = SFSpeechRecognizer(locale: Locale(identifier: "fr-FR"))
    private let engine = AVAudioEngine()
    private var send: ((String, String) -> Void)?
    private var enabled = false, paused = false, running = false, tapped = false
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?
    private var silence: Timer?, limit: Timer?
    private var preroll: [AVAudioPCMBuffer] = []
    private var floor: Float = 0.003
    private var loud = 0
    private var woken = false
    private var question = ""
    private var orders = false
    private var hints = ["Claude"]
    private var ambient = ""   // phrase en cours, sans « Claude »
    private var segment = 0
    private var starts: [Date] = []

    init() {
        let nc = NotificationCenter.default
        nc.addObserver(forName: UIApplication.willResignActiveNotification, object: nil, queue: .main) { [weak self] _ in self?.halt() }
        nc.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in self?.restart() }
        nc.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] n in
            // Début d'interruption (alarme, appel) : on attend la fin pour reprendre le micro.
            let raw = (n.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt) ?? 0
            if AVAudioSession.InterruptionType(rawValue: raw) == .ended { self?.restart() }
        }
        nc.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main) { [weak self] _ in
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                guard let self = self, self.running, !self.engine.isRunning else { return }
                self.restart()
            }
        }
    }

    /// `orders` : transmet aussi à la page les phrases sans « Claude » ("heard"), pour qu'elle les compare à sa
    /// liste d'ordres. Rien n'est gardé ni envoyé. `hints` : mots à mieux reconnaître (noms des routines).
    func start(orders: Bool = false, hints: [String] = [], _ send: @escaping (String, String) -> Void) {
        DispatchQueue.main.async {
            self.orders = orders
            self.hints = ["Claude"] + hints.prefix(60)
            self.send = send
            self.enabled = true
            SFSpeechRecognizer.requestAuthorization { status in
                AVAudioSession.sharedInstance().requestRecordPermission { micOk in
                    DispatchQueue.main.async {
                        guard self.enabled else { return }
                        if status != .authorized || !micOk {
                            self.fail("Autorise le micro et la reconnaissance vocale dans Réglages > Tableau de bord.")
                            return
                        }
                        self.restart()
                    }
                }
            }
        }
    }

    func stop() { DispatchQueue.main.async { self.enabled = false; self.halt() } }
    /// Le bouton Claude prend le micro, puis le rend.
    func pause() { DispatchQueue.main.async { self.paused = true; self.halt() } }
    func resume() { DispatchQueue.main.async { self.paused = false; self.restart() } }

    private func restart() {
        halt()
        guard enabled, !paused, UIApplication.shared.applicationState == .active else { return }
        guard SFSpeechRecognizer.authorizationStatus() == .authorized else { return }
        do {
            let audio = AVAudioSession.sharedInstance()
            try audio.setCategory(.record, mode: .measurement, options: [])
            try audio.setActive(true)
            let input = engine.inputNode
            let format = input.outputFormat(forBus: 0)
            guard format.sampleRate > 0, format.channelCount > 0 else { fail("Aucun micro utilisable."); return }
            input.installTap(onBus: 0, bufferSize: 4096, format: format) { [weak self] buffer, _ in
                guard let copy = WakeListener.copy(buffer) else { return }
                DispatchQueue.main.async { self?.hear(copy) }
            }
            tapped = true
            engine.prepare()
            try engine.start()
            running = true
        } catch {
            fail("Le micro n'a pas démarré : \(error.localizedDescription)")
        }
    }

    private func halt() {
        endSegment()
        running = false
        preroll = []
        loud = 0
        guard tapped else { return }   // ne touche pas au micro tant que l'écoute n'a jamais servi
        tapped = false
        if engine.isRunning { engine.stop() }
        engine.inputNode.removeTap(onBus: 0)
    }

    private func hear(_ buffer: AVAudioPCMBuffer) {
        guard running else { return }
        if let req = request { req.append(buffer); return }
        preroll.append(buffer)
        if preroll.count > 10 { preroll.removeFirst() }
        let level = WakeListener.rms(buffer)
        if level > max(floor * 3, 0.004) {
            loud += 1
        } else {
            loud = 0
            floor = floor * 0.95 + level * 0.05
        }
        // Un bruit continu (ventilateur) finit par devenir le bruit de fond.
        if loud > 0 { floor = floor * 0.995 + level * 0.005 }
        if loud >= 2 { beginSegment() }
    }

    private func beginSegment() {
        loud = 0
        starts = starts.filter { $0.timeIntervalSinceNow > -3600 }
        guard starts.count < 500, let rec = recognizer, rec.isAvailable else { return }
        starts.append(Date())
        segment += 1
        let me = segment
        let req = SFSpeechAudioBufferRecognitionRequest()
        req.shouldReportPartialResults = true
        req.contextualStrings = hints
        preroll.forEach { req.append($0) }
        preroll = []
        request = req
        woken = false
        question = ""
        task = rec.recognitionTask(with: req) { [weak self] result, error in
            DispatchQueue.main.async {
                guard let self = self, me == self.segment else { return }
                if let r = result {
                    self.read(r.bestTranscription.formattedString)
                    if r.isFinal { self.finish(); return }
                }
                if error != nil { self.finish() }
            }
        }
        wait(2.5)
        arm(20)
    }

    private func read(_ text: String) {
        guard let q = WakeWord.question(in: text) else {
            if !woken { ambient = text; wait(1.0) }
            return
        }
        if !woken {
            woken = true
            arm(40)
            send?("wake", q)
        }
        question = q
        send?("part", q)
        wait(q.isEmpty ? 6 : 1.6)
    }

    private func wait(_ seconds: TimeInterval) {
        silence?.invalidate()
        silence = Timer.scheduledTimer(withTimeInterval: seconds, repeats: false) { [weak self] _ in self?.finish() }
    }

    private func arm(_ seconds: TimeInterval) {
        limit?.invalidate()
        limit = Timer.scheduledTimer(withTimeInterval: seconds, repeats: false) { [weak self] _ in self?.finish() }
    }

    private func finish() {
        let was = woken, q = question, other = ambient
        endSegment()
        if was { send?("final", q) } else if orders, !other.isEmpty, other.count < 60 { send?("heard", other) }
    }

    private func endSegment() {
        segment += 1
        silence?.invalidate(); silence = nil
        limit?.invalidate(); limit = nil
        request?.endAudio(); request = nil
        task?.cancel(); task = nil
        woken = false
        question = ""
        ambient = ""
    }

    private func fail(_ message: String) {
        enabled = false
        halt()
        send?("err", message)
    }

    static func copy(_ b: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        guard let c = AVAudioPCMBuffer(pcmFormat: b.format, frameCapacity: b.frameLength),
              let from = b.floatChannelData, let to = c.floatChannelData else { return nil }
        c.frameLength = b.frameLength
        for ch in 0..<Int(b.format.channelCount) { to[ch].assign(from: from[ch], count: Int(b.frameLength)) }
        return c
    }

    static func rms(_ b: AVAudioPCMBuffer) -> Float {
        guard let d = b.floatChannelData, b.frameLength > 0 else { return 0 }
        var sum: Float = 0
        for i in 0..<Int(b.frameLength) { sum += d[0][i] * d[0][i] }
        return (sum / Float(b.frameLength)).squareRoot()
    }
}
