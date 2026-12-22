import Foundation

/// Ustawienia połączeń cyklicznych z ulubionymi stacjami.
struct AutoConnectSettings: Codable, Equatable {
    var enabled = false
    /// Odstęp w minutach. Terminy liczone od północy (co 30 min: :00 i :30).
    var intervalMinutes = 60
    /// Ulubione stacje biorące udział (FavoriteStation.id). W jednym terminie Maclink
    /// próbuje ich po kolei (w kolejności z listy ulubionych), aż któraś się połączy.
    var favoriteIDs: [String] = []
    /// Łącz tylko wtedy, gdy w „Do wysłania” coś czeka.
    var onlyWithOutbox = false

    static let intervals = [15, 30, 60, 120, 180, 240, 360, 720, 1440]

    static func intervalTitle(_ minutes: Int) -> String {
        minutes < 60 ? L("co %ld min", minutes) : L("co %ld h", minutes / 60)
    }

    /// Najbliższy termin po `date`, wyrównany do wielokrotności odstępu od północy.
    /// Terminy to wskazania zegara (czas lokalny `calendar`), a nie sekundy od północy,
    /// więc w dniu zmiany czasu (doba ma 23 lub 25 h) nie przesuwają się o godzinę.
    /// Odstęp, który nie dzieli doby (np. 7 h), zaczyna się od nowa o północy.
    /// Termin z godziny pominiętej wiosną wypada zaraz po przeskoku (02:00 i 02:30 → 03:00),
    /// a terminy z godziny powtórzonej jesienią – tylko raz, przy jej pierwszym wystąpieniu.
    static func nextFire(after date: Date, intervalMinutes: Int, calendar: Calendar = .current) -> Date {
        let interval = max(1, intervalMinutes)
        let minutesPerDay = 24 * 60
        let midnight = calendar.startOfDay(for: date)
        // Początek następnej doby; `startOfDay` na wypadek stref, w których zegar przeskakuje o północy.
        let dayAfter = calendar.date(byAdding: .day, value: 1, to: midnight)
        guard let nextMidnight = dayAfter.map({ calendar.startOfDay(for: $0) }), nextMidnight > date else {
            // Awaryjnie, gdyby kalendarz nie wyznaczył następnej doby: po prostu za odstęp.
            return date.addingTimeInterval(TimeInterval(min(interval, minutesPerDay) * 60))
        }
        let now = calendar.dateComponents([.hour, .minute], from: date)
        // Pierwszy termin (minuta doby) później niż obecne wskazanie zegara.
        var slot = ((now.hour ?? 0) * 60 + (now.minute ?? 0)) / interval * interval + interval
        // Termin składany z godziny i minuty, nie przez dodawanie minut do północy: Foundation
        // dodaje je jako upływ czasu, co w dniu zmiany czasu przesuwa termin o godzinę.
        // Pomijamy termin, który nie wypadł po `date` (w powtórzonej godzinie jej pierwsze
        // wystąpienie już minęło) albo wypadł za końcem doby. Najwyżej 1440 obrotów pętli.
        while slot < minutesPerDay {
            if let fire = calendar.date(bySettingHour: slot / 60, minute: slot % 60, second: 0, of: midnight,
                                        matchingPolicy: .nextTime, repeatedTimePolicy: .first, direction: .forward),
               fire > date, fire <= nextMidnight {
                return fire
            }
            slot += interval
        }
        return nextMidnight
    }
}

extension AppModel {
    /// Stacje biorące udział, w kolejności z listy ulubionych.
    var autoConnectTargets: [FavoriteStation] {
        let ids = Set(settings.autoConnect.favoriteIDs)
        return favorites.filter { ids.contains($0.id) }
    }

    func isAutoConnectTarget(_ favorite: FavoriteStation) -> Bool {
        settings.autoConnect.favoriteIDs.contains(favorite.id)
    }

    func setAutoConnectTarget(_ favorite: FavoriteStation, _ on: Bool) {
        var ids = settings.autoConnect.favoriteIDs.filter { $0 != favorite.id }
        if on { ids.append(favorite.id) }
        settings.autoConnect.favoriteIDs = ids
    }

    /// Uruchamia od nowa odliczanie (po zmianie ustawień i przy starcie).
    func restartAutoConnect() {
        autoConnectTask?.cancel()
        autoConnectTask = nil
        autoConnectNext = nil
        if let activity = autoConnectActivity {
            ProcessInfo.processInfo.endActivity(activity)
            autoConnectActivity = nil
        }
        let config = settings.autoConnect
        guard config.enabled else { return }
        guard !autoConnectTargets.isEmpty else {
            addLog("AUTO", L("Połączenia cykliczne: zaznacz co najmniej jedną ulubioną stację."))
            return
        }
        // Bez tego macOS (App Nap) potrafi mocno opóźnić termin, gdy okno jest schowane,
        // a uśpiony Mac nie połączy się wcale. Ekran może się wyłączyć, komputer nie zaśnie.
        autoConnectActivity = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiated],
            reason: "Maclink: połączenia cykliczne z bramkami Winlink")
        autoConnectTask = Task { [weak self] in
            await self?.runAutoConnectLoop()
        }
    }

    private func runAutoConnectLoop() async {
        while !Task.isCancelled {
            let next = AutoConnectSettings.nextFire(after: Date(), intervalMinutes: settings.autoConnect.intervalMinutes)
            autoConnectNext = next
            addLog("AUTO", L("następne połączenie cykliczne o %@", Self.shortTime(next)))
            // Krótkie odcinki zamiast jednego długiego snu: po uśpieniu Maca termin minięty
            // w czasie snu wykona się zaraz po wybudzeniu, a nie po pełnym odstępie.
            while Date() < next {
                let remaining = next.timeIntervalSinceNow
                try? await Task.sleep(nanoseconds: UInt64(min(max(remaining, 0.5), 20) * 1_000_000_000))
                if Task.isCancelled { return }
            }
            await runAutoConnect()
        }
    }

    /// Jeden termin: po kolei przez zaznaczone stacje, aż któraś się połączy.
    func runAutoConnect() async {
        let stamp = Self.shortTime(Date())
        func note(_ text: String) {
            addLog("AUTO", text)
            autoConnectLast = stamp + " · " + text
        }
        if sessionActive {
            note(L("pominięto: trwa inna sesja"))
            return
        }
        if chatActive {
            note(L("pominięto: włączony czat"))
            return
        }
        if p2pListening {
            note(L("pominięto: włączony nasłuch P2P"))
            return
        }
        if settings.autoConnect.onlyWithOutbox, messages(in: .outbox).isEmpty {
            note(L("pominięto: nic nie czeka w „Do wysłania”"))
            return
        }
        let targets = autoConnectTargets
        guard !targets.isEmpty else {
            note(L("pominięto: brak zaznaczonych ulubionych stacji"))
            return
        }
        for (index, favorite) in targets.enumerated() {
            if Task.isCancelled { return }
            addLog("AUTO", L("połączenie cykliczne z %@ (%ld z %ld)", favorite.callsign, index + 1, targets.count))
            connect(favorite: favorite)
            guard sessionActive else { continue }   // np. brak profilu dla stacji
            _ = await waitUntil(timeout: 3600, { !self.sessionActive })
            // Połączenie bez udanej wymiany poczty (np. złe hasło) liczy się jak nieudane:
            // próbujemy następnej stacji.
            if sessionConnected, sessionExchangeError == nil {
                autoConnectLast = stamp + " · " + sessionStatus
                return
            }
        }
        note(L("żadna z zaznaczonych stacji nie odpowiedziała; następna próba w kolejnym terminie"))
    }

    static func shortTime(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = Calendar.current.isDateInToday(date) ? "HH:mm" : "EEE HH:mm"
        return formatter.string(from: date)
    }
}
