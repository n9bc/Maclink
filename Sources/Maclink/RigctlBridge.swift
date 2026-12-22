import Foundation
import Darwin

/// Błąd uruchamiania mostka rigctld (gniazdo, bind, listen).
struct RigctlBridgeError: Error, LocalizedError, Equatable {
    let message: String
    var errorDescription: String? { message }
}

/// Serwer zgodny z Hamlib rigctld na 127.0.0.1, który tłumaczy polecenia na wywołania
/// `RadioBackend` (dziś: TCI). Dzięki temu modemy (XaraNext, Mercury, ION-HF, Data2G, Pat dla
/// ARDOP – biblioteka Hamlib z modelem 2, NET rigctl) i sam MacLink (RigctlClient) sterują
/// radiem SDR tak samo jak przez prawdziwy rigctld.
///
/// Protokół: jedno polecenie na linię (tak wysyłają RigctlClient i netrigctl z Hamlib).
/// Krótkie (`f`, `T 1`) i długie (`\get_freq`, `\set_ptt 1`) nazwy, opcjonalny prefiks
/// odpowiedzi rozszerzonej `+` albo separator `;`, `|`, `,` (jak w rigctl_parse.c).
/// Odpowiedzi jak rigctld: polecenia „get” zwracają linie wartości, „set” – `RPRT 0`,
/// błąd – `RPRT <ujemny kod>` z tabeli rig_errcode_e:
/// - `-1` (RIG_EINVAL): zły argument albo tryb bez odpowiednika w radiu,
/// - `-6` (RIG_EIO): brak połączenia z radiem albo wartość jeszcze nieznana,
/// - `-9` (RIG_ERJCTED): radio odmówiło (np. nadawanie niedozwolone) lub inny błąd,
/// - `-11` (RIG_ENAVAIL): polecenie nieobsługiwane przez mostek (repeater, CTCSS, poziomy…).
/// `\chk_vfo` odpowiada `0` (tryb VFO wyłączony), a `\dump_state` – stanem w protokole 1,
/// który przyjmuje `netrigctl_open` z Hamlib 4.x.
final class RigctlBridge: @unchecked Sendable {

    // MARK: Kody błędów Hamlib (rig_errcode_e, ze znakiem minus jak w odpowiedzi RPRT)

    enum Code {
        static let invalid = -1        // RIG_EINVAL
        static let io = -6             // RIG_EIO
        static let rejected = -9       // RIG_ERJCTED
        static let notAvailable = -11  // RIG_ENAVAIL
    }

    private let backend: RadioBackend
    private let lock = NSLock()
    private let group = DispatchGroup()
    private var listenFD: Int32 = -1
    private var boundPort = 0
    private var stopped = true
    private var clientFDs = Set<Int32>()
    private var _onLog: (@Sendable (String) -> Void)?

    /// Najdłuższa linia polecenia; dłuższa oznacza śmieci i kończy połączenie.
    static let maxLineBytes = 4096

    init(backend: RadioBackend) {
        self.backend = backend
    }

    deinit {
        stop()
    }

    var onLog: (@Sendable (String) -> Void)? {
        get {
            lock.lock(); defer { lock.unlock() }
            return _onLog
        }
        set {
            lock.lock()
            _onLog = newValue
            lock.unlock()
        }
    }

    private func log(_ message: String) {
        let sink = onLog
        sink?(message)
    }

    // MARK: Start i stop

    /// Wiąże 127.0.0.1 na `port` (0 = wolny port wybrany przez system) i zaczyna przyjmować
    /// połączenia. Zwraca port. Ponowne wywołanie przy działającym mostku zwraca ten sam port.
    func start(port: Int) throws -> Int {
        guard (0...65535).contains(port) else {
            throw RigctlBridgeError(message: "rigctl bridge: invalid port \(port)")
        }
        lock.lock()
        if !stopped && listenFD >= 0 {
            let existing = boundPort
            lock.unlock()
            return existing
        }
        lock.unlock()

        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw RigctlBridgeError(message: "rigctl bridge: socket: \(String(cString: strerror(errno)))")
        }
        var on: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &on, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = UInt16(port).bigEndian
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0 else {
            let message = String(cString: strerror(errno))
            _ = Darwin.close(fd)
            throw RigctlBridgeError(message: "rigctl bridge: bind 127.0.0.1:\(port): \(message)")
        }
        guard Darwin.listen(fd, 16) == 0 else {
            let message = String(cString: strerror(errno))
            _ = Darwin.close(fd)
            throw RigctlBridgeError(message: "rigctl bridge: listen: \(message)")
        }

        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let named = withUnsafeMutablePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(fd, $0, &length)
            }
        }
        guard named == 0 else {
            let message = String(cString: strerror(errno))
            _ = Darwin.close(fd)
            throw RigctlBridgeError(message: "rigctl bridge: getsockname: \(message)")
        }
        let actualPort = Int(UInt16(bigEndian: addr.sin_port))

        lock.lock()
        listenFD = fd
        boundPort = actualPort
        stopped = false
        group.enter()
        lock.unlock()

        let thread = Thread { [self] in
            self.acceptLoop(listenFD: fd)
        }
        thread.name = "Maclink rigctl bridge"
        thread.start()
        log("rigctl bridge listening on 127.0.0.1:\(actualPort)")
        return actualPort
    }

    /// Zamyka nasłuch i wszystkie połączenia; czeka (do 2 s) na koniec wątków.
    func stop() {
        lock.lock()
        if stopped {
            lock.unlock()
            return
        }
        stopped = true
        for fd in clientFDs {
            _ = Darwin.shutdown(fd, SHUT_RDWR)
        }
        let fd = listenFD
        listenFD = -1
        lock.unlock()

        // Pętla przyjmowania sprawdza `stopped` co 100 ms; wątki klientów budzi shutdown.
        _ = group.wait(timeout: .now() + 2)
        if fd >= 0 { _ = Darwin.close(fd) }
        log("rigctl bridge stopped")
    }

    private var isStopped: Bool {
        lock.lock(); defer { lock.unlock() }
        return stopped
    }

    private func acceptLoop(listenFD fd: Int32) {
        defer { group.leave() }
        while !isStopped {
            var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let ready = Darwin.poll(&pfd, 1, 100)
            if ready <= 0 { continue }
            let client = Darwin.accept(fd, nil, nil)
            if client < 0 { continue }
            var on: Int32 = 1
            _ = setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))

            lock.lock()
            if stopped {
                lock.unlock()
                _ = Darwin.close(client)
                break
            }
            clientFDs.insert(client)
            group.enter()
            lock.unlock()

            let thread = Thread { [self] in
                self.serve(client)
                // Najpierw usunięcie ze zbioru (pod blokadą), potem close: stop() nie zrobi
                // shutdown na numerze deskryptora, który mógł już zostać użyty ponownie.
                self.lock.lock()
                self.clientFDs.remove(client)
                self.lock.unlock()
                _ = Darwin.close(client)
                self.group.leave()
            }
            thread.name = "Maclink rigctl bridge client"
            thread.start()
        }
    }

    // MARK: Obsługa połączenia

    private func serve(_ fd: Int32) {
        var pending = [UInt8]()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            let n = buffer.withUnsafeMutableBytes { Darwin.recv(fd, $0.baseAddress, $0.count, 0) }
            if n < 0 && errno == EINTR { continue }
            if n <= 0 { return }
            pending.append(contentsOf: buffer[0..<n])

            while let newline = pending.firstIndex(of: UInt8(ascii: "\n")) {
                let line = String(decoding: pending[pending.startIndex..<newline], as: UTF8.self)
                pending.removeSubrange(pending.startIndex...newline)
                let reply = respond(to: line)
                if !reply.text.isEmpty && !RigctlBridge.sendAll(fd, reply.text) { return }
                if reply.quit { return }
            }
            if pending.count > RigctlBridge.maxLineBytes {
                log("rigctl bridge: line too long, closing connection")
                return
            }
        }
    }

    private static func sendAll(_ fd: Int32, _ text: String) -> Bool {
        let bytes = Array(text.utf8)
        var offset = 0
        while offset < bytes.count {
            let sent = bytes.withUnsafeBytes { raw -> Int in
                Darwin.send(fd, raw.baseAddress!.advanced(by: offset), raw.count - offset, 0)
            }
            if sent < 0 && errno == EINTR { continue }
            if sent <= 0 { return false }
            offset += sent
        }
        return true
    }

    // MARK: Polecenia

    /// Odpowiedź na jedną linię: tekst do wysłania i czy zamknąć połączenie.
    struct Reply: Equatable {
        var text: String
        var quit: Bool
    }

    /// Rozebrane polecenie: długa nazwa Hamlib (np. "set_ptt"), argumenty, tryb odpowiedzi.
    struct Command: Equatable {
        var name: String
        var args: [String]
        var extended: Bool
        var separator: Character
    }

    struct Field: Equatable {
        var label: String
        var value: String
    }

    enum Outcome: Equatable {
        case values([Field])
        case ok
        case error(Int)
        case raw(String)
        case chkVFO
        case quit
    }

    /// Krótkie polecenia rigctld i ich długie nazwy (tests/rigctl_parse.c, test_list).
    static let shortCommands: [Character: String] = [
        "F": "set_freq", "f": "get_freq",
        "M": "set_mode", "m": "get_mode",
        "I": "set_split_freq", "i": "get_split_freq",
        "X": "set_split_mode", "x": "get_split_mode",
        "K": "set_split_freq_mode", "k": "get_split_freq_mode",
        "S": "set_split_vfo", "s": "get_split_vfo",
        "N": "set_ts", "n": "get_ts",
        "L": "set_level", "l": "get_level",
        "U": "set_func", "u": "get_func",
        "P": "set_parm", "p": "get_parm",
        "G": "vfo_op", "g": "scan",
        "A": "set_trn", "a": "get_trn",
        "R": "set_rptr_shift", "r": "get_rptr_shift",
        "O": "set_rptr_offs", "o": "get_rptr_offs",
        "C": "set_ctcss_tone", "c": "get_ctcss_tone",
        "D": "set_dcs_code", "d": "get_dcs_code",
        "V": "set_vfo", "v": "get_vfo",
        "T": "set_ptt", "t": "get_ptt",
        "E": "set_mem", "e": "get_mem",
        "H": "set_channel", "h": "get_channel",
        "B": "set_bank", "_": "get_info",
        "J": "set_rit", "j": "get_rit",
        "Z": "set_xit", "z": "get_xit",
        "Y": "set_ant", "y": "get_ant",
        "w": "send_cmd", "W": "send_cmd_rx",
        "*": "reset", "b": "send_morse",
        "1": "dump_caps", "3": "dump_conf",
        "2": "power2mW", "4": "mW2power",
        "q": "quit", "Q": "quit",
    ]

    /// Znaki, które przed poleceniem włączają odpowiedź rozszerzoną z tym separatorem.
    static let extendedSeparators: Set<Character> = [";", "|", ","]

    /// Nazwy VFO, które klient w trybie VFO dokleja jako pierwszy argument (netrigctl_vfostr).
    static let vfoNames: Set<String> = [
        "VFOA", "VFOB", "VFOC", "CURRVFO", "VFO", "MEM", "MAIN", "SUB",
        "MAINA", "MAINB", "MAINC", "SUBA", "SUBB", "SUBC", "TX", "RX",
    ]

    /// Rozbiera linię; nil dla pustej linii i komentarza.
    static func parse(_ line: String) -> Command? {
        var text = Substring(line.trimmingCharacters(in: .whitespacesAndNewlines))
        guard let first = text.first, first != "#" else { return nil }

        var extended = false
        var separator: Character = "\n"
        if first == "+" {
            extended = true
            text = text.dropFirst()
        } else if extendedSeparators.contains(first) {
            extended = true
            separator = first
            text = text.dropFirst()
        }
        text = text.drop(while: { $0 == " " || $0 == "\t" })
        guard let head = text.first else { return nil }

        let name: String
        let rest: Substring
        if head == "\\" {
            let body = text.dropFirst()
            let end = body.firstIndex(where: { $0 == " " || $0 == "\t" }) ?? body.endIndex
            name = String(body[body.startIndex..<end]).lowercased()
            rest = body[end...]
        } else {
            name = shortCommands[head] ?? String(head)
            rest = text.dropFirst()
        }
        var args = rest.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
        // Argument VFO (np. "f VFOA", "T VFOA 1") pomijamy: mostek ma jeden VFO.
        if name != "set_vfo", let vfo = args.first, vfoNames.contains(vfo.uppercased()) {
            args.removeFirst()
        }
        return Command(name: name, args: args, extended: extended, separator: separator)
    }

    /// Odpowiedź na jedną linię od klienta (pusta dla pustej linii i komentarza).
    func respond(to line: String) -> Reply {
        guard let command = RigctlBridge.parse(line) else {
            return Reply(text: "", quit: false)
        }
        let outcome = execute(command)
        if case .error(let code) = outcome, code != Code.notAvailable {
            log("rigctl bridge: \(line.trimmingCharacters(in: .whitespacesAndNewlines)) → RPRT \(code)")
        }
        let quit: Bool
        if case .quit = outcome { quit = true } else { quit = false }
        return Reply(text: RigctlBridge.format(outcome, for: command), quit: quit)
    }

    func execute(_ command: Command) -> Outcome {
        let args = command.args
        switch command.name {
        case "quit":
            return .quit
        case "chk_vfo":
            return .chkVFO
        case "dump_state":
            return .raw(RigctlBridge.dumpState)
        case "set_vfo_opt":
            // Argumenty VFO i tak są akceptowane (i pomijane), więc tryb VFO niczego nie psuje.
            return .ok
        case "get_powerstat":
            // Hamlib (rig_open) pyta o to przed netrigctl_open. Włączania i wyłączania SDR
            // (`\set_powerstat`, w TCI start/stop) mostek celowo nie obsługuje.
            return .values([Field(label: "Power Status", value: "1")])

        case "get_freq":
            guard let hz = backend.frequencyHz() else { return .error(Code.io) }
            return .values([Field(label: "Frequency", value: String(hz))])
        case "set_freq":
            guard let raw = args.first, let value = Double(raw), value.isFinite,
                  value > 0, value < 1e12 else {
                return .error(Code.invalid)
            }
            let hz = Int(value.rounded())
            return perform { try backend.setFrequency(hz) }

        case "get_mode":
            guard let mode = backend.hamlibMode() else { return .error(Code.io) }
            return .values([
                Field(label: "Mode", value: mode),
                Field(label: "Passband", value: String(RigctlBridge.passband(for: mode))),
            ])
        case "set_mode":
            guard let mode = args.first else { return .error(Code.invalid) }
            if mode == "?" { return .error(Code.notAvailable) }
            let name = mode.uppercased()
            return perform { try backend.setHamlibMode(name) }

        case "get_split_vfo":
            guard let split = backend.splitEnabled() else { return .error(Code.notAvailable) }
            return .values([
                Field(label: "Split", value: split ? "1" : "0"),
                Field(label: "TX VFO", value: split ? "VFOB" : "VFOA"),
            ])

        case "get_ptt":
            return .values([Field(label: "PTT", value: backend.isTransmitting() ? "1" : "0")])
        case "set_ptt":
            // Hamlib wysyła 1 (ON), 2 (ON_MIC) albo 3 (ON_DATA); każda niezerowa wartość to nadawanie.
            guard let raw = args.first, let value = Int(raw) else { return .error(Code.invalid) }
            let on = value != 0
            log("rigctl bridge: PTT \(on ? "on" : "off")")
            return perform { try backend.setPTT(on) }

        case "get_vfo":
            return .values([Field(label: "VFO", value: "VFOA")])
        case "set_vfo":
            guard let vfo = args.first else { return .error(Code.invalid) }
            let accepted: Set<String> = ["VFOA", "CURRVFO", "VFO", "MAIN", "MAINA"]
            return accepted.contains(vfo.uppercased()) ? .ok : .error(Code.notAvailable)

        case "get_level":
            guard let level = args.first else { return .error(Code.invalid) }
            if level.uppercased() == "SWR", let swr = backend.swr() {
                return .values([Field(label: "Level Value", value: String(format: "%.6f", swr))])
            }
            return .error(Code.notAvailable)

        default:
            // Repeater, CTCSS/TSQL (kanały FM), funkcje, poziomy, pamięci itd.: radio przez TCI
            // ich tu nie ma. RigctlClient.setChannel zapisuje odmowę i idzie dalej.
            return .error(Code.notAvailable)
        }
    }

    private func perform(_ body: () throws -> Void) -> Outcome {
        do {
            try body()
            return .ok
        } catch let error as RadioBackendError {
            return .error(RigctlBridge.code(for: error))
        } catch {
            return .error(Code.rejected)
        }
    }

    static func code(for error: RadioBackendError) -> Int {
        if error == .notConnected { return Code.io }
        if error == .transmitNotAllowed { return Code.rejected }
        if case .unsupportedMode = error { return Code.invalid }
        return Code.rejected
    }

    /// Szerokość pasma podawana w odpowiedzi na `m` (radio TCI jej nie zgłasza).
    static func passband(for mode: String) -> Int {
        switch mode.uppercased() {
        case "FM", "PKTFM", "FM-D": return 12000
        case "AM", "PKTAM", "AM-D": return 6000
        case "CW", "CWR": return 500
        default: return 3000
        }
    }

    static func format(_ outcome: Outcome, for command: Command) -> String {
        if !command.extended {
            switch outcome {
            case .values(let fields): return fields.map { $0.value + "\n" }.joined()
            case .ok, .quit: return "RPRT 0\n"
            case .error(let code): return "RPRT \(code)\n"
            case .raw(let text): return text
            case .chkVFO: return "0\n"
            }
        }
        let sep = String(command.separator)
        var header = command.name + ":"
        for arg in command.args { header += " " + arg }
        header += sep
        switch outcome {
        case .values(let fields):
            return header + fields.map { "\($0.label): \($0.value)" + sep }.joined() + "RPRT 0\n"
        case .ok, .quit:
            return header + "RPRT 0\n"
        case .error(let code):
            return header + "RPRT \(code)\n"
        case .raw(let text):
            return header + text + "RPRT 0\n"
        case .chkVFO:
            // rigctld nie dopisuje RPRT po chk_vfo (rigctl_parse.c: cmd != 0xf0).
            return header + "ChkVFO: 0" + (command.separator == "\n" ? "\n" : sep + "\n")
        }
    }

    // MARK: \dump_state

    /// Tryby w zakresach częstotliwości: AM|CW|USB|LSB|FM|CWR|PKTLSB|PKTUSB|PKTFM (bity rig.h).
    static let modeMask = "0x1caf"

    /// Odpowiedź na `\dump_state` w protokole 1, w kolejności czytanej przez netrigctl_open
    /// (Hamlib 4.7.2, rigs/dummy/netrigctl.c): wersja protokołu, model, region ITU, zakresy
    /// RX i TX (7 pól, koniec „0 0 0 0 0 0 0”), kroki strojenia i filtry (koniec „0 0”),
    /// max RIT/XIT/IF shift, announces, przedwzmacniacz, tłumik, 6 masek has_*, potem pary
    /// klucz=wartość zakończone „done”. ptt_type=1 (RIG_PTT_RIG): PTT idzie poleceniem `T`.
    static let dumpState: String = {
        let mask = RigctlBridge.modeMask
        let lines: [String] = [
            "1",                                                  // wersja protokołu
            "2",                                                  // model (NET rigctl)
            "0",                                                  // region ITU (przestarzałe)
            "10000 2000000000 \(mask) -1 -1 0x3 0x0",         // RX: 10 kHz–2 GHz, VFO A|B
            "0 0 0 0 0 0 0",
            "10000 2000000000 \(mask) 1000 100000 0x3 0x0",   // TX: moc w mW
            "0 0 0 0 0 0 0",
            "\(mask) 1",                                      // krok strojenia 1 Hz
            "0 0",
            "0xc0c 3000",                                         // USB, LSB, PKTUSB, PKTLSB
            "0x82 500",                                           // CW, CWR
            "0x1 6000",                                           // AM
            "0x1020 12000",                                       // FM, PKTFM
            "0 0",
            "0",                                                  // max RIT
            "0",                                                  // max XIT
            "0",                                                  // max IF shift
            "0",                                                  // announces
            "0",                                                  // przedwzmacniacz: brak
            "0",                                                  // tłumik: brak
            "0x0",                                                // has_get_func
            "0x0",                                                // has_set_func
            "0x0",                                                // has_get_level
            "0x0",                                                // has_set_level
            "0x0",                                                // has_get_parm
            "0x0",                                                // has_set_parm
            "vfo_ops=0x0",
            "ptt_type=0x1",
            "targetable_vfo=0x0",
            "has_set_vfo=0",
            "has_get_vfo=1",
            "has_set_freq=1",
            "has_get_freq=1",
            "has_set_conf=0",
            "has_get_conf=0",
            "has_power2mW=0",
            "has_mW2power=0",
            "has_get_ant=0",
            "has_set_ant=0",
            "timeout=1000",
            "rig_model=2",
            "rigctld_version=MacLink TCI bridge",
            "done",
        ]
        return lines.joined(separator: "\n") + "\n"
    }()
}
