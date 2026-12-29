import AVFoundation
import Speech

/// Écoute une phrase en français : envoie la transcription au fil de l'eau ("part"), puis "final"
/// après 1,6 s de silence (ou 8 s sans rien entendre, 30 s au maximum). "err" si le micro est indisponible.
final class SpeechListener {
    private let recognizer = SFSpeechRecognizer(locale: Locale(identifier: "fr-FR"))
    private let engine = AVAudioEngine()
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?
    private var silence: Timer?
    private var limit: Timer?
    private var text = ""
    private var send: ((String, String) -> Void)?
    private var session = 0

    func start(_ send: @escaping (String, String) -> Void) {
        DispatchQueue.main.async {
            self.stopAll()
            let me = self.session
            self.send = send
            SFSpeechRecognizer.requestAuthorization { status in
                AVAudioSession.sharedInstance().requestRecordPermission { micOk in
                    DispatchQueue.main.async {
                        guard me == self.session else { return }
                        if status != .authorized || !micOk {
                            self.fail("Autorise le micro et la reconnaissance vocale dans Réglages > Tableau de bord.")
                            return
                        }
                        self.record(me)
                    }
                }
            }
        }
    }

    func cancel() {
        DispatchQueue.main.async { self.stopAll() }
    }

    private func record(_ me: Int) {
        guard let rec = recognizer, rec.isAvailable else {
            fail("La reconnaissance vocale n'est pas disponible (Internet ?).")
            return
        }
        do {
            let audio = AVAudioSession.sharedInstance()
            try audio.setCategory(.record, mode: .measurement, options: .duckOthers)
            try audio.setActive(true, options: .notifyOthersOnDeactivation)
            let req = SFSpeechAudioBufferRecognitionRequest()
            req.shouldReportPartialResults = true
            request = req
            let input = engine.inputNode
            let format = input.outputFormat(forBus: 0)
            guard format.sampleRate > 0, format.channelCount > 0 else { fail("Aucun micro utilisable."); return }
            input.installTap(onBus: 0, bufferSize: 1024, format: format) { buffer, _ in req.append(buffer) }
            engine.prepare()
            try engine.start()
            task = rec.recognitionTask(with: req) { result, error in
                DispatchQueue.main.async {
                    guard me == self.session else { return }
                    if let r = result {
                        self.text = r.bestTranscription.formattedString
                        self.send?("part", self.text)
                        if r.isFinal { self.finish(); return }
                        self.wait(1.6)
                    }
                    if error != nil { self.finish() }
                }
            }
            wait(8)
            limit = Timer.scheduledTimer(withTimeInterval: 30, repeats: false) { [weak self] _ in self?.finish() }
        } catch {
            fail("Le micro n'a pas démarré : \(error.localizedDescription)")
        }
    }

    private func wait(_ seconds: TimeInterval) {
        silence?.invalidate()
        silence = Timer.scheduledTimer(withTimeInterval: seconds, repeats: false) { [weak self] _ in self?.finish() }
    }

    private func finish() {
        let t = text, s = send
        stopAll()
        s?("final", t)
    }

    private func fail(_ message: String) {
        let s = send
        stopAll()
        s?("err", message)
    }

    private func stopAll() {
        session += 1
        silence?.invalidate(); silence = nil
        limit?.invalidate(); limit = nil
        if engine.isRunning { engine.stop() }
        engine.inputNode.removeTap(onBus: 0)
        request?.endAudio(); request = nil
        task?.cancel(); task = nil
        send = nil
        text = ""
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }
}
