import Foundation
import Darwin

/// Mały serwer TCP do testów: nasłuchuje na 127.0.0.1 na porcie przydzielonym przez system,
/// każde przyjęte połączenie obsługuje osobny wątek z podanym handlerem.
/// Gniazda BSD zamiast Network.framework, żeby nie testować kodu sieciowego tym samym API.
final class FakeTCPServer: @unchecked Sendable {
    typealias Handler = @Sendable (_ fd: Int32, _ server: FakeTCPServer) -> Void

    let port: Int
    private let listenFD: Int32
    private let handler: Handler
    private let lock = NSLock()
    private let group = DispatchGroup()
    private var clientFDs = Set<Int32>()
    private var stopped = false
    private var _acceptCount = 0
    private var _log = [String]()

    struct SocketError: Error, CustomStringConvertible {
        let call: String
        let code: Int32
        var description: String { "\(call): \(String(cString: strerror(code)))" }
    }

    init(handler: @escaping Handler) throws {
        let (fd, port) = try FakeTCPServer.bindLoopback(listen: true)
        self.listenFD = fd
        self.port = port
        self.handler = handler
        group.enter()
        let thread = Thread { [self] in
            self.acceptLoop()
        }
        thread.start()
    }

    /// Liczba przyjętych połączeń od startu.
    var acceptCount: Int {
        lock.lock(); defer { lock.unlock() }
        return _acceptCount
    }

    /// Liczba połączeń, których handler jeszcze działa.
    var activeConnections: Int {
        lock.lock(); defer { lock.unlock() }
        return clientFDs.count
    }

    /// Zapisane przez handler wpisy (np. odebrane polecenia), w kolejności.
    var log: [String] {
        lock.lock(); defer { lock.unlock() }
        return _log
    }

    func record(_ entry: String) {
        lock.lock(); defer { lock.unlock() }
        _log.append(entry)
    }

    /// Zamyka nasłuch i wszystkie połączenia, czeka na koniec wątków.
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
        lock.unlock()
        _ = group.wait(timeout: .now() + 2)
        _ = Darwin.close(listenFD)
    }

    private var isStopped: Bool {
        lock.lock(); defer { lock.unlock() }
        return stopped
    }

    private func acceptLoop() {
        defer { group.leave() }
        while !isStopped {
            var pfd = pollfd(fd: listenFD, events: Int16(POLLIN), revents: 0)
            let ready = Darwin.poll(&pfd, 1, 20)
            if ready <= 0 { continue }
            let client = Darwin.accept(listenFD, nil, nil)
            if client < 0 { continue }
            FakeTCPServer.disableSigpipe(client)

            lock.lock()
            if stopped {
                lock.unlock()
                _ = Darwin.close(client)
                break
            }
            clientFDs.insert(client)
            _acceptCount += 1
            group.enter()
            lock.unlock()

            let thread = Thread { [self] in
                self.handler(client, self)
                // Najpierw usunięcie ze zbioru (pod blokadą), potem close: stop() nie zrobi
                // shutdown na numerze deskryptora, który mógł już zostać użyty ponownie.
                self.lock.lock()
                self.clientFDs.remove(client)
                self.lock.unlock()
                _ = Darwin.close(client)
                self.group.leave()
            }
            thread.start()
        }
    }

    // MARK: Pomocnicze funkcje gniazd

    static func disableSigpipe(_ fd: Int32) {
        var on: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
    }

    /// Gniazdo związane z 127.0.0.1 na porcie wybranym przez system.
    static func bindLoopback(listen: Bool) throws -> (fd: Int32, port: Int) {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw SocketError(call: "socket", code: errno) }
        var on: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &on, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0 else {
            let code = errno
            _ = Darwin.close(fd)
            throw SocketError(call: "bind", code: code)
        }
        if listen {
            guard Darwin.listen(fd, 16) == 0 else {
                let code = errno
                _ = Darwin.close(fd)
                throw SocketError(call: "listen", code: code)
            }
        }

        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let named = withUnsafeMutablePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(fd, $0, &length)
            }
        }
        guard named == 0 else {
            let code = errno
            _ = Darwin.close(fd)
            throw SocketError(call: "getsockname", code: code)
        }
        return (fd, Int(UInt16(bigEndian: addr.sin_port)))
    }

    /// Port, na którym w tej chwili nic nie nasłuchuje (system go przydzielił i zwolnił).
    static func freePort() throws -> Int {
        let (fd, port) = try bindLoopback(listen: false)
        _ = Darwin.close(fd)
        return port
    }

    /// Łączy się z 127.0.0.1:port; przy odmowie ponawia do upływu `timeout`
    /// (np. gdy nasłuch startuje asynchronicznie). Zwraca deskryptor albo nil.
    static func connect(port: Int, timeout: TimeInterval = 2) -> Int32? {
        let deadline = Date().addingTimeInterval(timeout)
        repeat {
            let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
            if fd < 0 { return nil }
            disableSigpipe(fd)
            var tv = timeval(tv_sec: 2, tv_usec: 0)
            _ = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

            var addr = sockaddr_in()
            addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = UInt16(port).bigEndian
            addr.sin_addr.s_addr = inet_addr("127.0.0.1")
            let rc = withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            if rc == 0 { return fd }
            _ = Darwin.close(fd)
            usleep(20_000)
        } while Date() < deadline
        return nil
    }

    @discardableResult
    static func sendAll(_ fd: Int32, _ bytes: [UInt8]) -> Bool {
        var offset = 0
        while offset < bytes.count {
            let n = bytes[offset...].withUnsafeBytes { Darwin.send(fd, $0.baseAddress, $0.count, 0) }
            if n <= 0 { return false }
            offset += n
        }
        return true
    }

    @discardableResult
    static func sendAll(_ fd: Int32, _ text: String) -> Bool {
        sendAll(fd, Array(text.utf8))
    }

    /// Odczyt dokładnie `count` bajtów (albo mniej, gdy połączenie się skończy lub minie SO_RCVTIMEO).
    static func read(_ fd: Int32, count: Int) -> [UInt8] {
        var result = [UInt8]()
        var chunk = [UInt8](repeating: 0, count: 4096)
        while result.count < count {
            let wanted = min(chunk.count, count - result.count)
            let n = chunk.withUnsafeMutableBytes { Darwin.recv(fd, $0.baseAddress, wanted, 0) }
            if n <= 0 { break }
            result.append(contentsOf: chunk[0..<n])
        }
        return result
    }
}

/// Czyta z gniazda linie zakończone "\n" (bez znaku końca linii).
struct SocketLineReader {
    let fd: Int32
    private var buffer = [UInt8]()

    init(fd: Int32) {
        self.fd = fd
    }

    /// Następna linia albo nil, gdy druga strona zamknęła połączenie.
    mutating func next() -> String? {
        while true {
            if let index = buffer.firstIndex(of: UInt8(ascii: "\n")) {
                let line = Array(buffer[..<index])
                buffer.removeSubrange(...index)
                return String(decoding: line, as: UTF8.self)
                    .trimmingCharacters(in: CharacterSet(charactersIn: "\r"))
            }
            var chunk = [UInt8](repeating: 0, count: 1024)
            let n = chunk.withUnsafeMutableBytes { Darwin.recv(fd, $0.baseAddress, $0.count, 0) }
            if n <= 0 { return nil }
            buffer.append(contentsOf: chunk[0..<n])
        }
    }
}

/// Czeka (aktywnie, krótkimi krokami), aż warunek będzie spełniony. Zwraca, czy się udało.
func pollUntil(timeout: TimeInterval = 1, _ condition: () -> Bool) -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while !condition() {
        if Date() > deadline { return false }
        usleep(10_000)
    }
    return true
}
