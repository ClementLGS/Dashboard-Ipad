import AVFoundation
import Speech
import UIKit

/// Écoute une phrase en français : "part" au fil de l'eau, "lvl" (volume de 0 à 1, dix fois par seconde), puis
/// "final" quand la personne se tait (ou "" après 14 s sans un mot). "err" si le micro est indisponible.
/// Le micro reste ouvert entre deux phrases d'une même conversation : la reprise est immédiate et les premiers
/// mots ne sont pas perdus. Il se coupe avec cancel(), quand l'appli passe derrière, ou 25 s après la dernière phrase.
/// Le démarrage et l'arrêt du son se font hors du fil principal, pour ne pas bloquer l'affichage.
final class SpeechListener {
    private let recognizer = SFSpeechRecognizer(locale: Locale(identifier: "fr-FR"))
    private let audio = DispatchQueue(label: "tdb.speech")

    // fil principal
    private var send: ((String, String) -> Void)?
    private var task: SFSpeechRecognitionTask?
    private var check: Timer?, warm: Timer?
    private var session = 0
    private var text = ""
    private var began = Date(), lastPart = Date()

    // file « audio »
    private let engine = AVAudioEngine()
    private var running = false

    // partagé avec le fil du micro, protégé par le verrou
    private let lock = NSLock()
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var preroll: [AVAudioPCMBuffer] = []
    private var lastLoud = Date(), lastLevel = Date.distantPast
    private var floor: Float = 0.003

    init() {
        let nc = NotificationCenter.default
        nc.addObserver(forName: UIApplication.willResignActiveNotification, object: nil, queue: .main) { [weak self] _ in self?.stopAll() }
        nc.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main) { [weak self] _ in
            guard let self = self else { return }
            // Le micro a changé (casque, appel…) : on termine la phrase ; la prochaine rouvrira le son proprement.
            if self.send != nil { self.finish() }
            self.audio.async { self.engineOff(deactivate: false) }
        }
    }

    func start(_ send: @escaping (String, String) -> Void) {
        DispatchQueue.main.async {
            self.endTurn()
            let me = self.session
            self.send = send
            if SFSpeechRecognizer.authorizationStatus() == .authorized, AVAudioSession.sharedInstance().recordPermission == .granted {
                self.record(me)
                return
            }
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

    /// `done` est appelé une fois le micro vraiment rendu (l'écoute de « Claude » peut alors le reprendre).
    func cancel(_ done: (() -> Void)? = nil) { DispatchQueue.main.async { self.stopAll(done) } }

    /// La synthèse vocale va parler : rend le micro tout de suite, sans couper la session audio.
    func yieldToVoice() {
        endTurn()
        warm?.invalidate(); warm = nil
        audio.sync { self.engineOff(deactivate: false) }
    }

    private func record(_ me: Int) {
        guard let rec = recognizer, rec.isAvailable else {
            fail("La reconnaissance vocale n'est pas disponible (Internet ?).")
            return
        }
        warm?.invalidate(); warm = nil
        let req = SFSpeechAudioBufferRecognitionRequest()
        req.shouldReportPartialResults = true
        req.contextualStrings = ["Claude", "clim", "Lego", "LED"]
        audio.async {
            do { try self.engineOn() } catch {
                let why = error.localizedDescription
                DispatchQueue.main.async { if me == self.session { self.fail("Le micro n'a pas démarré : \(why)") } }
                return
            }
            DispatchQueue.main.async {
                guard me == self.session else { return }
                self.lock.lock()
                self.preroll.forEach { req.append($0) }
                self.preroll = []
                self.request = req
                self.lastLoud = Date()
                self.lock.unlock()
                self.began = Date()
                self.lastPart = Date()
                self.task = rec.recognitionTask(with: req) { [weak self] result, error in
                    DispatchQueue.main.async {
                        guard let self = self, me == self.session else { return }
                        if let r = result {
                            let t = r.bestTranscription.formattedString
                            if t != self.text, !t.isEmpty {
                                self.text = t
                                self.lastPart = Date()
                                self.send?("part", t)
                            }
                            if r.isFinal { self.finish(); return }
                        }
                        if error != nil { self.finish() }
                    }
                }
                self.check = Timer.scheduledTimer(withTimeInterval: 0.15, repeats: true) { [weak self] _ in self?.watch() }
            }
        }
    }

    /// Fin de phrase : plus de nouveau mot ET plus de voix depuis un instant ; dans le bruit, seuls les mots comptent.
    private func watch() {
        let now = Date()
        if text.isEmpty {
            if now.timeIntervalSince(began) > 14 { finish() }
            return
        }
        lock.lock()
        let quiet = now.timeIntervalSince(lastLoud)
        lock.unlock()
        let still = now.timeIntervalSince(lastPart)
        if (still > 1.0 && quiet > 1.0) || still > 1.8 || now.timeIntervalSince(began) > 45 { finish() }
    }

    private func finish() {
        let t = text, s = send
        endTurn()
        warm?.invalidate()
        warm = Timer.scheduledTimer(withTimeInterval: 25, repeats: false) { [weak self] _ in self?.stopAll() }
        s?("final", t)
    }

    private func fail(_ message: String) {
        let s = send
        stopAll { s?("err", message) }
    }

    /// Termine la phrase en cours, micro toujours ouvert.
    private func endTurn() {
        session += 1
        check?.invalidate(); check = nil
        lock.lock()
        let old = request
        request = nil
        preroll = []
        lock.unlock()
        old?.endAudio()
        task?.cancel(); task = nil
        send = nil
        text = ""
    }

    private func stopAll(_ done: (() -> Void)? = nil) {
        endTurn()
        warm?.invalidate(); warm = nil
        audio.async {
            self.engineOff(deactivate: true)
            if let done = done { DispatchQueue.main.async(execute: done) }
        }
    }

    // MARK: - son (file « audio »)

    private func engineOn() throws {
        if running && engine.isRunning { return }
        engineOff(deactivate: false)
        let s = AVAudioSession.sharedInstance()
        try s.setCategory(.record, mode: .measurement, options: .duckOthers)
        try s.setActive(true, options: .notifyOthersOnDeactivation)
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else {
            throw NSError(domain: "tdb", code: 1, userInfo: [NSLocalizedDescriptionKey: "aucun micro utilisable"])
        }
        input.installTap(onBus: 0, bufferSize: 2048, format: format) { [weak self] buffer, _ in self?.hear(buffer) }
        running = true
        engine.prepare()
        do { try engine.start() } catch { engineOff(deactivate: true); throw error }
    }

    private func engineOff(deactivate: Bool) {
        guard running else { return }
        running = false
        if engine.isRunning { engine.stop() }
        engine.inputNode.removeTap(onBus: 0)
        if deactivate { try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation) }
    }

    /// Fil du micro : transmet le son, mesure le volume.
    private func hear(_ buffer: AVAudioPCMBuffer) {
        let rms = WakeListener.rms(buffer), now = Date()
        lock.lock()
        if rms > max(floor * 2.5, 0.005) { lastLoud = now; floor = floor * 0.998 + rms * 0.002 } else { floor = floor * 0.95 + rms * 0.05 }
        let req = request
        if req == nil {
            // Entre deux phrases : garde la dernière demi-seconde environ.
            if let c = WakeListener.copy(buffer) { preroll.append(c) }
            if preroll.count > 12 { preroll.removeFirst() }
        }
        let tell = req != nil && now.timeIntervalSince(lastLevel) > 0.1
        if tell { lastLevel = now }
        lock.unlock()
        req?.append(buffer)
        guard tell else { return }
        let level = min(1, max(0, (20 * log10(max(rms, 0.00001)) + 52) / 34))
        DispatchQueue.main.async { self.send?("lvl", String(format: "%.2f", level)) }
    }
}
