//
//  HostKeyVerifier.swift
//  simplessh
//
//  Trust on first use: decides whether a server's host key is accepted.
//

import Foundation
import NIOCore
import NIOSSH
import Synchronization

/// Checks the host key a server presents during key exchange.
///
/// - A host with a saved key accepts that key only. Any other key is refused
///   without asking; replacing a saved key is a separate, explicit action.
/// - A host without a saved key asks `confirm`, and waits for the answer.
///
/// NIOSSH has already checked that the server holds the private key when it
/// calls the delegate, and sends no authentication until the promise succeeds.
/// It also calls the delegate on every re-key, so an accepted key is remembered
/// for the life of the connection and never asked about twice.
@MainActor
final class HostKeyVerifier {
    enum Refusal: Error, Equatable {
        /// The host has a saved key and the server presented another one.
        case changed(saved: HostKey, offered: HostKey)
        /// The user declined the key, or the attempt ended before an answer.
        case notTrusted
    }

    private(set) var trusted: HostKey?
    private let confirm: (HostKey) async -> Bool
    private let transport: TransportMonitor

    init(saved: HostKey?, transport: TransportMonitor, confirm: @escaping (HostKey) async -> Bool) {
        self.trusted = saved
        self.transport = transport
        self.confirm = confirm
    }

    /// Returns if `offered` is acceptable, otherwise throws a `Refusal`.
    func verify(_ offered: HostKey) async throws {
        if let trusted {
            guard trusted == offered else { throw Refusal.changed(saved: trusted, offered: offered) }
            return
        }
        guard await confirm(offered) else { throw Refusal.notTrusted }
        trusted = offered
    }
}

extension HostKeyVerifier: nonisolated NIOSSHClientServerAuthenticationDelegate {
    /// Called on the connection's event loop.
    nonisolated func validateHostKey(hostKey: NIOSSHPublicKey, validationCompletePromise: EventLoopPromise<Void>) {
        let offered = HostKey(hostKey)
        Task { @MainActor in
            do {
                try await self.verify(offered)
                self.transport.approve(validationCompletePromise)
            } catch {
                // The error reaches `SSHClient.connect` first; then the
                // connection is closed, which Citadel does not do itself.
                validationCompletePromise.fail(error)
                self.transport.close()
            }
        }
    }
}

/// Gives the manager a hold on the TCP connection while the SSH handshake is
/// still running, which Citadel does not expose: it can be closed, and the
/// manager hears about it when the other side closes it.
///
/// Installed ahead of NIOSSH in the pipeline; all traffic passes untouched.
nonisolated final class TransportMonitor: ChannelInboundHandler, Sendable {
    typealias InboundIn = ByteBuffer

    /// The connection ended before the handshake completed.
    struct ConnectionClosed: LocalizedError {
        var errorDescription: String? { "The connection was closed before login completed" }
    }

    private let channel = Mutex<(any Channel)?>(nil)
    private let onClose: @Sendable (TransportMonitor) -> Void

    init(onClose: @escaping @Sendable (TransportMonitor) -> Void) {
        self.onClose = onClose
    }

    func handlerAdded(context: ChannelHandlerContext) {
        let added = context.channel
        channel.withLock { $0 = added }
    }

    func channelInactive(context: ChannelHandlerContext) {
        // Citadel's handshake ends on success or on an error, not on a closed
        // connection, so without this `connect` would wait forever. After the
        // handshake the error has no effect.
        context.fireErrorCaught(ConnectionClosed())
        context.fireChannelInactive()
        channel.withLock { $0 = nil }
        onClose(self)
    }

    /// Completes a host-key check, unless the connection is already gone.
    /// Decided on the event loop, because letting NIOSSH continue a handshake
    /// on a closed connection is a programming error there.
    func approve(_ promise: EventLoopPromise<Void>) {
        let current = channel.withLock { $0 }
        promise.futureResult.eventLoop.execute {
            if let current, current.isActive {
                promise.succeed(())
            } else {
                promise.fail(ConnectionClosed())
            }
        }
    }

    func close() {
        channel.withLock { $0 }?.close(promise: nil)
    }
}
