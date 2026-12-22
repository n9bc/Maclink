import Foundation

// Hamlib: rigctld uruchamiany przez Maclink dla profili z wbudowanym sterowaniem CAT.
extension AppModel {
    /// Adres serwera CAT dla aktywnego profilu.
    var catEndpoint: (host: String, port: Int) {
        let profile = settings.profile
        if profile.catSource == .hamlib {
            return ("127.0.0.1", hamlibPort ?? 0)
        }
        return (profile.rigHost, profile.rigPort)
    }

    /// Dla profilu Hamlib uruchamia rigctld (o ile nie działa już z tymi ustawieniami)
    /// i czeka, aż zacznie przyjmować połączenia. Dla zewnętrznego serwera nic nie robi.
    func ensureCATServer() async -> Bool {
        // W trakcie zamykania aplikacji kończąca się sesja nie może uruchomić rigctld od nowa
        // ani (przy zewnętrznym serwerze CAT) zacząć nowej pracy z radiem.
        guard !quitting else { return false }
        let profile = settings.profile
        guard profile.catSource == .hamlib else { return true }
        guard profile.hamlib.isComplete else {
            rigWarning = L("Hamlib: wybierz model radia i port szeregowy w profilu.")
            addLog("CAT", rigWarning ?? "")
            return false
        }
        guard let path = Hamlib.rigctldPath() else {
            rigWarning = L("Nie znaleziono programu rigctld (Hamlib).")
            addLog("CAT", rigWarning ?? "")
            return false
        }
        let signature = [path] + profile.hamlib.rigctldArguments(port: 0)
        if hamlibRunning, hamlibSignature == signature, hamlibPort != nil {
            return true
        }
        stopCATServer()
        guard let port = AppModel.freeLocalPort() else {
            addLog("CAT", L("Brak wolnego portu dla rigctld."))
            return false
        }
        let args = profile.hamlib.rigctldArguments(port: port)
        addLog("CAT", L("uruchamiam rigctld: %@", args.joined(separator: " ")))
        do {
            let process = try ManagedProcess(path: path, arguments: args)
            hamlibProcess = process
            hamlibPort = port
            hamlibSignature = signature
            hamlibRunning = true
            Task { [weak self] in
                for await event in process.events {
                    guard let self else { return }
                    switch event {
                    case .line(let line):
                        self.addLog("HAMLIB", line)
                    case .exit(let status):
                        // Nieoczekiwane zakończenie: to wciąż bieżący rigctld (nie zatrzymany przez Maclink).
                        let unexpected = self.hamlibProcess === process
                        if unexpected {
                            self.hamlibProcess = nil
                            self.hamlibPort = nil
                            self.hamlibSignature = nil
                            self.hamlibRunning = false
                        }
                        self.addLog("CAT", L("rigctld zakończył pracę (kod %d)", status))
                        if unexpected, self.sessionActive {
                            // Bez rigctld modem nie przełączy radia na nadawanie: kończymy sesję.
                            self.rigWarning = L("rigctld zakończył pracę w trakcie sesji. Sprawdź port szeregowy (komunikaty HAMLIB w logu).")
                            self.addLog("CAT", L("BŁĄD: %@", self.rigWarning ?? ""))
                            self.cancelSession()
                        }
                    }
                }
            }
        } catch {
            addLog("CAT", L("BŁĄD uruchomienia rigctld: %@", error.localizedDescription))
            return false
        }

        // rigctld otwiera port szeregowy i dopiero potem przyjmuje połączenia.
        let client = RigctlClient(host: "127.0.0.1", port: port, attempts: 1)
        for _ in 0..<30 {
            guard hamlibRunning else {
                rigWarning = L("rigctld nie wystartował – sprawdź port szeregowy (czy nie używa go inny program) i model radia.")
                return false
            }
            do {
                _ = try await Task.detached { try client.readState() }.value
                return true
            } catch RigError.connect(_) {
                try? await Task.sleep(nanoseconds: 200_000_000)
            } catch {
                // Serwer odpowiada, ale radio nie: błąd pokaże właściwy odczyt.
                return true
            }
        }
        rigWarning = L("rigctld nie odpowiada – sprawdź model, port szeregowy i prędkość.")
        addLog("CAT", rigWarning ?? "")
        stopCATServer()
        return false
    }

    /// Zatrzymuje rigctld i zwalnia port szeregowy radia.
    func stopCATServer() {
        guard let process = hamlibProcess else { return }
        hamlibProcess = nil
        hamlibPort = nil
        hamlibSignature = nil
        hamlibRunning = false
        process.interrupt()
        DispatchQueue.global().asyncAfter(deadline: .now() + 2) {
            process.terminate()
        }
    }

    /// Po ręcznym odczycie radia (poza sesją) zwalnia port szeregowy.
    func releaseCATIfIdle() {
        if !radioInUse {
            stopCATServer()
        }
    }

    /// Radio i modem są zajęte: sesja, podgląd pasma, nasłuch P2P, czat albo działający modem.
    /// Wtedy nie wolno przełączać profilu ani zatrzymywać rigctld z interfejsu.
    var radioInUse: Bool {
        sessionActive || listening || p2pListening || chatActive || xaraRunning
    }

    /// Zwalnia PTT poleceniem CAT `T 0` i sprawdza odczytem `t`, że radio nie nadaje.
    /// Tylko dla profili z PTT przez CAT i tylko wtedy, gdy serwer CAT jest dostępny
    /// (rigctld Maclink działa albo profil wskazuje zewnętrzny serwer). Wywoływane po
    /// zakończeniu modemu albo Pat używanego przez radio: zawieszony albo zabity modem
    /// mógł zostawić włączony nadajnik. Błędy trafiają do logu; nic nie blokuje wątku głównego.
    /// Zwolnienie PTT po zakończeniu modemu albo Pat. Zadanie jest zapamiętane, żeby
    /// zamykanie przepływu (shutDownXara, shutDownPat) zaczekało na nie przed zatrzymaniem rigctld.
    func scheduleUnkey(reason: String) {
        let previous = pendingUnkey
        pendingUnkey = Task { [weak self] in
            await previous?.value
            await self?.unkeyRadio(reason: reason)
        }
    }

    /// Czeka na zaplanowane zwolnienie PTT (o ile jest).
    func awaitPendingUnkey() async {
        await pendingUnkey?.value
    }

    func unkeyRadio(reason: String) async {
        let profile = settings.profile
        guard profile.pttMethod == .cat else { return }
        let host: String
        let port: Int
        if profile.catSource == .hamlib {
            guard let hamlibPort, hamlibRunning else { return }
            host = "127.0.0.1"
            port = hamlibPort
        } else {
            guard !profile.rigHost.isEmpty, profile.rigPort > 0 else { return }
            host = profile.rigHost
            port = profile.rigPort
        }
        let client = RigctlClient(host: host, port: port, attempts: 1)
        addLog("CAT", L("zwalniam PTT (T 0): %@", reason))
        let setError: Error? = await Task.detached { () -> Error? in
            do {
                try client.setPTT(false)
                return nil
            } catch {
                return error
            }
        }.value
        if let setError {
            addLog("CAT", L("UWAGA: polecenie T 0 nie powiodło się: %@", setError.localizedDescription))
        }
        do {
            let transmitting = try await Task.detached { try client.readPTT() }.value
            if transmitting {
                rigWarning = L("RADIO NADAL NADAJE po poleceniu T 0. Wyłącz nadajnik ręcznie (przycisk PTT/MOX w radiu)!")
                addLog("CAT", L("BŁĄD: %@", rigWarning ?? ""))
            }
        } catch {
            addLog("CAT", L("nie można odczytać stanu PTT: %@", error.localizedDescription))
        }
    }

    /// Lista modeli radia: z `rigctld -l`, a gdy to się nie uda, wbudowana lista
    /// z Hamlib 4.7.2. Powód użycia listy wbudowanej trafia do logu.
    func loadRigModels() async {
        guard rigModels.isEmpty else { return }
        var reason: String?
        if let path = Hamlib.rigctldPath() {
            do {
                let result = try await runCapture(path: path, arguments: ["-l"], timeout: 15)
                let parsed = RigModel.parseList(result.output)
                if !parsed.isEmpty {
                    rigModels = parsed
                    rigModelsFromRigctld = true
                    return
                }
                let head = result.output.split(whereSeparator: \.isNewline).prefix(3).joined(separator: " | ")
                reason = L("rigctld -l (%@) zakończył pracę z kodem %d: %@", path, result.status, head.isEmpty ? "—" : head)
            } catch {
                reason = L("nie udało się uruchomić %@: %@", path, error.localizedDescription)
            }
        } else {
            reason = L("Nie znaleziono programu rigctld (Hamlib).")
        }
        rigModels = RigModel.bundled
        rigModelsFromRigctld = false
        addLog("CAT", L("lista modeli Hamlib: używam listy wbudowanej (%@)", reason ?? ""))
    }

    func refreshSerialPorts() {
        serialPorts = Hamlib.serialPorts()
    }
}
