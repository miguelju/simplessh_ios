//
//  AddConnectionView.swift
//  simplessh
//
//  Created by Miguel Jackson on 3/18/26.
//

import Network
import SwiftData
import SwiftUI

/// View for adding or editing SSH connection details
/// Features a modern Liquid Glass design with intuitive input fields
struct AddConnectionView: View {
    /// Access to the SwiftData model context for saving connections
    @Environment(\.modelContext) private var modelContext

    /// Environment variable to dismiss this view
    @Environment(\.dismiss) private var dismiss

    /// Where the private key is stored (Keychain in the app)
    @Environment(\.keyStore) private var keyStore

    /// Current color scheme for adaptive styling
    @Environment(\.colorScheme) private var colorScheme

    /// Optional existing connection to edit (nil means creating a new connection)
    var connectionToEdit: SSHConnection? = nil

    /// Whether we are in edit mode
    private var isEditing: Bool { connectionToEdit != nil }

    /// Connection name entered by the user
    @State private var connectionName: String = ""

    /// Server IP address or hostname
    @State private var serverIP: String = ""

    /// SSH username
    @State private var username: String = ""

    /// SSH private key content
    @State private var sshKey: String = ""

    /// Passphrase of the pasted key, when it has one
    @State private var passphrase: String = ""

    /// The save in progress: reading a protected key takes a moment
    @State private var saving: Task<Void, Never>?

    /// SSH port number (default: 22)
    @State private var port: String = "22"

    /// Whether to require biometric authentication
    @State private var requireBiometric: Bool = true

    /// Flag to show validation errors
    @State private var showError: Bool = false

    /// Error message to display
    @State private var errorMessage: String = ""

    /// Biometric type available on device
    private var biometricType: String {
        KeychainManager.shared.biometricType()
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 24) {
                    // Header section with icon
                    headerSection

                    // Input fields section
                    inputFieldsSection

                    // SSH Key section
                    sshKeySection

                    // Save button
                    saveButton
                }
                .padding()
                .disabled(saving != nil)
            }
            .background(gradientBackground)
            .onDisappear { saving?.cancel() }
            .navigationTitle(isEditing ? "Edit Connection" : "New Connection")
            .navigationBarTitleDisplayMode(.inline)
            .onAppear {
                // When editing, pre-fill all fields with the existing connection's values.
                // The SSH key field is left empty — the user only needs to provide a new key
                // if they want to replace the existing one.
                if let connection = connectionToEdit {
                    connectionName = connection.name
                    serverIP = connection.serverIP
                    username = connection.username
                    port = String(connection.port)
                    requireBiometric = connection.requiresBiometric
                }
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        dismiss()
                    }
                }
            }
            .alert("Invalid Input", isPresented: $showError) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(errorMessage)
            }
        }
    }

    // MARK: - View Components

    /// Header section with SSH icon
    private var headerSection: some View {
        VStack(spacing: 12) {
            Image(systemName: "terminal.fill")
                .font(.system(size: 60))
                .foregroundStyle(colorScheme == .dark ? Color.white : Color.accentColor)
                .frame(width: 120, height: 120)
                .glassEffect(.regular.tint(.blue.opacity(colorScheme == .dark ? 1.0 : 0.3)).interactive(), in: .circle)

            Text(isEditing ? "Edit Connection Details" : "SSH Connection Setup")
                .font(.title3)
                .foregroundStyle(.secondary)
        }
        .padding(.top)
    }

    /// Input fields for connection details
    private var inputFieldsSection: some View {
        VStack(spacing: 16) {
            // Connection name field
            InputFieldView(
                icon: "tag.fill",
                placeholder: "Connection Name",
                text: $connectionName
            )

            // Server IP field
            InputFieldView(
                icon: "server.rack",
                placeholder: "Server IP or Hostname",
                text: $serverIP,
                keyboardType: .URL
            )

            // Username field
            InputFieldView(
                icon: "person.fill",
                placeholder: "Username",
                text: $username,
                autocapitalization: .never
            )

            // Port field
            InputFieldView(
                icon: "network",
                placeholder: "Port",
                text: $port,
                keyboardType: .numberPad
            )
        }
    }

    /// SSH Key input section
    private var sshKeySection: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("SSH Private Key", systemImage: "key.fill")
                .font(.headline)
                .foregroundStyle(.primary)

            TextEditor(text: $sshKey)
                .font(.system(.caption, design: .monospaced))
                .foregroundStyle(.primary)
                .scrollContentBackground(.hidden)
                .tint(.primary)
                .frame(minHeight: 150)
                .padding()
                .background(Color.primary.opacity(0.05))
                .glassEffect(
                    .regular.tint(.gray.opacity(colorScheme == .dark ? 1.0 : 0.2)).interactive(),
                    in: .rect(cornerRadius: 16)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 16)
                        .stroke(Color.primary.opacity(0.2), lineWidth: 1)
                )

            Text(
                isEditing
                    ? "Leave empty to keep existing key"
                    : "Paste your SSH private key, including its first and last lines"
            )
            .font(.caption)
            .foregroundStyle(.secondary)

            if SSHPrivateKey.isEncrypted(sshKey) {
                InputFieldView(
                    icon: "lock.fill",
                    placeholder: "Key Passphrase",
                    text: $passphrase,
                    isSecure: true
                )

                Text("This key is protected. Its passphrase is stored in the Keychain with it.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            // Biometric authentication toggle
            if KeychainManager.shared.isBiometricAuthenticationAvailable() {
                Toggle(isOn: $requireBiometric) {
                    HStack(spacing: 8) {
                        Image(systemName: biometricType == "Face ID" ? "faceid" : "touchid")
                        Text("Require \(biometricType)")
                        Spacer()
                        Text(requireBiometric ? "On" : "Off")
                            .fontWeight(.semibold)
                    }
                    .font(.subheadline)
                    .foregroundStyle(.primary)
                }
                // Not blue like the fields: on a blue row the track vanished when
                // the switch was on and lit up when it was off.
                .tint(.green)
                // Without "On" or "Off": VoiceOver reads the switch's own state
                .accessibilityLabel("Require \(biometricType)")
                .padding()
                .glassEffect(.regular.interactive(), in: .rect(cornerRadius: 12))
            }
        }
    }

    /// Save button with glass effect
    private var saveButton: some View {
        Button(action: saveConnection) {
            Group {
                if saving != nil {
                    ProgressView()
                } else {
                    Label(isEditing ? "Update Connection" : "Save Connection", systemImage: "checkmark.circle.fill")
                }
            }
            .font(.headline)
            .foregroundStyle(colorScheme == .dark ? Color.primary : Color.white)
            .frame(maxWidth: .infinity)
            .frame(height: 56)
            .glassEffect(.regular.tint(.blue.opacity(colorScheme == .dark ? 1.0 : 0.8)).interactive(), in: .capsule)
        }
        .padding(.top)
    }

    /// Background that adapts to light/dark mode.
    /// Light: clean light gray (Outlook-style). Dark: blue/purple gradient.
    private var gradientBackground: some View {
        Group {
            if colorScheme == .dark {
                Color(.systemBackground)
                    .overlay(
                        LinearGradient(
                            colors: [
                                Color.blue.opacity(0.3),
                                Color.purple.opacity(0.3),
                                Color.blue.opacity(0.3),
                            ],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    )
            } else {
                Color(.systemGroupedBackground)
            }
        }
        .ignoresSafeArea()
    }

    // MARK: - Actions

    /// Validates input and saves the SSH connection
    private func saveConnection() {
        // Validate inputs
        guard !connectionName.isEmpty else {
            showError(message: "Please enter a connection name")
            return
        }

        // Normalize the host: trim surrounding whitespace/newlines (easy to paste in).
        let host = serverIP.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !host.isEmpty else {
            showError(message: "Please enter a server IP or hostname")
            return
        }

        // Reject malformed addresses (empty octets, double dots, bad characters)
        // before saving, so typos surface here instead of as a cryptic network
        // error at connect time (e.g. "172.20..20.222").
        guard Self.isValidHost(host) else {
            showError(
                message:
                    "\u{201C}\(host)\u{201D} isn't a valid IP address or hostname. Check for typos such as empty octets or double dots (e.g. 172.20..20.222)."
            )
            return
        }

        guard !username.isEmpty else {
            showError(message: "Please enter a username")
            return
        }

        // SSH key is required for new connections, optional for edits
        if !isEditing {
            guard !sshKey.isEmpty else {
                showError(message: "Please paste your SSH private key")
                return
            }
        }

        guard let portNumber = Int(port), portNumber > 0, portNumber <= 65535 else {
            showError(message: "Please enter a valid port number (1-65535)")
            return
        }

        // An empty key field keeps the stored key
        guard !sshKey.isEmpty else {
            store(host: host, port: portNumber, key: nil)
            return
        }

        let isEncrypted = SSHPrivateKey.isEncrypted(sshKey)
        guard !isEncrypted || !passphrase.isEmpty else {
            showError(message: "Please enter the key's passphrase")
            return
        }

        // Read the key now, so that a wrong passphrase or an unusable key shows
        // up here and not at the first connection.
        let key = StoredSSHKey(sshKey, passphrase: isEncrypted ? passphrase : nil)
        saving = Task {
            defer { saving = nil }
            do {
                _ = try await SSHPrivateKey.read(key)
            } catch {
                if !Task.isCancelled { showError(message: error.localizedDescription) }
                return
            }
            // Cancel was tapped or the sheet was closed
            guard !Task.isCancelled else { return }
            store(host: host, port: portNumber, key: key)
        }
    }

    /// Writes the host and its key, and closes the form. `key` is nil only when
    /// editing a host without replacing its key.
    private func store(host: String, port portNumber: Int, key: StoredSSHKey?) {
        do {
            if let connection = connectionToEdit {
                try modelContext.updateHost(connection, key: key, keyStore: keyStore) {
                    $0.name = connectionName
                    $0.setEndpoint(serverIP: host, port: portNumber)
                    $0.username = username
                    $0.requiresBiometric = requireBiometric
                }
            } else if let key {
                let connection = SSHConnection(
                    name: connectionName,
                    serverIP: host,
                    username: username,
                    port: portNumber,
                    requiresBiometric: requireBiometric
                )
                try modelContext.addHost(connection, key: key, keyStore: keyStore)
            }
        } catch {
            showError(message: error.localizedDescription)
            return
        }

        // Dismiss the view
        dismiss()
    }

    /// Shows an error alert
    /// - Parameter message: Error message to display
    private func showError(message: String) {
        errorMessage = message
        showError = true
    }

    // MARK: - Host Validation

    /// Validates that a string is a well-formed IPv4 address, IPv6 address, or
    /// DNS hostname. Catches common typos like empty octets, double dots
    /// (`172.20..20.222`), leading/trailing dots, and stray whitespace.
    /// - Parameter host: The already-trimmed host string.
    /// - Returns: `true` if the host is structurally valid.
    static func isValidHost(_ host: String) -> Bool {
        guard !host.isEmpty, host.count <= 253 else { return false }

        // No internal whitespace, and no empty labels/octets. The empty-label
        // check (leading/trailing dot or `..`) is what rejects "172.20..20.222".
        guard !host.contains(where: { $0.isWhitespace }) else { return false }
        guard !host.hasPrefix("."), !host.hasSuffix("."), !host.contains("..") else { return false }

        // IPv6 (and IPv4-in-IPv6) — let the Network framework parse it.
        if host.contains(":") {
            return IPv6Address(host) != nil
        }

        // Dotted-decimal that's clearly an IPv4 attempt (digits + dots only):
        // require exactly four octets, each 0–255.
        if host.allSatisfy({ $0.isNumber || $0 == "." }) {
            let octets = host.split(separator: ".", omittingEmptySubsequences: false)
            guard octets.count == 4 else { return false }
            return octets.allSatisfy { octet in
                if let value = Int(octet), (0...255).contains(value) { return true }
                return false
            }
        }

        // Otherwise treat it as a DNS hostname: dot-separated labels of
        // letters/digits/hyphens, each 1–63 chars, not starting/ending with a hyphen.
        let labels = host.split(separator: ".", omittingEmptySubsequences: false)
        return labels.allSatisfy { label in
            guard (1...63).contains(label.count) else { return false }
            guard label.first != "-", label.last != "-" else { return false }
            return label.allSatisfy { $0.isLetter || $0.isNumber || $0 == "-" }
        }
    }
}

// MARK: - Input Field Component

/// Reusable input field with icon and glass effect
struct InputFieldView: View {
    /// Icon name for the field
    let icon: String

    /// Placeholder text
    let placeholder: String

    /// Binding to the text value
    @Binding var text: String

    /// Keyboard type (default: .default)
    var keyboardType: UIKeyboardType = .default

    /// Text autocapitalization style
    var autocapitalization: TextInputAutocapitalization = .sentences

    /// Hides what is typed (for a passphrase)
    var isSecure: Bool = false

    /// Current color scheme for adaptive styling
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: icon)
                .font(.title3)
                .foregroundStyle(colorScheme == .dark ? Color.white.opacity(0.8) : Color.accentColor.opacity(0.8))
                .frame(width: 24)

            Group {
                if isSecure {
                    SecureField(placeholder, text: $text)
                } else {
                    TextField(placeholder, text: $text)
                }
            }
            .textFieldStyle(.plain)
            .foregroundStyle(.primary)
            .keyboardType(keyboardType)
            .textInputAutocapitalization(autocapitalization)
            .autocorrectionDisabled()
            // The caret uses the tint. The default blue disappears on the
            // blue glass below.
            .tint(.primary)
        }
        .padding()
        .frame(height: 56)
        // Light: subtle glass field. Dark: blue-tinted glass.
        .glassEffect(
            .regular.tint(.blue.opacity(colorScheme == .dark ? 1.0 : 0.15)).interactive(), in: .rect(cornerRadius: 16))
    }
}

// MARK: - Preview

#Preview {
    AddConnectionView()
        .modelContainer(for: SSHConnection.self, inMemory: true)
}
