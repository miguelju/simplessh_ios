//
//  TestSSHServer.swift
//  simplesshTests
//
//  A real SSH server (Citadel's) on localhost with a host key made for the
//  test. It accepts any public key and counts the authentication requests it
//  receives, so a test can prove that a refused host key stops the client
//  before it offers anything.
//

import Citadel
import CryptoKit
import Foundation
import NIOCore
import NIOPosix
@preconcurrency import NIOSSH
import Synchronization

nonisolated final class TestSSHServer {
    let port: Int
    private let server: SSHServer
    private let authentication: AcceptAnyKey

    /// Authentication requests received from all clients so far.
    var authenticationRequests: Int { authentication.requests.withLock { $0 } }

    /// Starts a server. Pass the `port` of a closed server to take its place.
    init(hostKey: NIOSSHPrivateKey, port: Int? = nil) async throws {
        let port = try port ?? Self.freePort()
        let authentication = AcceptAnyKey()
        self.port = port
        self.authentication = authentication
        self.server = try await SSHServer.host(
            host: "127.0.0.1", port: port, hostKeys: [hostKey], authenticationDelegate: authentication)
    }

    func close() async throws {
        try await server.close()
    }

    private final class AcceptAnyKey: NIOSSHServerUserAuthenticationDelegate, Sendable {
        let requests = Mutex(0)
        var supportedAuthenticationMethods: NIOSSHAvailableUserAuthenticationMethods { .publicKey }

        func requestReceived(
            request: NIOSSHUserAuthenticationRequest,
            responsePromise: EventLoopPromise<NIOSSHUserAuthenticationOutcome>
        ) {
            requests.withLock { $0 += 1 }
            responsePromise.succeed(.success)
        }
    }

    enum Failure: Error { case noFreePort }

    /// Asks the system for an unused TCP port on localhost.
    static func freePort() throws -> Int {
        let descriptor = socket(AF_INET, SOCK_STREAM, 0)
        guard descriptor >= 0 else { throw Failure.noFreePort }
        defer { Darwin.close(descriptor) }
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let bound = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(descriptor, $0, length) == 0 && getsockname(descriptor, $0, &length) == 0
            }
        }
        guard bound else { throw Failure.noFreePort }
        return Int(UInt16(bigEndian: address.sin_port))
    }
}

/// Forwards one TCP connection to a server and drops it on demand, as a server
/// does when its login grace time runs out.
nonisolated final class HangUpRelay {
    let server: TestSSHServer
    let port: Int
    private let listener: any Channel
    private let accepted: AcceptedChannel

    init(to server: TestSSHServer) async throws {
        self.server = server
        let accepted = AcceptedChannel()
        self.accepted = accepted
        let group = MultiThreadedEventLoopGroup.singleton
        let target = server.port
        listener = try await ServerBootstrap(group: group)
            .childChannelInitializer { client in
                accepted.channel.withLock { $0 = client }
                let upstream = ClientBootstrap(group: client.eventLoop)
                    .channelInitializer { $0.pipeline.addHandler(Forward(to: client)) }
                    .connect(host: "127.0.0.1", port: target)
                return upstream.flatMap { client.pipeline.addHandler(Forward(to: $0)) }
            }
            .bind(host: "127.0.0.1", port: 0).get()
        port = listener.localAddress?.port ?? 0
    }

    func hangUp() async throws {
        try await accepted.channel.withLock { $0 }?.close().get()
        try await listener.close().get()
    }

    private final class AcceptedChannel: Sendable {
        let channel = Mutex<(any Channel)?>(nil)
    }

    private final class Forward: ChannelInboundHandler, Sendable {
        typealias InboundIn = ByteBuffer
        private let peer: any Channel
        init(to peer: any Channel) { self.peer = peer }
        func channelRead(context: ChannelHandlerContext, data: NIOAny) {
            peer.writeAndFlush(unwrapInboundIn(data), promise: nil)
        }
        func channelInactive(context: ChannelHandlerContext) { peer.close(promise: nil) }
    }
}
