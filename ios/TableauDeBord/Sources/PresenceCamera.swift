import AVFoundation

/// Détection de mouvement par la caméra avant, deux fois par seconde. Chaque image est réduite à une grille
/// de luminosité comparée à la précédente, puis oubliée : rien n'est enregistré ni transmis.
/// Événements : "presence" (mouvement, au plus un toutes les 3 s).
final class PresenceCamera: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate {
    private let queue = DispatchQueue(label: "tdb.presence")
    private var session: AVCaptureSession?
    private var send: ((String, String) -> Void)?
    private var last: [Int] = []
    private var lastAt = CFAbsoluteTime(0), sentAt = CFAbsoluteTime(0)

    func start(_ send: @escaping (String, String) -> Void, _ reply: @escaping (Any?, String?) -> Void) {
        AVCaptureDevice.requestAccess(for: .video) { ok in
            guard ok else { reply(nil, "Accès refusé : autorise l'appareil photo dans Réglages > Tableau de bord."); return }
            self.queue.async {
                self.send = send
                if self.session != nil { reply(["ok": true], nil); return }
                let s = AVCaptureSession()
                s.sessionPreset = .low
                let out = AVCaptureVideoDataOutput()
                out.alwaysDiscardsLateVideoFrames = true
                out.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange]
                guard let cam = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .front),
                      let input = try? AVCaptureDeviceInput(device: cam), s.canAddInput(input), s.canAddOutput(out) else {
                    reply(nil, "caméra avant indisponible")
                    return
                }
                s.addInput(input)
                s.addOutput(out)
                out.setSampleBufferDelegate(self, queue: self.queue)
                self.last = []
                self.session = s
                s.startRunning()
                reply(["ok": true], nil)
            }
        }
    }

    func stop() {
        queue.async {
            self.session?.stopRunning()
            self.session = nil
            self.send = nil
            self.last = []
        }
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        let now = CFAbsoluteTimeGetCurrent()
        guard now - lastAt >= 0.5, let px = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        lastAt = now
        CVPixelBufferLockBaseAddress(px, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(px, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddressOfPlane(px, 0) else { return }
        let w = CVPixelBufferGetWidthOfPlane(px, 0), h = CVPixelBufferGetHeightOfPlane(px, 0), row = CVPixelBufferGetBytesPerRowOfPlane(px, 0)
        let p = base.assumingMemoryBound(to: UInt8.self)
        let cols = 16, rows = 12, cw = w / cols, ch = h / rows
        guard cw > 0, ch > 0 else { return }
        var grid: [Int] = []
        for gy in 0..<rows {
            for gx in 0..<cols {
                var sum = 0, n = 0
                for y in stride(from: gy * ch, to: (gy + 1) * ch, by: 2) {
                    for x in stride(from: gx * cw, to: (gx + 1) * cw, by: 2) { sum += Int(p[y * row + x]); n += 1 }
                }
                grid.append(sum / max(1, n))
            }
        }
        defer { last = grid }
        guard last.count == grid.count else { return }
        // La variation moyenne (lampe allumée, exposition) est retirée : seul un changement localisé compte.
        let diff = zip(grid, last).map { $0 - $1 }
        let mean = diff.reduce(0, +) / diff.count
        let moved = diff.filter { abs($0 - mean) > 12 }.count
        if moved >= 4, now - sentAt > 3 {
            sentAt = now
            let s = send
            DispatchQueue.main.async { s?("presence", "") }
        }
    }
}
