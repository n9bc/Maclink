import Foundation
import AppKit

// Sesje połączeń (radio i internet), raport sesji.
extension AppModel {
    /// Pat po rozłączeniu radiowym powinien skończyć pracę w ciągu kilku sekund.
    /// Jeśli tego nie robi, Maclink kończy sesję sam, zamiast czekać w nieskończoność.
    var patStuckAfterDisconnect: Bool {
        guard let since = link.disconnectedAt, !link.isConnected else { return false }
        return Date().timeIntervalSince(since) > 12
    }

    // MARK: - Sesja

    /// Pauza, której nie skraca anulowanie zadania.
    func pause(_ seconds: Double) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            DispatchQueue.main.asyncAfter(deadline: .now() + seconds) {
                continuation.resume()
            }
        }
    }

    func waitUntil(timeout: Double, _ condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() > deadline { return false }
            await pause(0.2)
        }
        return true
    }

    /// Zamyka Pat: najpierw przerwaniem, w ostateczności siłowo (potrafi zawisnąć w „Waiting for clear channel”).
    func shutDownPat() async {
        guard patRunning else {
            await awaitPendingUnkey()
            return
        }
        stopPat()
        if await waitUntil(timeout: 6, { !self.patRunning }) {
            await awaitPendingUnkey()
            return
        }
        addLog("APP", L("Pat nie zakończył pracy po przerwaniu – zamykam go siłowo"))
        pat?.forceKill()
        if await waitUntil(timeout: 3, { !self.patRunning }) {
            await awaitPendingUnkey()
            return
        }
        pat = nil
        patRunning = false
        patOverRadio = false
        await awaitPendingUnkey()
    }

    func shutDownXara() async {
        if xaraRunning {
            stopXara()
            _ = await waitUntil(timeout: 8, { !self.xaraRunning })
        }
        // T 0 po zakończeniu modemu musi dojść, zanim przepływ zatrzyma rigctld.
        await awaitPendingUnkey()
    }

    func connectFavorite() {
        guard let station = settings.favoriteStation else {
            sessionStatus = L("Wybierz stację w zakładce „Stacje RMS” i ustaw ją jako domyślną.")
            return
        }
        connect(to: station)
    }

    /// Połączenie radiowe. Bez podanego trybu: wybrany na liście bramek (Winlink albo radio-only).
    func connect(to station: Station, mode: ConnectMode? = nil) {
        guard !sessionActive, !quitting else { return }
        if chatActive {
            sessionStatus = L("Najpierw wyłącz czat – zajmuje radio i modem.")
            addLog("APP", sessionStatus)
            return
        }
        let mode = mode ?? networkMode
        if mode == .radioOnly, !P2P.radioOnlyAllowed(callsign: settings.callsign) {
            sessionStatus = L("Radio-only wymaga znaku bez SSID (np. SP5XTF, nie SP5XTF-7).")
            addLog("APP", sessionStatus)
            return
        }
        sessionActive = true
        sessionTask = Task { [weak self] in
            // Nasłuch P2P zajmuje radio i modem: wyłączamy go na czas połączenia
            // i włączamy z powrotem (na jego częstotliwości) po zakończeniu.
            var resumeListen: Int??
            if let self, self.p2pListening {
                resumeListen = .some(self.p2pDialHz > 0 ? self.p2pDialHz : nil)
                self.addLog("P2P", L("nasłuch P2P wyłączony na czas połączenia"))
                self.stopP2PListen()
                _ = await self.waitUntil(timeout: 20, { !self.p2pListening })
            }
            await self?.runRadioSession(station, mode: mode)
            self?.sessionActive = false
            if let self, let resume = resumeListen, !self.quitting {
                self.addLog("P2P", L("przywracam nasłuch P2P"))
                self.startP2PListen(dialHz: resume)
            }
        }
    }

    /// Połączenie telnet zamyka bieżący Pat (shutDownPat), więc nie wolno go zacząć, gdy Pat
    /// albo modem pracują przez radio: nasłuch P2P, czat albo inny Pat radiowy.
    var telnetBlocked: Bool {
        p2pListening || chatActive || (patRunning && patOverRadio)
    }

    func connectTelnet() {
        guard !quitting else { return }
        guard !sessionActive else { return }
        if telnetBlocked {
            sessionStatus = L("Najpierw wyłącz nasłuch P2P albo czat – połączenie przez internet zamknęłoby ich Pat.")
            addLog("APP", sessionStatus)
            return
        }
        sessionActive = true
        sessionTask = Task { [weak self] in
            await self?.runTelnetSession()
            self?.sessionActive = false
        }
    }

    func cancelSession() {
        guard sessionActive else { return }
        addLog("APP", L("rozłączanie na żądanie"))
        sessionStatus = link.isConnected ? L("Rozłączanie…") : L("Przerywanie…")
        sessionTask?.cancel()
        stopPat()
    }

    func mailCounts() -> (inbox: Int, sent: Int) {
        (messages(in: .inbox).count, messages(in: .sent).count)
    }

    func finishSession(name: String, before: (inbox: Int, sent: Int), station: Station?, profile: RadioProfile?, mode: ConnectMode = .winlink) async {
        await reloadMailbox()
        let after = mailCounts()
        let received = max(0, after.inbox - before.inbox)
        let sent = max(0, after.sent - before.sent)
        // Połączenie bez udanej wymiany poczty (np. odrzucone hasło) nie jest udaną sesją.
        let completed = sessionConnected && sessionExchangeError == nil
        if completed {
            var summary = L("Sesja z %@ zakończona: odebrano %ld, wysłano %ld", name, received, sent)
            if link.bytesSent + link.bytesReceived > 0 {
                summary += " · " + link.trafficText
            }
            if let duration = link.lastDuration ?? link.duration {
                summary += " · " + LinkStats.clock(duration)
            }
            sessionStatus = summary
        } else if Task.isCancelled {
            sessionStatus = L("Połączenie z %@ przerwane", name)
        } else if sessionConnected, let reason = sessionExchangeError {
            var status = L("Połączono z %@, ale wymiana poczty nie powiodła się: %@", name, reason)
            if PatOutput.isLoginFailure(reason) {
                status += " " + L("Sprawdź hasło Winlink w Ustawieniach (Konto Winlink).")
            }
            sessionStatus = status
        } else if let reason = sessionFailure {
            sessionStatus = L("Nie udało się połączyć z %@: %@", name, reason)
        } else {
            sessionStatus = L("Nie udało się połączyć z %@ (szczegóły w logu)", name)
        }
        if sessionTimedOut {
            sessionStatus += " · " + L("Sesję zatrzymano po 30-minutowym limicie czasu")
        }
        let waiting = messages(in: .outbox).count
        if waiting > 0 {
            sessionStatus += " · " + L("Nadal w „Do wysłania”: %ld", waiting)
        }
        addLog("APP", sessionStatus)
        history.add(HistoryEntry(
            date: Date(),
            station: station?.callsign ?? "CMS",
            profileName: profile?.name ?? L("internet"),
            link: profile.map { $0.kind.rawValue } ?? "internet",
            dialHz: station?.dialHz ?? 0,
            mode: (station?.mode ?? "telnet") + (mode == .winlink ? "" : " · " + mode.title),
            connected: completed,
            received: received,
            sent: sent,
            bytesSent: link.bytesSent,
            bytesReceived: link.bytesReceived,
            duration: sessionConnected ? (link.lastDuration ?? link.duration) : nil
        ))
    }

    /// Czyści wynik poprzedniej sesji (powód przerwania, błąd wymiany, limit czasu).
    func resetSessionOutcome() {
        sessionFailure = nil
        sessionExchangeError = nil
        sessionTimedOut = false
    }

    func runTelnetSession() async {
        sessionConnected = false
        resetSessionOutcome()
        guard accountReady else {
            sessionStatus = L("Najpierw skonfiguruj konto Winlink")
            showAccountSetup = true
            return
        }
        sessionStatus = L("Łączenie przez internet…")
        link = LinkStats()
        await reloadMailbox()
        let before = mailCounts()
        await shutDownPat()
        if startPat(target: "telnet") {
            _ = await waitUntil(timeout: 600, { !self.patRunning || Task.isCancelled })
            await shutDownPat()
        } else {
            sessionFailure = L("Pat nie wystartował (szczegóły w logu)")
        }
        await finishSession(name: L("CMS (internet)"), before: before, station: nil, profile: nil)
    }

    func runRadioSession(_ station: Station, mode: ConnectMode = .winlink) async {
        sessionConnected = false
        resetSessionOutcome()
        guard accountReady else {
            sessionStatus = L("Najpierw skonfiguruj konto Winlink")
            showAccountSetup = true
            return
        }
        sessionStatus = L("Przygotowanie połączenia z %@…", station.callsign)
        link = LinkStats()
        await reloadMailbox()
        let before = mailCounts()
        let profile = settings.profile
        let firstLogID = nextLogID + 1
        addLog("APP", L("=== sesja: %@ przez %@, VFO %@ kHz, modem %@ ===", station.callsign, profile.name, station.dialText, profile.modemDescription))
        if mode != .winlink {
            addLog("APP", L("rodzaj połączenia: %@", mode.title))
        }

        var base: String?
        if settings.diagnostics {
            let directory = NSHomeDirectory() + "/Maclink-sesje"
            try? FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
            base = directory + "/sesja-" + stamp.string(from: Date()) + "-" + station.callsign
        }

        await shutDownPat()
        await shutDownXara()

        var rigBefore: RigState?
        var rigAfter: RigState?
        // Porty modemu i urządzenia audio sprawdzamy przed strojeniem: przy zajętym porcie
        // albo braku karty dźwiękowej radio zostaje na swojej częstotliwości.
        sessionStatus = L("Sprawdzam porty modemu i urządzenia audio…")
        var preflightOK = await prepareModemPorts()
        if !preflightOK {
            sessionFailure = sessionStatus
        } else if !audioDevicesReady() {
            preflightOK = false
            sessionFailure = rigWarning ?? sessionStatus
        } else {
            sessionStatus = L("Ustawiam radio: %@ kHz, %@…", station.dialText, profile.rigMode)
            rigBefore = await setRig(dialHz: station.dialHz, callsign: station.callsign)
        }

        if !preflightOK {
            addLog("APP", L("PRZERWANO: %@", sessionStatus))
        } else if rigBefore == nil {
            sessionFailure = rigWarning.map { L("radio nie przyjęło ustawień przez CAT") + " – " + $0 }
                ?? L("radio nie przyjęło ustawień przez CAT")
            addLog("APP", L("PRZERWANO: nie udało się ustawić radia przez CAT"))
        } else if rigBefore?.split == true {
            sessionFailure = L("SPLIT jest włączony – wyłącz go przed połączeniem.")
            addLog("APP", L("PRZERWANO: SPLIT jest włączony"))
        } else {
            sessionStatus = L("Uruchamiam modem…")
            let recordPath = base.map { $0 + ".flac" }
            let logPath = base.map { $0 + "-modem.log" }
            if startXara(recordPath: recordPath, logPath: logPath) {
                await pause(3)
                if !xaraRunning {
                    sessionFailure = L("modem zakończył pracę zaraz po starcie")
                    addLog("APP", L("PRZERWANO: modem zakończył pracę zaraz po starcie (sprawdź ścieżkę programu, serwer CAT i urządzenia audio)"))
                } else if !Task.isCancelled {
                    sessionStatus = L("Wywołuję %@…", station.callsign)
                    if !startRelays() {
                        sessionFailure = L("przekaźnik między Pat a modemem nie wystartował")
                        addLog("APP", L("PRZERWANO: przekaźnik między Pat a modemem nie wystartował"))
                    } else {
                        // Pat czyta konfigurację przy starcie, więc zapisujemy ją tuż przed połączeniem.
                        // Bez niej Pat połączyłby się ze starymi ustawieniami: przerywamy.
                        var configReady = true
                        do {
                            try await ensurePatConfig()
                        } catch {
                            configReady = false
                            sessionFailure = L("nie udało się zapisać konfiguracji Pat: %@", error.localizedDescription)
                            addLog("APP", L("PRZERWANO: %@", sessionFailure ?? ""))
                        }
                        if configReady, startPat(target: P2P.connectURL(profile.connectURL(to: station), mode: mode), logPath: base.map { $0 + "-pat.log" }) {
                            let patFinished = await waitUntil(timeout: 1800, {
                                !self.patRunning || Task.isCancelled || self.patStuckAfterDisconnect || !self.xaraRunning
                            })
                            if !patFinished {
                                sessionTimedOut = true
                                addLog("APP", L("Sesję zatrzymano po 30-minutowym limicie czasu"))
                            }
                            if patRunning, patStuckAfterDisconnect {
                                addLog("APP", L("Modem zgłosił koniec połączenia, a Pat nie zakończył pracy – kończę sesję"))
                            } else if patRunning, !xaraRunning {
                                addLog("APP", L("PRZERWANO: modem zakończył pracę w trakcie sesji"))
                            }
                            await shutDownPat()
                        } else if configReady {
                            sessionFailure = L("Pat nie wystartował (szczegóły w logu)")
                        }
                        await pause(2)
                        stopRelays()
                    }
                }
                await shutDownXara()
            } else {
                sessionFailure = rigWarning ?? L("modem nie wystartował (szczegóły w logu)")
            }
            rigAfter = await readRig()
        }
        // Port szeregowy radia zwalniamy zaraz po sesji.
        stopCATServer()

        await finishSession(name: station.callsign, before: before, station: station, profile: profile, mode: mode)
        if let base {
            saveReport(base: base, station: station, profile: profile, firstLogID: firstLogID, rigBefore: rigBefore, rigAfter: rigAfter)
        }
    }

    func saveReport(base: String, station: Station, profile: RadioProfile, firstLogID: Int, rigBefore: RigState?, rigAfter: RigState?) {
        let lines = log.filter { $0.id >= firstLogID }
        let xaraLines = lines.filter { $0.source == "XARA" }.map { $0.text }
        var summaryText = AttemptSummary(xaraLines: xaraLines).text
        if let modemLog = try? String(contentsOfFile: base + "-modem.log", encoding: .utf8),
           let timingText = TxTiming.analyze(debugLog: modemLog).text {
            summaryText += "\n" + timingText
        }

        var text = L("RAPORT SESJI MACLINK") + "\n"
        text += L("Stacja: %@, VFO (dial) %@ kHz, %@", station.callsign, station.dialText, station.mode) + "\n"
        text += L("Radio przed sesją: %@", describe(rigBefore)) + "\n"
        text += L("Radio po sesji: %@", describe(rigAfter)) + "\n"
        text += L("Radio: %@, modem %@, PTT lead %ld ms, tail %ld ms, drive %@ dB", profile.name, profile.modemDescription, profile.pttLeadMs, profile.pttTailMs, profile.driveDb) + "\n"
        text += L("Wynik: %@", sessionStatus) + "\n"
        text += "\n" + L("PODSUMOWANIE") + "\n" + summaryText + "\n"
        text += "\n" + L("DZIENNIK") + "\n"
        text += lines.map { format($0) }.joined(separator: "\n")
        text += "\n"
        do {
            try text.write(toFile: base + ".txt", atomically: true, encoding: .utf8)
            addLog("APP", L("raport sesji zapisany: %@", base + ".txt"))
        } catch {
            addLog("APP", L("BŁĄD zapisu raportu: %@", error.localizedDescription))
        }
    }

    func showDiagnosticsFolder() {
        let directory = NSHomeDirectory() + "/Maclink-sesje"
        try? FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        NSWorkspace.shared.open(URL(fileURLWithPath: directory))
    }

    /// Wywoływane przy zamykaniu aplikacji: zwalnia PTT i zamyka pliki.
    ///
    /// Gdy pracuje modem albo Pat przez radio, kolejność jest ważna dla nadajnika:
    /// T 0 → przerwanie Pat i modemu → najwyżej 3 s czekania → SIGKILL dla opornych →
    /// drugie T 0 (rigctld albo most TCI wciąż działa) → dopiero potem rigctld, most TCI i przekaźniki.
    /// Bez pracy radiowej zostaje szybka ścieżka bez polecenia T 0: na zewnętrzny serwer
    /// CAT, którego Maclink nie używał, nic nie wysyłamy.
    func prepareForQuit() async {
        quitting = true
        // Połączenia cykliczne nie mogą w trakcie zamykania zacząć kolejnej sesji.
        autoConnectTask?.cancel()
        autoConnectTask = nil
        sessionTask?.cancel()
        p2pTask?.cancel()
        chatTask?.cancel()
        let radioActive = xaraRunning || (patRunning && patOverRadio)
        if radioActive {
            addLog("APP", L("zamykanie: zwalniam PTT i zatrzymuję modem"))
            await unkeyRadio(reason: L("zamykanie aplikacji"))
            pat?.send("a\n")
            pat?.interrupt()
            xara?.interrupt()
            _ = await waitUntil(timeout: 3) { !self.patRunning && !self.xaraRunning }
            pat?.forceKill()
            xara?.forceKill()
            await awaitPendingUnkey()
            await unkeyRadio(reason: L("zamykanie aplikacji"))
        } else {
            pat?.interrupt()
            xara?.interrupt()
        }
        let hamlib = hamlibProcess
        // Most TCI także dopiero teraz, po drugim T 0; rozłączenie klienta (z trx:0,false,
        // jeśli kluczował) ma się skończyć przed wyjściem.
        let tci = tciClient
        stopCATServer()
        stopRelays()
        if radioActive {
            _ = await waitUntil(timeout: 1) { !(hamlib?.isRunning ?? false) && !(tci?.isConnected ?? false) }
        } else {
            _ = await waitUntil(timeout: 1) { !(tci?.isConnected ?? false) }
            _ = await waitUntil(timeout: 2) { !self.patRunning && !self.xaraRunning }
        }
        pat?.forceKill()
        xara?.forceKill()
        hamlib?.forceKill()
        // Historia czatu przed wyjściem także wtedy, gdy okno jest już zamknięte (wtedy
        // `shutdown()` z powiadomienia willTerminate w ContentView może się nie wykonać).
        chatSaver.flush()
        quitPrepared = true
    }

    /// Zapas na wypadek wyjścia bez prepareForQuit. Po prepareForQuit nic nie robi:
    /// nie wolno zatrzymać rigctld przed modemem.
    func shutdown() {
        guard !quitPrepared else { return }
        pat?.interrupt()
        xara?.interrupt()
        stopCATServer()
        stopRelays()
        // Historia czatu: odłożony zapis od razu, a zapis w toku musi się skończyć przed wyjściem.
        chatSaver.flush()
    }
}
