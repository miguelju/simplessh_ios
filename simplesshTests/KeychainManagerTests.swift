//
//  KeychainManagerTests.swift
//  simplesshTests
//
//  How `KeychainManager` reads a key, with a stand-in for the Keychain call.
//  Nothing here touches the real Keychain or asks for Face ID.
//

import Foundation
import Security
import Testing

@testable import simplessh

struct KeychainManagerTests {
    /// A protected item blocks the call until the user has answered the prompt.
    /// Here the answer comes from the main actor, so the read can only finish if
    /// the main actor is free meanwhile.
    @Test func theMainActorStaysFreeWhileTheKeychainWaitsForTheUser() async throws {
        let (prompts, prompted) = AsyncStream.makeStream(of: Void.self)
        let answered = DispatchSemaphore(value: 0)
        let keychain = KeychainManager { _, result in
            prompted.yield()
            // Gives up instead of hanging the test run, but late: on a busy CI
            // machine the main actor needed more than 5 seconds to answer
            guard answered.wait(timeout: .now() + 60) == .success else { return errSecInteractionNotAllowed }
            result?.pointee = Data("key".utf8) as CFData
            return errSecSuccess
        }

        let read = Task { try await keychain.retrieveSSHKey(for: "host", authenticating: nil) }
        for await _ in prompts { break }
        answered.signal()

        #expect(try await read.value == StoredSSHKey("key"))
    }

    @Test func theKeychainIsAskedForTheHostsItemOffTheMainThread() async throws {
        let keychain = KeychainManager { query, result in
            let query = query as NSDictionary
            guard !Thread.isMainThread,
                query[kSecAttrAccount] as? String == "host",
                query[kSecUseAuthenticationContext] != nil
            else { return errSecParam }
            result?.pointee = Data("key".utf8) as CFData
            return errSecSuccess
        }
        #expect(try await keychain.retrieveSSHKey(for: "host", authenticating: nil) == StoredSSHKey("key"))
    }

    @Test(arguments: [
        (errSecItemNotFound, "No key found for this host"),
        (errSecUserCanceled, "Authentication required to access SSH key"),
        (errSecAuthFailed, "Authentication required to access SSH key"),
        (errSecInteractionNotAllowed, "Authentication required to access SSH key"),
        (errSecSuccess, "The Keychain could not read the key"),  // without any data
        (errSecNotAvailable, "The Keychain could not read the key"),
    ])
    func aFailedReadSaysWhy(status: OSStatus, message: String) async {
        let keychain = KeychainManager { _, _ in status }
        let error = await #expect(throws: KeyStoreError.self) {
            try await keychain.retrieveSSHKey(for: "host", authenticating: nil)
        }
        #expect(error?.localizedDescription.hasPrefix(message) == true)
    }
}
