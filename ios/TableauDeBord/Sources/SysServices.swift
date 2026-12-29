import AVFoundation
import Contacts
import EventKit
import Photos
import UIKit
import UserNotifications

/// Fonctions de l'iPad offertes à la page par window.Native.sys(id, nom, json). Chaque autorisation n'est
/// demandée qu'à la première utilisation. Règles fixées ici, qu'une mise à jour de l'interface ne peut pas
/// contourner : seuls les événements et rappels créés par l'appli peuvent être supprimés, aucun n'est
/// modifié (un rappel peut être coché) ; contacts limités au prénom, nom et anniversaire ; photos en
/// lecture seule ; images de la caméra jamais enregistrées ni transmises à la page.
final class SysServices: NSObject, UNUserNotificationCenterDelegate, AVSpeechSynthesizerDelegate {
    typealias Reply = (Any?, String?) -> Void

    /// Événements spontanés vers la page : (type, texte).
    var onEvent: ((String, String) -> Void)?
    /// La synthèse vocale prend la sortie audio : l'écoute de « Claude » se met en pause.
    var onSpeaking: ((Bool) -> Void)?

    private let store = EKEventStore()
    private let defaults = UserDefaults.standard
    private let synth = AVSpeechSynthesizer()
    private var spoken: Reply?
    private let presence = PresenceCamera()

    override init() {
        super.init()
        UNUserNotificationCenter.current().delegate = self
        synth.delegate = self
        NotificationCenter.default.addObserver(forName: .EKEventStoreChanged, object: store, queue: .main) { [weak self] _ in
            self?.onEvent?("calendar", "")
        }
    }

    func call(_ name: String, _ a: [String: Any], _ reply: @escaping Reply) {
        let done: Reply = { v, e in DispatchQueue.main.async { reply(v, e) } }
        switch name {
        case "cal.ask": access(.event, done) { done(self.calendarInfo(), nil) }
        case "cal.events": events(a, done)
        case "cal.add": access(.event, done) { self.addEvent(a, done) }
        case "cal.remove": access(.event, done) { self.removeEvent(a, done) }
        case "rem.list": access(.reminder, done) { self.listReminders(done) }
        case "rem.add": access(.reminder, done) { self.addReminder(a, done) }
        case "rem.done": access(.reminder, done) { self.completeReminder(a, done) }
        case "rem.remove": access(.reminder, done) { self.removeReminder(a, done) }
        case "notif.add": addNotification(a, done)
        case "notif.list": listNotifications(done)
        case "notif.cancel":
            UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: [text(a["id"])])
            done(["ok": true], nil)
        case "say": say(text(a["text"]), done)
        case "sayStop":
            synth.stopSpeaking(at: .immediate)
            done(["ok": true], nil)
        case "contacts.birthdays": birthdays(done)
        case "photos.random": randomPhoto(a, done)
        case "presence.start":
            presence.start({ [weak self] type, msg in self?.onEvent?(type, msg) }, done)
        case "presence.stop":
            presence.stop()
            done(["ok": true], nil)
        default: done(nil, "fonction inconnue : \(name)")
        }
    }

    // MARK: - outils

    private func text(_ x: Any?) -> String {
        return ((x as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }
    private func date(_ x: Any?) -> Date? {
        guard let n = x as? NSNumber, n.doubleValue > 0 else { return nil }
        return Date(timeIntervalSince1970: n.doubleValue / 1000)
    }
    private func ms(_ d: Date) -> Double { return (d.timeIntervalSince1970 * 1000).rounded() }
    private func ymd(_ d: Date) -> String {
        let c = Calendar.current.dateComponents([.year, .month, .day], from: d)
        return String(format: "%04d%02d%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0)
    }

    /// Demande l'accès si besoin, puis exécute `then` sur le fil principal.
    private func access(_ type: EKEntityType, _ reply: @escaping Reply, _ then: @escaping () -> Void) {
        let what = type == .event ? "Calendriers" : "Rappels"
        let fresh = EKEventStore.authorizationStatus(for: type) == .notDetermined
        let end: (Bool, Error?) -> Void = { ok, _ in
            DispatchQueue.main.async {
                guard ok else { reply(nil, "Accès refusé : autorise \(what) dans Réglages > Tableau de bord."); return }
                if fresh { self.store.reset() }
                then()
            }
        }
        if #available(iOS 17.0, *) {
            if type == .event { store.requestFullAccessToEvents(completion: end) } else { store.requestFullAccessToReminders(completion: end) }
        } else {
            store.requestAccess(to: type, completion: end)
        }
    }

    // MARK: - calendrier

    private func isICloud(_ c: EKCalendar) -> Bool {
        return c.source.sourceType == .calDAV && c.source.title.lowercased().contains("icloud")
    }

    /// Calendrier iCloud modifiable, celui par défaut de préférence ; sinon le calendrier par défaut de l'iPad.
    private func targetCalendar() -> EKCalendar? {
        let def = store.defaultCalendarForNewEvents
        if let d = def, isICloud(d) { return d }
        return store.calendars(for: .event).first { isICloud($0) && $0.allowsContentModifications } ?? def
    }

    private func calendarInfo() -> [String: Any] {
        guard let c = targetCalendar() else { return ["calendar": "", "icloud": false] }
        return ["calendar": c.title, "icloud": isICloud(c)]
    }

    private func events(_ a: [String: Any], _ reply: @escaping Reply) {
        // Lecture : ne fait jamais apparaître la demande d'autorisation (3 = accès complet).
        guard EKEventStore.authorizationStatus(for: .event).rawValue == 3 else { reply(nil, "calendrier non autorisé"); return }
        guard let from = date(a["from"]), let to = date(a["to"]), to > from, to.timeIntervalSince(from) < 400 * 86400 else { reply(nil, "dates invalides"); return }
        let found = store.events(matching: store.predicateForEvents(withStart: from, end: to, calendars: nil))
        let list: [[String: Any]] = found.filter { $0.status != .canceled }.prefix(500).map { e in
            var o: [String: Any] = ["title": e.title ?? "", "start": ms(e.startDate), "end": ms(e.endDate), "allDay": e.isAllDay, "calendar": e.calendar?.title ?? ""]
            if e.isAllDay {
                // Fin exclusive : le lendemain du dernier jour.
                let last = Calendar.current.startOfDay(for: max(e.startDate, e.endDate.addingTimeInterval(-1)))
                o["d0"] = ymd(e.startDate)
                o["d1"] = ymd(Calendar.current.date(byAdding: .day, value: 1, to: last) ?? last)
            }
            return o
        }
        reply(["events": list], nil)
    }

    private let mineKey = "tdb.cal.mine"

    private func addEvent(_ a: [String: Any], _ reply: @escaping Reply) {
        let title = text(a["title"])
        guard !title.isEmpty, let start = date(a["start"]), let end = date(a["end"]), end >= start else { reply(nil, "événement incomplet"); return }
        guard let cal = targetCalendar(), cal.allowsContentModifications else { reply(nil, "aucun calendrier modifiable sur cet iPad"); return }
        let e = EKEvent(eventStore: store)
        e.calendar = cal
        e.title = String(title.prefix(200))
        e.startDate = start
        e.endDate = end
        e.isAllDay = (a["allDay"] as? NSNumber)?.boolValue ?? false
        let place = text(a["location"])
        if !place.isEmpty { e.location = place }
        do { try store.save(e, span: .thisEvent, commit: true) } catch { reply(nil, error.localizedDescription); return }
        let key = UUID().uuidString
        var mine = (defaults.dictionary(forKey: mineKey) as? [String: [String: String]]) ?? [:]
        mine[key] = ["event": e.eventIdentifier ?? "", "title": e.title, "start": String(e.startDate.timeIntervalSince1970), "cal": cal.calendarIdentifier]
        defaults.set(mine, forKey: mineKey)
        reply(["id": key, "calendar": cal.title, "icloud": isICloud(cal)], nil)
    }

    private func removeEvent(_ a: [String: Any], _ reply: @escaping Reply) {
        let key = text(a["id"])
        var mine = (defaults.dictionary(forKey: mineKey) as? [String: [String: String]]) ?? [:]
        guard let m = mine[key], let t0 = Double(m["start"] ?? "") else { reply(nil, "événement non créé par le tableau de bord"); return }
        let start = Date(timeIntervalSince1970: t0)
        let same: (EKEvent) -> Bool = { $0.title == m["title"] && abs($0.startDate.timeIntervalSince(start)) < 1 }
        // L'identifiant peut changer après la synchronisation iCloud : on retrouve alors l'événement par titre, heure et calendrier.
        var e = store.event(withIdentifier: m["event"] ?? "")
        if e == nil, let cal = store.calendar(withIdentifier: m["cal"] ?? "") {
            let p = store.predicateForEvents(withStart: start.addingTimeInterval(-60), end: start.addingTimeInterval(86400), calendars: [cal])
            e = store.events(matching: p).first(where: same)
        }
        guard let ev = e, same(ev) else { reply(nil, "événement introuvable, ou modifié depuis"); return }
        do { try store.remove(ev, span: .thisEvent, commit: true) } catch { reply(nil, error.localizedDescription); return }
        mine[key] = nil
        defaults.set(mine, forKey: mineKey)
        reply(["ok": true], nil)
    }

    // MARK: - rappels

    private let mineRemKey = "tdb.rem.mine"

    private func listReminders(_ reply: @escaping Reply) {
        let p = store.predicateForIncompleteReminders(withDueDateStarting: nil, ending: nil, calendars: nil)
        store.fetchReminders(matching: p) { found in
            let list: [[String: Any]] = (found ?? []).prefix(200).map { r in
                var o: [String: Any] = ["id": r.calendarItemIdentifier, "title": r.title ?? "", "list": r.calendar?.title ?? ""]
                if let c = r.dueDateComponents, let d = Calendar.current.date(from: c) { o["due"] = self.ms(d) }
                return o
            }
            reply(["reminders": list], nil)
        }
    }

    private func addReminder(_ a: [String: Any], _ reply: @escaping Reply) {
        let title = text(a["title"]), wanted = text(a["list"]).lowercased()
        guard !title.isEmpty else { reply(nil, "rappel sans titre"); return }
        let r = EKReminder(eventStore: store)
        r.title = String(title.prefix(200))
        r.calendar = store.calendars(for: .reminder).first { $0.title.lowercased() == wanted && $0.allowsContentModifications } ?? store.defaultCalendarForNewReminders()
        guard r.calendar != nil else { reply(nil, "aucune liste de rappels sur cet iPad"); return }
        if let d = date(a["due"]) {
            r.dueDateComponents = Calendar.current.dateComponents([.year, .month, .day, .hour, .minute], from: d)
            r.addAlarm(EKAlarm(absoluteDate: d))
        }
        do { try store.save(r, commit: true) } catch { reply(nil, error.localizedDescription); return }
        defaults.set((defaults.stringArray(forKey: mineRemKey) ?? []) + [r.calendarItemIdentifier], forKey: mineRemKey)
        reply(["id": r.calendarItemIdentifier, "list": r.calendar?.title ?? ""], nil)
    }

    private func completeReminder(_ a: [String: Any], _ reply: @escaping Reply) {
        guard let r = store.calendarItem(withIdentifier: text(a["id"])) as? EKReminder else { reply(nil, "rappel introuvable"); return }
        r.isCompleted = (a["done"] as? NSNumber)?.boolValue ?? true
        do { try store.save(r, commit: true) } catch { reply(nil, error.localizedDescription); return }
        reply(["ok": true], nil)
    }

    private func removeReminder(_ a: [String: Any], _ reply: @escaping Reply) {
        let id = text(a["id"])
        guard (defaults.stringArray(forKey: mineRemKey) ?? []).contains(id) else { reply(nil, "rappel non créé par le tableau de bord"); return }
        guard let r = store.calendarItem(withIdentifier: id) as? EKReminder else { reply(nil, "rappel introuvable"); return }
        do { try store.remove(r, commit: true) } catch { reply(nil, error.localizedDescription); return }
        reply(["ok": true], nil)
    }

    // MARK: - notifications (locales, reçues même appli fermée)

    private func addNotification(_ a: [String: Any], _ reply: @escaping Reply) {
        let title = text(a["title"]), id = text(a["id"]).isEmpty ? UUID().uuidString : text(a["id"])
        guard !title.isEmpty, let at = date(a["at"]), at > Date() else { reply(nil, "notification sans titre ou dans le passé"); return }
        let daily = (a["daily"] as? NSNumber)?.boolValue ?? false
        let body = text(a["body"])
        let nc = UNUserNotificationCenter.current()
        nc.requestAuthorization(options: [.alert, .sound]) { ok, _ in
            guard ok else { reply(nil, "Accès refusé : autorise les notifications dans Réglages > Tableau de bord."); return }
            let c = UNMutableNotificationContent()
            c.title = title
            c.body = body
            c.sound = .default
            let parts: Set<Calendar.Component> = daily ? [.hour, .minute] : [.year, .month, .day, .hour, .minute, .second]
            let trigger = UNCalendarNotificationTrigger(dateMatching: Calendar.current.dateComponents(parts, from: at), repeats: daily)
            nc.add(UNNotificationRequest(identifier: id, content: c, trigger: trigger)) { err in
                if let err = err { reply(nil, err.localizedDescription) } else { reply(["id": id], nil) }
            }
        }
    }

    private func listNotifications(_ reply: @escaping Reply) {
        UNUserNotificationCenter.current().getPendingNotificationRequests { all in
            let list: [[String: Any]] = all.map { r in
                var o: [String: Any] = ["id": r.identifier, "title": r.content.title, "daily": r.trigger?.repeats ?? false]
                if let d = (r.trigger as? UNCalendarNotificationTrigger)?.nextTriggerDate() { o["at"] = self.ms(d) }
                return o
            }
            reply(["notifications": list], nil)
        }
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .sound])
    }

    // MARK: - voix

    private func say(_ phrase: String, _ reply: @escaping Reply) {
        guard !phrase.isEmpty else { reply(nil, "rien à dire"); return }
        if synth.isSpeaking { synth.stopSpeaking(at: .immediate) }
        spoken?(["ok": false], nil)
        spoken = reply
        onSpeaking?(true)
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .spokenAudio, options: .duckOthers)
        try? AVAudioSession.sharedInstance().setActive(true)
        let u = AVSpeechUtterance(string: String(phrase.prefix(1500)))
        u.voice = AVSpeechSynthesisVoice(language: "fr-FR")
        synth.speak(u)
    }

    private func spokenEnd() {
        DispatchQueue.main.async {
            guard !self.synth.isSpeaking, let r = self.spoken else { return }
            self.spoken = nil
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
            self.onSpeaking?(false)
            r(["ok": true], nil)
        }
    }
    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) { spokenEnd() }
    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) { spokenEnd() }

    // MARK: - contacts (anniversaires seulement)

    private func birthdays(_ reply: @escaping Reply) {
        let cs = CNContactStore()
        cs.requestAccess(for: .contacts) { ok, _ in
            guard ok else { reply(nil, "Accès refusé : autorise Contacts dans Réglages > Tableau de bord."); return }
            DispatchQueue.global(qos: .utility).async {
                let keys = [CNContactGivenNameKey, CNContactFamilyNameKey, CNContactBirthdayKey] as [CNKeyDescriptor]
                var list: [[String: Any]] = []
                do {
                    try cs.enumerateContacts(with: CNContactFetchRequest(keysToFetch: keys)) { c, _ in
                        guard let b = c.birthday, let d = b.day, let m = b.month else { return }
                        list.append(["name": "\(c.givenName) \(c.familyName)".trimmingCharacters(in: .whitespaces), "day": d, "month": m])
                    }
                } catch { reply(nil, error.localizedDescription); return }
                reply(["birthdays": list], nil)
            }
        }
    }

    // MARK: - photos (lecture seule)

    private func randomPhoto(_ a: [String: Any], _ reply: @escaping Reply) {
        let side = min(2048, max(200, (a["max"] as? NSNumber)?.doubleValue ?? 1024))
        PHPhotoLibrary.requestAuthorization(for: .readWrite) { st in
            guard st == .authorized || st == .limited else { reply(nil, "Accès refusé : autorise Photos dans Réglages > Tableau de bord."); return }
            let o = PHFetchOptions()
            o.predicate = NSPredicate(format: "NOT ((mediaSubtype & %d) != 0)", PHAssetMediaSubtype.photoScreenshot.rawValue)
            let all = PHAsset.fetchAssets(with: .image, options: o)
            guard all.count > 0 else { reply(nil, "aucune photo sur cet iPad"); return }
            let asset = all.object(at: Int.random(in: 0..<all.count))
            let opt = PHImageRequestOptions()
            opt.deliveryMode = .highQualityFormat
            opt.resizeMode = .exact
            opt.isNetworkAccessAllowed = true
            PHImageManager.default().requestImage(for: asset, targetSize: CGSize(width: side, height: side), contentMode: .aspectFit, options: opt) { img, _ in
                guard let data = img?.jpegData(compressionQuality: 0.75) else { reply(nil, "photo illisible (Internet ?)"); return }
                var r: [String: Any] = ["jpeg": data.base64EncodedString()]
                if let d = asset.creationDate { r["date"] = self.ms(d) }
                reply(r, nil)
            }
        }
    }
}
