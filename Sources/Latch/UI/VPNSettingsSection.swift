//
//  VPNSettingsSection.swift
//  Latch
//
//  SPEC §16, « Interface » : la liste des VPN, dans les Réglages. Un profil
//  est assaini dès l'import : un refus se voit ici, pas au moment de se
//  connecter.
//

import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct VPNSettingsSection: View {
    @EnvironmentObject private var app: AppState
    @State private var importError: String?

    private var store: SessionStore { app.store }

    var body: some View {
        Section("VPN") {
            ForEach(store.vpns) { vpn in
                VPNRow(vpn: vpn)
            }

            HStack {
                Button("Ajouter un profil OpenVPN…") { importProfile() }
                Spacer()
            }

            Text.paragraph("Un VPN se rattache à un serveur, depuis son menu dans la barre "
                + "latérale. Latch le monte avant toute connexion à cet hôte, avec la "
                + "fenêtre d'administration de macOS, et le coupe quand plus aucun "
                + "terminal ne s'en sert.")
                .font(.system(size: 10.5))
                .foregroundStyle(Color.latchTextFaint)
                .fixedSize(horizontal: false, vertical: true)

            if let importError {
                Text(importError)
                    .font(.system(size: 11))
                    .foregroundStyle(Color.latchAccent)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func importProfile() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.allowedContentTypes = [
            UTType(filenameExtension: "ovpn") ?? .data,
            UTType(filenameExtension: "conf") ?? .data,
        ]
        panel.allowsOtherFileTypes = true
        guard panel.runModal() == .OK, let url = panel.url else { return }

        // Refusé tout de suite plutôt qu'à la première connexion.
        if case .failure(let refusal) = OpenVPNConfig.sanitize(contentsOf: url) {
            importError = String(format: localized("Profil refusé : %@."), refusal.description)
            return
        }
        importError = nil
        let path = url.path.replacingOccurrences(
            of: FileManager.default.homeDirectoryForCurrentUser.path, with: "~", options: .anchored)
        store.add(VPN(name: url.deletingPathExtension().lastPathComponent, configPath: path))
    }
}

private struct VPNRow: View {
    @EnvironmentObject private var app: AppState
    let vpn: VPN

    @State private var hasPassword = false
    @State private var confirmsRemoval = false

    private var store: SessionStore { app.store }

    private var users: [Server] {
        store.servers.filter { $0.vpnID == vpn.id }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                TextField("Nom", text: binding(\.name))
                    .textFieldStyle(.plain)
                    .font(.system(size: 12, weight: .semibold))
                Spacer()
                VPNStatusLabel(status: app.vpn.status(of: vpn.id))
            }
            Text(vpn.configPath)
                .font(.system(size: 10.5, design: .monospaced))
                .foregroundStyle(Color.latchTextFaint)
                .lineLimit(1)
                .truncationMode(.middle)

            TextField("Identifiant", text: Binding(
                get: { vpn.username ?? "" },
                set: { value in
                    var updated = vpn
                    updated.username = value.isEmpty ? nil : value
                    store.update(updated)
                }
            ))

            if !users.isEmpty {
                Text(String(format: localized("Utilisé par : %@"), users.map(\.name).joined(separator: ", ")))
                    .font(.system(size: 10.5))
                    .foregroundStyle(Color.latchTextFaint)
            }

            HStack {
                if case .connected = app.vpn.status(of: vpn.id) {
                    Button("Couper") { app.vpn.disconnect(vpn.id) }
                }
                if hasPassword {
                    Button("Oublier le mot de passe") {
                        Keychain.remove(.password, of: vpn.id)
                        Keychain.remove(.privateKey, of: vpn.id)
                        hasPassword = false
                    }
                }
                Spacer()
                Button("Retirer", role: .destructive) { confirmsRemoval = true }
            }
            if let last = app.vpn.logs[vpn.id]?.last, case .failed = app.vpn.status(of: vpn.id) {
                Text(last)
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(Color.latchAccent)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.vertical, 2)
        .onAppear {
            hasPassword = Keychain.secret(.password, of: vpn.id) != nil
                || Keychain.secret(.privateKey, of: vpn.id) != nil
        }
        .confirmationDialog(
            String(format: localized("Retirer le VPN « %@ » ?"), vpn.name),
            isPresented: $confirmsRemoval,
            titleVisibility: .visible
        ) {
            Button("Retirer", role: .destructive) {
                app.vpn.disconnect(vpn.id)
                Keychain.remove(.password, of: vpn.id)
                Keychain.remove(.privateKey, of: vpn.id)
                store.remove(vpnID: vpn.id)
            }
            Button("Annuler", role: .cancel) {}
        } message: {
            Text("Les serveurs qui l'utilisent redeviennent joignables directement. Le profil .ovpn n'est pas supprimé.")
        }
    }

    private func binding(_ keyPath: WritableKeyPath<VPN, String>) -> Binding<String> {
        Binding(
            get: { vpn[keyPath: keyPath] },
            set: { value in
                var updated = vpn
                updated[keyPath: keyPath] = value
                store.update(updated)
            }
        )
    }
}

/// L'état d'un tunnel, en quelques mots colorés.
struct VPNStatusLabel: View {
    let status: VPNController.Status

    var body: some View {
        Text(text)
            .font(.system(size: 10.5))
            .foregroundStyle(color)
            .lineLimit(1)
            .help(text)
    }

    private var text: String {
        switch status {
        case .idle: return localized("arrêté")
        case .authorizing: return localized("autorisation demandée…")
        case .connecting(let step):
            return step.isEmpty ? localized("connexion…") : localized("connexion…") + " (\(step))"
        case .connected: return localized("connecté")
        case .failed(let message): return localized("échec") + " : " + message
        }
    }

    private var color: Color {
        switch status {
        case .connected: return .latchSuccess
        case .failed: return .latchAttention
        case .idle: return .latchTextFaint
        case .authorizing, .connecting: return .latchPending
        }
    }
}
