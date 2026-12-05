import Foundation
import Network

/// Stateful incremental decoder for 4-byte unsigned big-endian length-prefixed protobuf frames.
/// Handles split headers, split bodies, coalesced frames, and trailing incomplete fragments at EOF.
public struct LengthPrefixedFrameDecoder: Sendable {
    public let maxFrameLength: Int
    private var buffer = Data()

    public init(maxFrameLength: Int = QuickShareConfiguration.default.maxFrameLength) {
        self.maxFrameLength = max(1, maxFrameLength)
    }

    public var hasIncompleteFrame: Bool {
        !buffer.isEmpty
    }

    public mutating func append(_ chunk: Data) throws -> [Data] {
        guard !chunk.isEmpty else { return [] }
        // Bound accumulated bytes to prevent unbounded growth from adversarial packets
        if buffer.count + chunk.count > maxFrameLength + 4 + chunk.count {
            throw QuickShareCoreError.protocolError("Frame buffer overflow")
        }
        buffer.append(chunk)

        var frames: [Data] = []
        var cursor = 0

        while buffer.count - cursor >= 4 {
            let b0 = UInt32(buffer[buffer.startIndex + cursor])
            let b1 = UInt32(buffer[buffer.startIndex + cursor + 1])
            let b2 = UInt32(buffer[buffer.startIndex + cursor + 2])
            let b3 = UInt32(buffer[buffer.startIndex + cursor + 3])
            let frameLength = (b0 << 24) | (b1 << 16) | (b2 << 8) | b3

            guard frameLength > 0 else {
                buffer.removeAll(keepingCapacity: false)
                throw QuickShareCoreError.protocolError("Zero-length frame is invalid")
            }
            guard frameLength <= UInt32(maxFrameLength) else {
                buffer.removeAll(keepingCapacity: false)
                throw QuickShareCoreError.protocolError("Frame length \(frameLength) exceeds maximum \(maxFrameLength)")
            }

            let totalRequired = 4 + Int(frameLength)
            guard buffer.count - cursor >= totalRequired else {
                break
            }

            let bodyStart = buffer.index(buffer.startIndex, offsetBy: cursor + 4)
            let bodyEnd = buffer.index(bodyStart, offsetBy: Int(frameLength))
            frames.append(Data(buffer[bodyStart..<bodyEnd]))
            cursor += totalRequired
        }

        if cursor > 0 {
            if cursor == buffer.count {
                buffer.removeAll(keepingCapacity: true)
            } else {
                buffer.removeFirst(cursor)
            }
        }
        return frames
    }
}

public enum LengthPrefixedFrameEncoder {
    public static func encode(_ payload: Data, maxFrameLength: Int = QuickShareConfiguration.default.maxFrameLength) throws -> Data {
        guard !payload.isEmpty else {
            throw QuickShareCoreError.protocolError("Cannot encode empty frame")
        }
        guard payload.count <= maxFrameLength else {
            throw QuickShareCoreError.protocolError("Outbound frame size \(payload.count) exceeds limit \(maxFrameLength)")
        }
        let len = UInt32(payload.count)
        var framed = Data(capacity: 4 + payload.count)
        framed.append(UInt8((len >> 24) & 0xFF))
        framed.append(UInt8((len >> 16) & 0xFF))
        framed.append(UInt8((len >> 8) & 0xFF))
        framed.append(UInt8(len & 0xFF))
        framed.append(payload)
        return framed
    }
}

/// Ordered length-prefixed transport over `NWConnection`.
/// All public methods must be called from `queue` (or synchronize via `queue`).
final class LengthPrefixedConnection: @unchecked Sendable {
    private let connection: NWConnection
    private let queue: DispatchQueue
    private let maxFrameLength: Int
    private let onDiagnostic: @Sendable (String) -> Void
    private let diagnostics: QuickShareDiagnostics
    private var decoder: LengthPrefixedFrameDecoder

    private var onReadyHandler: (() -> Void)?
    private var onFrameHandler: ((Data) -> Void)?
    private var onClosedHandler: ((Error?) -> Void)?

    private var isStarted = false
    private var isClosing = false
    private var isClosed = false
    private var inFlightSends = 0
    private var closeAfterDrain = false
    private var closeCompletionTimeoutWork: DispatchWorkItem?
    private var pendingDrainWaiters: [(@Sendable (Error?) -> Void)] = []
    private var lastWriteError: Error?

    init(
        connection: NWConnection,
        queue: DispatchQueue,
        maxFrameLength: Int = QuickShareConfiguration.default.maxFrameLength,
        diagnostics: QuickShareDiagnostics = QuickShareDiagnostics(),
        onDiagnostic: @escaping @Sendable (String) -> Void = { _ in }
    ) {
        self.connection = connection
        self.queue = queue
        self.maxFrameLength = maxFrameLength
        self.onDiagnostic = onDiagnostic
        self.diagnostics = diagnostics
        self.decoder = LengthPrefixedFrameDecoder(maxFrameLength: maxFrameLength)
    }

    private func diagnostic(_ message: @autoclosure () -> String) {
        diagnostics.log(message(), to: onDiagnostic)
    }

    func start(
        onReady: @escaping () -> Void,
        onFrame: @escaping (Data) -> Void,
        onClosed: @escaping (Error?) -> Void
    ) {
        dispatchPrecondition(condition: .onQueue(queue))
        guard !isStarted else { return }
        isStarted = true
        self.onReadyHandler = onReady
        self.onFrameHandler = onFrame
        self.onClosedHandler = onClosed

        connection.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            dispatchPrecondition(condition: .onQueue(self.queue))
            self.diagnostic("TCP state=\(QuickShareDiagnostics.stateSummary(state)) \(self.diagnostics.endpointSummary(self.connection.endpoint))")
            switch state {
            case .ready:
                if let path = self.connection.currentPath {
                    self.diagnostic("TCP path status=\(path.status) interfaces=\(path.availableInterfaces.map { "\($0.name):\($0.type)" }) local=\(self.diagnostics.endpointSummary(path.localEndpoint)) remote=\(self.diagnostics.endpointSummary(path.remoteEndpoint))")
                }
                self.onReadyHandler?()
                self.receiveLoop()
            case .failed(let nwError):
                self.terminate(with: Self.mapNWError(nwError))
            case .waiting(let nwError):
                // On macOS local-network denial or unroutable peer, waiting carries POSIX/Policy error details
                if Self.isLocalNetworkDenied(nwError) {
                    self.terminate(with: QuickShareCoreError.localNetworkPermissionDenied(
                        "Local Network permission is required for Quick Share. Allow AndroidFileSync in System Settings → Privacy & Security → Local Network."
                    ))
                }
            case .cancelled:
                self.terminate(with: nil)
            default:
                break
            }
        }
        connection.start(queue: queue)
    }

    /// Sends one length-prefixed frame in FIFO order. Callers run on `queue`.
    func sendFrame(_ payload: Data, completion: ((Error?) -> Void)? = nil) {
        dispatchPrecondition(condition: .onQueue(queue))
        guard !isClosed, !isClosing else {
            completion?(QuickShareCoreError.network("Connection already closing"))
            return
        }
        let framed: Data
        do {
            framed = try LengthPrefixedFrameEncoder.encode(payload, maxFrameLength: maxFrameLength)
        } catch {
            completion?(error)
            terminate(with: error)
            return
        }

        inFlightSends += 1
        connection.send(content: framed, completion: .contentProcessed { [weak self] nwError in
            guard let self else { return }
            dispatchPrecondition(condition: .onQueue(self.queue))
            self.inFlightSends = max(0, self.inFlightSends - 1)
            let mapped = nwError.map(Self.mapNWError)
            if let nwError { self.diagnostic("TCP write failed error=\(QuickShareDiagnostics.errorSummary(nwError))") }
            if let mapped, self.lastWriteError == nil {
                self.lastWriteError = mapped
            }
            completion?(mapped)
            if let mapped {
                self.failDrainWaiters(with: mapped)
                self.terminate(with: mapped)
                return
            }
            if self.inFlightSends == 0 {
                self.notifyDrainWaiters(with: nil)
                if self.closeAfterDrain {
                    self.sendEOFAndCancel()
                }
            }
        })
    }

    /// Waits for all queued writes to finish `.contentProcessed`.
    func waitForQueuedWrites(_ completion: @escaping @Sendable (Error?) -> Void) {
        dispatchPrecondition(condition: .onQueue(queue))
        if let err = lastWriteError {
            completion(err)
            return
        }
        if isClosed {
            completion(QuickShareCoreError.network("Connection closed"))
            return
        }
        if inFlightSends == 0 {
            completion(nil)
            return
        }
        pendingDrainWaiters.append(completion)
    }

    /// Sends optional final frame, drains outbound queue, sends TCP FIN, and cancels connection cleanly.
    func closeGracefully(finalFrame: Data? = nil, drainTimeout: TimeInterval = 2.0) {
        dispatchPrecondition(condition: .onQueue(queue))
        guard !isClosed, !isClosing else { return }
        if let finalFrame {
            sendFrame(finalFrame)
        }
        isClosing = true
        closeAfterDrain = true

        let timeoutWork = DispatchWorkItem { [weak self] in
            self?.terminate(with: nil)
        }
        closeCompletionTimeoutWork = timeoutWork
        queue.asyncAfter(deadline: .now() + drainTimeout, execute: timeoutWork)

        if inFlightSends == 0 {
            sendEOFAndCancel()
        }
    }

    func forceClose(error: Error? = nil) {
        dispatchPrecondition(condition: .onQueue(queue))
        terminate(with: error)
    }

    private func sendEOFAndCancel() {
        dispatchPrecondition(condition: .onQueue(queue))
        guard !isClosed else { return }
        connection.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { [weak self] _ in
            guard let self else { return }
            dispatchPrecondition(condition: .onQueue(self.queue))
            self.terminate(with: nil)
        })
    }

    private func receiveLoop() {
        dispatchPrecondition(condition: .onQueue(queue))
        guard !isClosed, !isClosing else { return }

        connection.receive(minimumIncompleteLength: 1, maximumLength: 262_144) { [weak self] content, _, isComplete, nwError in
            guard let self else { return }
            dispatchPrecondition(condition: .onQueue(self.queue))
            guard !self.isClosed else { return }

            if let content, !content.isEmpty {
                do {
                    let frames = try self.decoder.append(content)
                    for frame in frames {
                        if self.isClosed || self.isClosing { break }
                        self.onFrameHandler?(frame)
                    }
                } catch {
                    self.terminate(with: error)
                    return
                }
            }

            if self.isClosed { return }

            if isComplete {
                self.diagnostic("TCP EOF incompleteFrame=\(self.decoder.hasIncompleteFrame)")
                if self.decoder.hasIncompleteFrame {
                    self.terminate(with: QuickShareCoreError.protocolError("Peer disconnected mid-frame"))
                } else {
                    self.terminate(with: nil)
                }
                return
            }

            if let nwError {
                self.diagnostic("TCP receive failed error=\(QuickShareDiagnostics.errorSummary(nwError))")
                self.terminate(with: Self.mapNWError(nwError))
                return
            }

            if !self.isClosing {
                self.receiveLoop()
            }
        }
    }

    private func notifyDrainWaiters(with error: Error?) {
        let waiters = pendingDrainWaiters
        pendingDrainWaiters.removeAll()
        for waiter in waiters {
            waiter(error)
        }
    }

    private func failDrainWaiters(with error: Error) {
        let waiters = pendingDrainWaiters
        pendingDrainWaiters.removeAll()
        for waiter in waiters {
            waiter(error)
        }
    }

    private func terminate(with error: Error?) {
        dispatchPrecondition(condition: .onQueue(queue))
        guard !isClosed else { return }
        isClosed = true
        isClosing = true
        closeCompletionTimeoutWork?.cancel()
        closeCompletionTimeoutWork = nil
        connection.stateUpdateHandler = nil
        connection.cancel()

        let finalError = error ?? lastWriteError
        diagnostic("TCP terminated error=\(QuickShareDiagnostics.errorSummary(finalError)) inFlightSends=\(inFlightSends)")
        failDrainWaiters(with: finalError ?? QuickShareCoreError.network("Connection closed"))

        let handler = onClosedHandler
        onReadyHandler = nil
        onFrameHandler = nil
        onClosedHandler = nil
        handler?(finalError)
    }

    private static func isLocalNetworkDenied(_ error: NWError) -> Bool {
        switch error {
        case .posix(let code):
            return code == .EACCES || code == .EPERM || code == .ENETDOWN
        default:
            let desc = error.localizedDescription.lowercased()
            return desc.contains("local network") || desc.contains("policy")
        }
    }

    private static func mapNWError(_ error: NWError) -> QuickShareCoreError {
        if isLocalNetworkDenied(error) {
            return .localNetworkPermissionDenied("Local network access denied (\(error.localizedDescription)).")
        }
        return .network(error.localizedDescription)
    }
}
