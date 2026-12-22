import Foundation

// Klient protokołu TCI (Expert Electronics, wersja 2.0) napisany od zera na
// podstawie opisu protokołu. Program radia (ExpertSDR3, Thetis, deskHPSDR…)
// jest serwerem WebSocket; MacLink łączy się jako klient i steruje
// częstotliwością, trybem i PTT. Dźwięk zostaje na urządzeniach audio.

/// What the bridge needs from a radio. Synchronous, thread-safe, callable from any thread.
protocol RadioBackend: AnyObject, Sendable {
    /// Dial frequency in Hz of VFO A (trx 0), nil if unknown yet.
    func frequencyHz() -> Int?
    /// Set VFO A frequency. Throws if not connected.
    func setFrequency(_ hz: Int) throws
    /// Current mode as a Hamlib mode name (e.g. "PKTUSB"), nil if unknown.
    func hamlibMode() -> String?
    /// Set mode from a Hamlib mode name. Throws RadioBackendError.unsupportedMode if no mapping.
    func setHamlibMode(_ mode: String) throws
    /// Last PTT state reported by the radio (pushed trx).
    func isTransmitting() -> Bool
    /// Key or unkey. Throws if not connected or if tx is not enabled.
    func setPTT(_ on: Bool) throws
    /// Split state if known.
    func splitEnabled() -> Bool?
    /// Latest SWR from tx_sensors while transmitting, nil if none.
    func swr() -> Double?
}

enum RadioBackendError: Error, Equatable {
    case notConnected
    case unsupportedMode(String)
    case transmitNotAllowed
}

/// Error thrown by `TCIClient.connect(timeout:)` (timeout or connection failure).
/// The message is plain English, like the TCI log lines.
struct TCIConnectError: Error, LocalizedError, Equatable {
    let message: String
    var errorDescription: String? { message }
}

// MARK: - Pure helpers

enum TCIMessage {
    /// Splits buffered text into complete commands; returns (commands, remainder).
    /// Commands are trimmed, have no trailing ';', and empty ones are dropped.
    static func split(_ buffer: String) -> (commands: [String], remainder: String) {
        var commands: [String] = []
        var current = ""
        for ch in buffer {
            if ch == ";" {
                let trimmed = current.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    commands.append(trimmed)
                }
                current = ""
            } else {
                current.append(ch)
            }
        }
        return (commands, current)
    }

    /// Parses "name:a,b,c" (without ';') into lowercase name + trimmed args.
    static func parse(_ command: String) -> (name: String, args: [String]) {
        var body = command.trimmingCharacters(in: .whitespacesAndNewlines)
        if body.hasSuffix(";") {
            body.removeLast()
        }
        guard let colon = body.firstIndex(of: ":") else {
            return (body.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), [])
        }
        let name = body[..<colon].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let rest = body[body.index(after: colon)...]
        if rest.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return (name, [])
        }
        let args = rest
            .split(separator: ",", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        return (name, args)
    }

    /// Maps a Hamlib mode name to a TCI modulation name (lowercase).
    /// `available` is the server's modulations_list; when it is empty the
    /// standard TCI names are assumed. Returns nil when there is no mapping.
    static func tciMode(forHamlib mode: String, available: [String]) -> String? {
        let listed = Set(available
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
            .filter { !$0.isEmpty })
        let candidates: [String]
        switch mode.trimmingCharacters(in: .whitespacesAndNewlines).uppercased() {
        case "PKTUSB", "USB-D", "USBD", "DIGU":
            candidates = ["digu"]
        case "USB":
            candidates = ["usb"]
        case "PKTLSB", "LSB-D", "LSBD", "DIGL":
            candidates = ["digl"]
        case "LSB":
            candidates = ["lsb"]
        case "FM", "PKTFM":
            candidates = ["fm", "nfm"]
        case "FMN", "PKTFMN":
            candidates = ["nfm", "fm"]
        case "AM", "PKTAM":
            candidates = ["am"]
        case "CW":
            candidates = ["cwu"]
        case "CWR":
            candidates = ["cwl"]
        default:
            return nil
        }
        if listed.isEmpty {
            return candidates.first
        }
        return candidates.first(where: { listed.contains($0) })
    }

    /// Maps a TCI modulation name to a Hamlib mode name, nil if unknown.
    static func hamlibMode(forTCI mode: String) -> String? {
        switch mode.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "digu": return "PKTUSB"
        case "digl": return "PKTLSB"
        case "usb": return "USB"
        case "lsb": return "LSB"
        case "fm", "nfm", "wfm": return "FM"
        case "am", "sam", "dsb": return "AM"
        case "cwu", "cw": return "CW"
        case "cwl": return "CWR"
        default: return nil
        }
    }

    /// "true"/"false" (any case), also "1"/"0".
    static func parseBool(_ text: String) -> Bool? {
        switch text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "true", "1": return true
        case "false", "0": return false
        default: return nil
        }
    }
}

// MARK: - Client

final class TCIClient: RadioBackend, @unchecked Sendable {
    let host: String
    let port: Int

    /// SWR older than this is treated as stale.
    static let swrMaxAge: TimeInterval = 3

    private let lock = NSLock()

    // Wszystkie pola poniżej chronione przez `lock`.
    private var session: URLSession?
    private var task: URLSessionWebSocketTask?
    private var buffer = ""
    private var connected = false
    private var ready = false
    private var closing = false
    private var handshakeSemaphore: DispatchSemaphore?
    private var connectFailure: String?

    private var frequency: Int?
    private var modulation: String?          // nazwa TCI, małe litery
    private var transmitting = false         // ostatni stan trx (z serwera lub nasze "false")
    private var txEnable: Bool?
    private var receiveOnly: Bool?
    private var split: Bool?
    private var modulations: [String] = []
    private var protocolName: String?
    private var deviceName: String?
    private var lastSWR: Double?
    private var lastSWRTime: Date?
    private var keyedByUs = false

    private var logHandler: (@Sendable (String) -> Void)?
    private var disconnectHandler: (@Sendable (String) -> Void)?
    private var outgoingOverride: (@Sendable (String) -> Void)?

    /// Delay before the second identical "modulation" command (a band change
    /// in the radio app may restore that band's saved mode). Internal for tests.
    var modeRepeatDelay: TimeInterval {
        get { locked { _modeRepeatDelay } }
        set { locked { _modeRepeatDelay = newValue } }
    }
    private var _modeRepeatDelay: TimeInterval = 0.4

    init(host: String, port: Int) {
        self.host = host
        self.port = port
    }

    deinit {
        task?.cancel(with: .goingAway, reason: nil)
        session?.invalidateAndCancel()
    }

    // MARK: Public properties

    var isConnected: Bool {
        locked { connected }
    }

    var onLog: (@Sendable (String) -> Void)? {
        get { locked { logHandler } }
        set { locked { logHandler = newValue } }
    }

    var onDisconnect: (@Sendable (String) -> Void)? {
        get { locked { disconnectHandler } }
        set { locked { disconnectHandler = newValue } }
    }

    var serverDescription: String? {
        locked { () -> String? in
            let parts = [protocolName, deviceName].compactMap { $0 }.filter { !$0.isEmpty }
            return parts.isEmpty ? nil : parts.joined(separator: ", ")
        }
    }

    /// Test hook: when set, outgoing commands go here instead of the WebSocket.
    var outgoingForTesting: (@Sendable (String) -> Void)? {
        get { locked { outgoingOverride } }
        set { locked { outgoingOverride = newValue } }
    }

    // MARK: Connection

    /// Opens the WebSocket (URLSessionWebSocketTask) and waits until "ready;" or the first "vfo:0,0,<hz>;".
    /// Blocks the calling thread (never call on main); throws on timeout or connection error.
    func connect(timeout: TimeInterval) throws {
        disconnect()

        let address = "\(host):\(port)"
        guard let url = URL(string: "ws://\(urlHost()):\(port)") else {
            throw TCIConnectError(message: "Invalid TCI server address \(address)")
        }

        let config = URLSessionConfiguration.ephemeral
        // Serwer TCI jest w sieci lokalnej: bez proxy systemowego.
        config.connectionProxyDictionary = [AnyHashable: Any]()
        let newSession = URLSession(configuration: config)
        let newTask = newSession.webSocketTask(with: url)
        let semaphore = DispatchSemaphore(value: 0)

        locked {
            session = newSession
            task = newTask
            buffer = ""
            connected = false
            ready = false
            closing = false
            handshakeSemaphore = semaphore
            connectFailure = nil
            resetRadioStateLocked()
        }

        log("Connecting to TCI server at \(address)")
        newTask.resume()
        receiveNext(on: newTask)

        // Niektóre serwery odpowiadają tylko na zapytania; te są niegroźne.
        for query in ["vfo:0,0;", "modulation:0;", "trx:0;", "split_enable:0;"] {
            transmit(query)
        }

        let waitResult = semaphore.wait(timeout: .now() + max(timeout, 0.1))

        let (isReady, failure) = locked { () -> (Bool, String?) in
            handshakeSemaphore = nil
            return (ready && task === newTask, connectFailure)
        }

        if isReady {
            transmit("tx_sensors_enable:true,200;")
            log("Connected to \(serverDescription ?? "TCI server") at \(address)")
            schedulePing(on: newTask)
            return
        }

        disconnect()
        if waitResult == .timedOut {
            let message = "No answer from the TCI server at \(address) within \(Int(timeout.rounded())) s"
            log(message)
            throw TCIConnectError(message: message)
        }
        let message = "Could not connect to the TCI server at \(address): \(failure ?? "connection closed")"
        log(message)
        throw TCIConnectError(message: message)
    }

    /// Sends "trx:0,false;" first if this client keyed, then closes.
    func disconnect() {
        let (oldTask, oldSession, mustUnkey, override, pending) = locked {
            () -> (URLSessionWebSocketTask?, URLSession?, Bool, (@Sendable (String) -> Void)?, DispatchSemaphore?) in
            let result = (task, session, keyedByUs && connected, outgoingOverride, handshakeSemaphore)
            closing = true
            connected = false
            ready = false
            keyedByUs = false
            transmitting = false
            task = nil
            session = nil
            buffer = ""
            handshakeSemaphore = nil
            if result.4 != nil {
                connectFailure = "disconnected"
            }
            return result
        }

        if mustUnkey {
            log("Unkeying the radio before closing the TCI connection")
            if let override {
                override("trx:0,false;")
            } else if let oldTask {
                let sent = DispatchSemaphore(value: 0)
                oldTask.send(.string("trx:0,false;")) { _ in
                    sent.signal()
                }
                _ = sent.wait(timeout: .now() + 1.0)
            }
        }

        if oldTask != nil {
            oldTask?.cancel(with: .goingAway, reason: nil)
            log("TCI connection closed")
        }
        oldSession?.invalidateAndCancel()
        pending?.signal()
    }

    // MARK: RadioBackend

    func frequencyHz() -> Int? {
        locked { frequency }
    }

    func setFrequency(_ hz: Int) throws {
        try requireConnected()
        locked { frequency = hz }
        transmit("vfo:0,0,\(hz);")
    }

    func hamlibMode() -> String? {
        let current = locked { modulation }
        guard let current else { return nil }
        return TCIMessage.hamlibMode(forTCI: current)
    }

    func setHamlibMode(_ mode: String) throws {
        try requireConnected()
        let (available, delay) = locked { (modulations, _modeRepeatDelay) }
        guard let tci = TCIMessage.tciMode(forHamlib: mode, available: available) else {
            throw RadioBackendError.unsupportedMode(mode)
        }
        locked { modulation = tci }
        let command = "modulation:0,\(tci);"
        transmit(command)
        DispatchQueue.global().asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, self.isConnected else { return }
            self.transmit(command)
        }
    }

    func isTransmitting() -> Bool {
        locked { transmitting }
    }

    func setPTT(_ on: Bool) throws {
        try requireConnected()
        if on {
            let refused = locked { txEnable == false || receiveOnly == true }
            if refused {
                log("The radio app does not allow transmitting (tx_enable is false)")
                throw RadioBackendError.transmitNotAllowed
            }
            locked { keyedByUs = true }
            // Bez ",tci": dźwięk nadawania idzie z wybranego wejścia radia.
            transmit("trx:0,true;")
        } else {
            locked {
                keyedByUs = false
                transmitting = false
            }
            transmit("trx:0,false;")
        }
    }

    func splitEnabled() -> Bool? {
        locked { split }
    }

    func swr() -> Double? {
        locked { () -> Double? in
            guard transmitting, let value = lastSWR, let time = lastSWRTime else { return nil }
            guard Date().timeIntervalSince(time) <= TCIClient.swrMaxAge else { return nil }
            return value
        }
    }

    // MARK: Incoming

    /// Feeds one received text frame (may hold several or partial commands).
    func receive(text: String) {
        let commands = locked { () -> [String] in
            buffer += text
            let result = TCIMessage.split(buffer)
            buffer = result.remainder
            // Zabezpieczenie przed śmieciami bez ';'.
            if buffer.count > 65_536 {
                buffer = ""
            }
            return result.commands
        }
        for command in commands {
            handle(command: command)
        }
    }

    /// Updates local state from one command (without ';').
    func handle(command: String) {
        let (name, args) = TCIMessage.parse(command)
        let readySignal = locked { () -> DispatchSemaphore? in
            switch name {
            case "protocol":
                let joined = args.filter { !$0.isEmpty }.joined(separator: " ")
                protocolName = joined.isEmpty ? nil : joined
            case "device":
                if let first = args.first, !first.isEmpty {
                    deviceName = first
                }
            case "receive_only":
                if let first = args.first, let value = TCIMessage.parseBool(first) {
                    receiveOnly = value
                }
            case "modulations_list":
                modulations = args
                    .map { $0.lowercased() }
                    .filter { !$0.isEmpty }
            case "ready":
                return markReadyLocked()
            case "vfo":
                if args.count >= 3, args[0] == "0", args[1] == "0",
                   let hz = TCIClient.parseHz(args[2]) {
                    frequency = hz
                    return markReadyLocked()
                }
            case "modulation":
                if args.count >= 2, args[0] == "0", !args[1].isEmpty {
                    modulation = args[1].lowercased()
                }
            case "trx":
                if args.count >= 2, args[0] == "0", let value = TCIMessage.parseBool(args[1]) {
                    transmitting = value
                }
            case "tx_enable":
                if args.count >= 2, args[0] == "0", let value = TCIMessage.parseBool(args[1]) {
                    txEnable = value
                }
            case "split_enable":
                if args.count >= 2, args[0] == "0", let value = TCIMessage.parseBool(args[1]) {
                    split = value
                }
            case "tx_sensors":
                if args.count >= 5, args[0] == "0", let value = Double(args[4]), value.isFinite {
                    lastSWR = value
                    lastSWRTime = Date()
                }
            default:
                break
            }
            return nil
        }
        readySignal?.signal()
    }

    /// Marks the handshake complete; returns the semaphore to signal (outside the lock).
    private func markReadyLocked() -> DispatchSemaphore? {
        guard !closing else { return nil }
        if !ready {
            ready = true
            connected = true
        }
        let semaphore = handshakeSemaphore
        handshakeSemaphore = nil
        return semaphore
    }

    private static func parseHz(_ text: String) -> Int? {
        if let hz = Int(text) {
            return hz
        }
        if let value = Double(text), value.isFinite, abs(value) < 1e12 {
            return Int(value.rounded())
        }
        return nil
    }

    private func receiveNext(on socket: URLSessionWebSocketTask) {
        socket.receive { [weak self] result in
            guard let self else { return }
            switch result {
            case .success(let message):
                switch message {
                case .string(let text):
                    self.receive(text: text)
                case .data:
                    break   // dźwięk/IQ TCI: poza zakresem
                @unknown default:
                    break
                }
                if self.isCurrent(socket) {
                    self.receiveNext(on: socket)
                }
            case .failure(let error):
                self.connectionLost(on: socket, reason: error.localizedDescription)
            }
        }
    }

    private func schedulePing(on socket: URLSessionWebSocketTask) {
        DispatchQueue.global().asyncAfter(deadline: .now() + 10) { [weak self] in
            guard let self, self.isCurrent(socket) else { return }
            socket.sendPing { [weak self] error in
                guard let self else { return }
                if let error {
                    self.connectionLost(on: socket, reason: error.localizedDescription)
                } else {
                    self.schedulePing(on: socket)
                }
            }
        }
    }

    private func connectionLost(on socket: URLSessionWebSocketTask, reason: String) {
        let outcome = locked { () -> (wasConnected: Bool, session: URLSession?, pending: DispatchSemaphore?, handler: (@Sendable (String) -> Void)?)? in
            guard task === socket, !closing else { return nil }
            let result = (wasConnected: connected, session: session, pending: handshakeSemaphore, handler: disconnectHandler)
            connected = false
            ready = false
            keyedByUs = false
            transmitting = false
            task = nil
            session = nil
            buffer = ""
            handshakeSemaphore = nil
            if result.pending != nil {
                connectFailure = reason
            }
            return result
        }
        guard let outcome else { return }
        socket.cancel(with: .goingAway, reason: nil)
        outcome.session?.invalidateAndCancel()
        outcome.pending?.signal()
        if outcome.wasConnected {
            log("TCI connection lost: \(reason)")
            outcome.handler?(reason)
        }
    }

    // MARK: Outgoing

    private func transmit(_ text: String) {
        let normalized = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        // "start;" / "stop;" włączają i wyłączają SDR: nigdy ich nie wysyłamy.
        if normalized == "start;" || normalized == "stop;" {
            return
        }
        let (socket, override) = locked { (task, outgoingOverride) }
        if let override {
            override(text)
            return
        }
        guard let socket else { return }
        socket.send(.string(text)) { [weak self] error in
            if let error {
                self?.connectionLost(on: socket, reason: error.localizedDescription)
            }
        }
    }

    // MARK: Helpers

    private func requireConnected() throws {
        if !isConnected {
            throw RadioBackendError.notConnected
        }
    }

    private func isCurrent(_ socket: URLSessionWebSocketTask) -> Bool {
        locked { task === socket }
    }

    private func resetRadioStateLocked() {
        frequency = nil
        modulation = nil
        transmitting = false
        txEnable = nil
        receiveOnly = nil
        split = nil
        modulations = []
        protocolName = nil
        deviceName = nil
        lastSWR = nil
        lastSWRTime = nil
        keyedByUs = false
    }

    private func urlHost() -> String {
        let trimmed = host.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            return "127.0.0.1"
        }
        if trimmed.contains(":") && !trimmed.hasPrefix("[") {
            return "[\(trimmed)]"
        }
        return trimmed
    }

    private func log(_ message: String) {
        let handler = locked { logHandler }
        handler?(message)
    }

    private func locked<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body()
    }
}
