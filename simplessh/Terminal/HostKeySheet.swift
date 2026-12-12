//
//  HostKeySheet.swift
//  simplessh
//
//  Asks about a host key: trust it on a first connection, or a red warning
//  when a host's key is not the saved one.
//

import SwiftUI

/// A server's host key that needs a decision from the user.
struct HostKeyPrompt: Identifiable {
    let id = UUID()
    let hostName: String
    let endpoint: String
    let offered: HostKey
    /// The key saved earlier, if this is a changed key rather than a first use.
    let saved: HostKey?

    init(connection: SSHConnection, offered: HostKey, saved: HostKey? = nil) {
        self.hostName = connection.name
        self.endpoint = connection.endpoint
        self.offered = offered
        self.saved = saved
    }
}

struct HostKeySheet: View {
    let prompt: HostKeyPrompt
    /// "Trust and connect", or "Replace saved key" when the key has changed.
    let onAccept: () -> Void
    let onCancel: () -> Void

    @State private var contentHeight: CGFloat = 560

    /// "No linguistic content": keeps a wrapped fingerprint or command from
    /// being hyphenated, which would show a character it does not contain.
    private static let notProse = Locale.Language(identifier: "zxx")

    private var isChanged: Bool { prompt.saved != nil }

    var body: some View {
        ScrollView {
            VStack(spacing: 18) {
                header
                details
                buttons
                Text(footnote)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
            .padding(.horizontal, 20)
            .padding(.top, 28)
            .padding(.bottom, 12)
            .onGeometryChange(for: CGFloat.self) {
                $0.size.height
            } action: {
                contentHeight = $0
            }
        }
        .scrollBounceBehavior(.basedOnSize)
        .presentationDetents([.height(contentHeight), .large])
        .presentationDragIndicator(.visible)
        // Opaque: the default glass is hard to read over a black terminal.
        .presentationBackground(Color(.secondarySystemBackground))
    }

    private var header: some View {
        VStack(spacing: 6) {
            Image(systemName: isChanged ? "exclamationmark.shield.fill" : "exclamationmark.shield")
                .font(.system(size: 40))
                .foregroundStyle(isChanged ? .red : .orange)
                .accessibilityHidden(true)
            Text(isChanged ? "Host key changed for \(prompt.hostName)" : "First connection to \(prompt.hostName)")
                .font(.title3.bold())
                .foregroundStyle(isChanged ? .red : .primary)
                .accessibilityAddTraits(.isHeader)
            Text(
                isChanged
                    ? "The connection was refused. Someone may be intercepting it, or the server was reinstalled or its key was replaced."
                    : "This host's key isn't saved yet. Compare the fingerprint with one you trust before continuing."
            )
            .font(.subheadline)
            .foregroundStyle(.secondary)
        }
        .multilineTextAlignment(.center)
    }

    private var details: some View {
        VStack(alignment: .leading, spacing: 12) {
            LabeledContent("Host") {
                Text(prompt.endpoint).monospaced().foregroundStyle(.primary)
            }
            if let saved = prompt.saved {
                key(saved, title: "Saved key")
                key(prompt.offered, title: "Key presented now", color: .red)
            } else {
                LabeledContent("Key type") {
                    Text(prompt.offered.typeName).monospaced().foregroundStyle(.primary)
                }
                fingerprint(prompt.offered, title: "SHA256 fingerprint")
            }
            if let command = prompt.offered.serverFingerprintCommand {
                VStack(alignment: .leading, spacing: 2) {
                    Text("To check, run on the server:")
                    Text(command).monospaced().textSelection(.enabled).typesettingLanguage(Self.notProse)
                }
                .font(.footnote)
                .foregroundStyle(.secondary)
            }
        }
        .font(.subheadline)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .background(Color(.tertiarySystemBackground), in: .rect(cornerRadius: 14))
    }

    private func key(_ key: HostKey, title: String, color: Color = .primary) -> some View {
        fingerprint(key, title: "\(title) (\(key.typeName))", color: color)
    }

    private func fingerprint(_ key: HostKey, title: String, color: Color = .primary) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).foregroundStyle(.secondary)
            Text(key.fingerprint)
                .font(.footnote.monospaced())
                .foregroundStyle(color)
                .textSelection(.enabled)
                .typesettingLanguage(Self.notProse)
        }
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder private var buttons: some View {
        VStack(spacing: 10) {
            if isChanged {
                // The safe choice is the prominent one.
                Button(action: onCancel) { label("Don't connect") }
                    .buttonStyle(.borderedProminent)
                Button(role: .destructive, action: onAccept) { label("Replace saved key") }
                    .buttonStyle(.bordered)
                    .tint(.red)
            } else {
                Button(action: onAccept) { label("Trust and connect") }
                    .buttonStyle(.borderedProminent)
                Button(action: onCancel) { label("Cancel") }
                    .buttonStyle(.bordered)
            }
        }
        .buttonBorderShape(.capsule)
        .controlSize(.large)
    }

    private func label(_ title: LocalizedStringKey) -> some View {
        Text(title).fontWeight(.semibold).frame(maxWidth: .infinity)
    }

    private var footnote: LocalizedStringKey {
        isChanged
            ? "Replace the saved key only if you know why it changed. The app then connects again and accepts only the new key."
            : "The key is saved with this host. If it ever changes you'll get a red warning instead of this sheet, and the connection is refused."
    }
}

#Preview("First use") {
    Color.black.sheet(isPresented: .constant(true)) {
        HostKeySheet(
            prompt: HostKeyPrompt(
                connection: SSHConnection(name: "pve", serverIP: "pve.example.com", username: "root"),
                offered: HostKey(blob: Data([0, 0, 0, 11]) + Data("ssh-ed25519".utf8) + Data(count: 36))),
            onAccept: {}, onCancel: {})
    }
}

#Preview("Changed") {
    Color.black.sheet(isPresented: .constant(true)) {
        HostKeySheet(
            prompt: HostKeyPrompt(
                connection: SSHConnection(name: "pve", serverIP: "pve.example.com", username: "root"),
                offered: HostKey(blob: Data([0, 0, 0, 11]) + Data("ssh-ed25519".utf8) + Data(count: 36)),
                saved: HostKey(blob: Data([0, 0, 0, 11]) + Data("ssh-ed25519".utf8) + Data(count: 35))),
            onAccept: {}, onCancel: {})
    }
}
