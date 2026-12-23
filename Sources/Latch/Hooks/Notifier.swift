//
//  Notifier.swift
//  Latch
//
//  SPEC §10 : « notification macOS + rebond du Dock quand une tâche se termine
//  ou qu'une permission est attendue ».
//
//  Le rebond du Dock marche toujours. La notification, elle, dépend d'une
//  autorisation que l'utilisateur peut refuser et qu'une app non signée
//  n'obtient pas forcément : c'est un bonus, pas le mécanisme principal.
//

import AppKit
import Foundation
import UserNotifications

@MainActor
enum Notifier {

    private static var didRequestAuthorization = false

    /// Demandée une seule fois, et sans bloquer : un refus ne doit rien casser.
    static func requestAuthorizationIfNeeded() {
        guard !didRequestAuthorization else { return }
        didRequestAuthorization = true
        UNUserNotificationCenter.current()
            .requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    /// Mène à la session que nomme une notification cliquée.
    static var onOpen: ((_ host: String, _ window: String) -> Void)?

    /// Ne rebondit que si Latch n'est pas déjà devant : prévenir quelqu'un qui
    /// regarde l'écran est du bruit.
    static func notify(
        title: String, body: String, host: String, window: String?, bounce: Bool = true
    ) {
        guard !NSApp.isActive else { return }

        if bounce {
            NSApp.requestUserAttention(.informationalRequest)
        }

        requestAuthorizationIfNeeded()
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        if let window { content.userInfo = ["host": host, "window": window] }

        let request = UNNotificationRequest(
            identifier: UUID().uuidString, content: content, trigger: nil
        )
        UNUserNotificationCenter.current().add(request) { _ in }
    }

    /// Une permission attendue mérite l'attention critique : l'icône rebondit
    /// jusqu'à ce qu'on vienne voir, parce que Claude, lui, attend vraiment.
    static func notifyAwaitingPermission(place: String, host: String, window: String?) {
        guard !NSApp.isActive else { return }
        NSApp.requestUserAttention(.criticalRequest)
        notify(
            title: localized("Claude attend une autorisation"), body: place,
            host: host, window: window, bounce: false
        )
    }

    static func notifyTaskFinished(place: String, host: String, window: String?) {
        notify(
            title: localized("Claude attend ta réponse"), body: place,
            host: host, window: window
        )
    }
}

/// Reçoit le clic sur une notification.
final class NotificationResponder: NSObject, UNUserNotificationCenterDelegate {
    func userNotificationCenter(
        _ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        let info = response.notification.request.content.userInfo
        if let host = info["host"] as? String, let window = info["window"] as? String {
            Task { @MainActor in
                NSApp.activate(ignoringOtherApps: true)
                Notifier.onOpen?(host, window)
            }
        }
        completionHandler()
    }
}
