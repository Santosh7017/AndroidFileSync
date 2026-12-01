import Foundation
import Network

/// A direct DNS question with the QU bit requests a fresh unicast answer from
/// an advertised receiver. It never opens a Quick Share transfer connection.
final class QuickShareReceiverProbe: @unchecked Sendable {
    struct Service: Equatable {
        let name: String
        let port: UInt16
        let txt: [String: String]
    }

    struct Replies {
        private var advertised: [String: String] = [:]
        private var ports: [String: UInt16] = [:]
        private var records: [String: [String: String]] = [:]
        private var sawPTR = false
        static let owner = "_FC9F5ED42C8A._tcp.local"

        var services: [Service]? {
            guard sawPTR, advertised.keys.allSatisfy({ ports[$0] != nil && records[$0]?["n"] != nil }) else { return nil }
            return advertised.keys.sorted().compactMap { fullname in
                guard let name = advertised[fullname],
                      let port = ports[fullname], let txt = records[fullname] else { return nil }
                return Service(name: name, port: port, txt: txt)
            }
        }

        mutating func ingest(_ packet: Data, requestID: UInt16) {
            let bytes = Array(packet)
            guard bytes.count >= 12, bytes.count <= 9_000 else { return }
            func word(_ at: Int) -> Int { Int(bytes[at]) << 8 | Int(bytes[at + 1]) }
            guard word(0) == 0 || word(0) == Int(requestID),
                  word(2) & 0xFA0F == 0x8000 else { return }
            let count = word(6) + word(8) + word(10)
            guard word(4) <= 64, count <= 256 else { return }
            func name(_ start: Int) -> (String, Int)? {
                var at = start
                var end: Int?
                var visited: Set<Int> = []
                var labels: [String] = []
                while at < bytes.count, visited.insert(at).inserted, visited.count <= 128 {
                    let length = Int(bytes[at])
                    if length == 0 { return (labels.joined(separator: "."), end ?? at + 1) }
                    if length & 0xC0 == 0xC0 {
                        guard at + 1 < bytes.count else { return nil }
                        if end == nil { end = at + 2 }
                        at = (length & 0x3F) << 8 | Int(bytes[at + 1])
                    } else {
                        guard length <= 63, at + 1 + length <= bytes.count,
                              let label = String(bytes: bytes[(at + 1)..<(at + 1 + length)], encoding: .utf8) else { return nil }
                        labels.append(label)
                        at += 1 + length
                    }
                }
                return nil
            }
            var at = 12
            for _ in 0..<word(4) {
                guard let (_, end) = name(at), end + 4 <= bytes.count else { return }
                at = end + 4
            }
            var next = self
            for _ in 0..<count {
                guard let (owner, end) = name(at), end + 10 <= bytes.count else { return }
                let type = word(end)
                let recordClass = word(end + 2) & 0x7FFF
                let ttl = UInt32(word(end + 4)) << 16 | UInt32(word(end + 6))
                let length = word(end + 8)
                at = end + 10
                guard at + length <= bytes.count else { return }
                if recordClass == 1 {
                    if type == 12, owner.lowercased() == Self.owner.lowercased() {
                        guard let (target, targetEnd) = name(at), targetEnd <= at + length,
                              let service = target.split(separator: ".").first.map(String.init),
                              EndpointInfoCodec.decodeServiceName(service) != nil,
                              target.lowercased().hasSuffix("." + Self.owner.lowercased()) else { return }
                        next.sawPTR = true
                        if ttl > 0 { next.advertised[target.lowercased()] = service }
                        else { next.advertised.removeValue(forKey: target.lowercased()) }
                    } else if type == 33, owner.lowercased().hasSuffix("." + Self.owner.lowercased()) {
                        guard length >= 7, let (_, targetEnd) = name(at + 6), targetEnd <= at + length else { return }
                        if ttl > 0, word(at + 4) > 0 { next.ports[owner.lowercased()] = UInt16(word(at + 4)) }
                        else { next.ports.removeValue(forKey: owner.lowercased()) }
                    } else if type == 16, owner.lowercased().hasSuffix("." + Self.owner.lowercased()) {
                        var offset = at
                        var txt: [String: String] = [:]
                        while offset < at + length {
                            let size = Int(bytes[offset])
                            offset += 1
                            guard offset + size <= at + length,
                                  let item = String(bytes: bytes[offset..<(offset + size)], encoding: .utf8) else { return }
                            if let separator = item.firstIndex(of: "=") {
                                txt[String(item[..<separator])] = String(item[item.index(after: separator)...])
                            }
                            offset += size
                        }
                        if let encoded = txt["n"],
                           let data = Data.fromQuickShareURLSafeBase64(encoded),
                           (try? QuickShareEndpointInfo(data: data)) != nil {
                            next.records[owner.lowercased()] = ttl > 0 ? txt : nil
                        }
                    }
                }
                at += length
            }
            self = next
        }
    }

    static func question(requestID: UInt16) -> Data {
        var data = Data([UInt8(requestID >> 8), UInt8(requestID & 255), 0, 0, 0, 1, 0, 0, 0, 0, 0, 0])
        for label in Replies.owner.split(separator: ".") {
            data.append(UInt8(label.utf8.count))
            data.append(contentsOf: label.utf8)
        }
        data.append(contentsOf: [0, 0, 12, 0x80, 1])
        return data
    }

    private let connection: NWConnection
    private let queue: DispatchQueue
    private let requestID = UInt16.random(in: 1...UInt16.max)
    private let completion: ([Service]?) -> Void
    private var replies = Replies()
    private var timeout: DispatchWorkItem?
    private var finished = false

    init(address: IPv4Address, interface: NWInterface?, queue: DispatchQueue,
         completion: @escaping ([Service]?) -> Void) {
        self.queue = queue
        self.completion = completion
        let parameters = NWParameters.udp
        parameters.requiredInterface = interface
        self.connection = NWConnection(host: .ipv4(address), port: 5353, using: parameters)
    }

    func start() {
        let work = DispatchWorkItem { [weak self] in self?.finish(self?.replies.services) }
        timeout = work
        queue.asyncAfter(deadline: .now() + 1.5, execute: work)
        connection.stateUpdateHandler = { [weak self] state in
            guard let self, !self.finished else { return }
            switch state {
            case .ready:
                self.connection.send(content: Self.question(requestID: self.requestID), completion: .contentProcessed { [weak self] error in
                    guard let self else { return }
                    if error != nil { self.finish(nil) } else { self.receive() }
                })
            case .failed, .cancelled:
                self.finish(nil)
            default:
                break
            }
        }
        connection.start(queue: queue)
    }

    func cancel() {
        finished = true
        timeout?.cancel()
        connection.stateUpdateHandler = nil
        connection.cancel()
    }

    private func receive() {
        guard !finished else { return }
        connection.receiveMessage { [weak self] data, _, _, error in
            guard let self, !self.finished else { return }
            if let data { self.replies.ingest(data, requestID: self.requestID) }
            if let services = self.replies.services { self.finish(services) }
            else if error != nil { self.finish(nil) }
            else { self.receive() }
        }
    }

    private func finish(_ services: [Service]?) {
        guard !finished else { return }
        cancel()
        completion(services)
    }
}

/// Nonresponders retain normal Bonjour discovery until direct DNS capability
/// has been demonstrated. Two misses then suppress cached advertisements.
struct QuickShareReceiverAvailability {
    private(set) var services: [QuickShareReceiverProbe.Service]?
    private(set) var misses = 0

    mutating func received(_ response: [QuickShareReceiverProbe.Service]?) {
        if let response { services = response; misses = 0 }
        else if services != nil {
            misses += 1
            if misses >= 2 { services = [] }
        }
    }

    mutating func failedConnection() { services = []; misses = 2 }
}
