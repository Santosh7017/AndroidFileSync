import Foundation
import Network

/// The listener owns its TCP socket and Bonjour registration together.
final class QuickShareAdvertiser: @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.androidfilesync.quickshare.advertiser", qos: .utility)
    private let queueKey = DispatchSpecificKey<Bool>()
    private var listener: NWListener?
    private var displayName: String
    private var endpointID: String?
    private var activePort: UInt16 = 0
    private var registeredEndpoints: Set<NWEndpoint> = []
    private var generation = UUID()

    private let onStateChanged: @Sendable (QuickShareAdvertiserState) -> Void
    private let onIncomingConnection: @Sendable (NWConnection) -> Void

    init(
        displayName: String,
        onStateChanged: @escaping @Sendable (QuickShareAdvertiserState) -> Void,
        onIncomingConnection: @escaping @Sendable (NWConnection) -> Void
    ) {
        self.displayName = displayName
        self.onStateChanged = onStateChanged
        self.onIncomingConnection = onIncomingConnection
        queue.setSpecific(key: queueKey, value: true)
    }

    func start(displayName: String? = nil) {
        queue.async { [self] in
            if let displayName { self.displayName = displayName }
            guard listener == nil else { return }
            beginListening()
        }
    }

    func updateDisplayName(_ newName: String) {
        queue.async { [self] in
            guard displayName != newName else { return }
            displayName = newName
            guard let listener, let endpointID else { return }
            do {
                listener.service = try makeService(endpointID: endpointID)
            } catch {
                failLocked(error.localizedDescription)
            }
        }
    }

    func stop() {
        // Shutdown can originate in a synchronous service callback on this queue.
        if DispatchQueue.getSpecific(key: queueKey) == true {
            stopLocked()
        } else {
            queue.sync { stopLocked() }
        }
    }

    private func beginListening() {
        dispatchPrecondition(condition: .onQueue(queue))
        if let problem = QuickShareDiscoverySupport.configurationError(in: Bundle.main.infoDictionary ?? [:]) {
            onStateChanged(.failed(problem))
            return
        }
        do {
            let tcp = NWProtocolTCP.Options()
            tcp.noDelay = true
            let newListener = try NWListener(using: NWParameters(tls: nil, tcp: tcp))
            let newEndpointID = EndpointInfoCodec.generateEndpointID()
            newListener.service = try makeService(endpointID: newEndpointID)
            let runGeneration = UUID()
            generation = runGeneration
            endpointID = newEndpointID
            listener = newListener

            newListener.stateUpdateHandler = { [weak self, weak newListener] state in
                guard let self, let newListener,
                      self.generation == runGeneration, self.listener === newListener else { return }
                switch state {
                case .ready:
                    guard let port = newListener.port else {
                        self.failLocked("Quick Share receiver has no listening port.")
                        return
                    }
                    self.activePort = port.rawValue
                    self.publishStateIfReady()
                case .waiting(let error):
                    self.onStateChanged(.failed(QuickShareDiscoverySupport.message(for: error)))
                case .failed(let error):
                    self.failLocked(QuickShareDiscoverySupport.message(for: error))
                default:
                    break
                }
            }
            newListener.serviceRegistrationUpdateHandler = { [weak self, weak newListener] change in
                guard let self, let newListener,
                      self.generation == runGeneration, self.listener === newListener else { return }
                switch change {
                case .add(let endpoint):
                    self.registeredEndpoints.insert(endpoint)
                    self.publishStateIfReady()
                case .remove(let endpoint):
                    self.registeredEndpoints.remove(endpoint)
                    if self.registeredEndpoints.isEmpty { self.onStateChanged(.starting) }
                @unknown default:
                    break
                }
            }
            newListener.newConnectionHandler = { [weak self, weak newListener] connection in
                guard let self, let newListener,
                      self.generation == runGeneration, self.listener === newListener else {
                    connection.cancel()
                    return
                }
                self.onIncomingConnection(connection)
            }
            newListener.start(queue: queue)
            onStateChanged(.starting)
        } catch {
            failLocked("Could not start Quick Share receiver: \(error.localizedDescription)")
        }
    }

    private func makeService(endpointID: String) throws -> NWListener.Service {
        let name = try EndpointInfoCodec.encodeServiceName(endpointID: endpointID)
        let info = try QuickShareEndpointInfo(deviceType: .laptop, name: displayName)
        let value = try info.serialize(forTXTRecord: true).quickShareURLSafeBase64EncodedString()
        let txtRecord = NWTXTRecord(["n": value])
        var service = NWListener.Service(name: name, type: QuickShareEndpointInfo.serviceType, txtRecord: txtRecord)
        // Renaming a Base64 instance would make its endpoint ID undecodable.
        service.noAutoRename = true
        return service
    }

    private func publishStateIfReady() {
        guard !registeredEndpoints.isEmpty, activePort > 0, let endpointID else { return }
        onStateChanged(.advertising(endpointID: endpointID, port: activePort))
    }

    private func failLocked(_ reason: String) {
        stopInternal()
        onStateChanged(.failed(reason))
    }

    private func stopLocked() {
        if listener != nil { onStateChanged(.stopping) }
        stopInternal()
        onStateChanged(.disabled)
    }

    private func stopInternal() {
        generation = UUID()
        activePort = 0
        endpointID = nil
        registeredEndpoints.removeAll()
        listener?.stateUpdateHandler = nil
        listener?.serviceRegistrationUpdateHandler = nil
        listener?.newConnectionHandler = nil
        listener?.cancel()
        listener = nil
    }
}
