import SwiftUI
import AppKit
import CoreServices
import UserNotifications

/// Zachowanie aplikacji przy zamykaniu: zamknięcie okna kończy program, a przed
/// wyjściem modem, Pat i rigctld są zatrzymywane, żeby nie zostały w tle.
final class AppDelegate: NSObject, NSApplicationDelegate, UNUserNotificationCenterDelegate {
    weak var model: AppModel?

    func applicationDidFinishLaunching(_ notification: Notification) {
        UNUserNotificationCenter.current().delegate = self
        MailNotifier.requestAuthorization()
    }

    /// Powiadomienie o poczcie także wtedy, gdy Maclink jest na wierzchu.
    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .sound, .list])
    }

    /// Kliknięcie powiadomienia o nowej wersji otwiera stronę wydania.
    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                withCompletionHandler completionHandler: @escaping () -> Void) {
        if let link = response.notification.request.content.userInfo["url"] as? String,
           let url = URL(string: link), url.scheme == "https", url.host == "github.com" {
            NSWorkspace.shared.open(url)
        }
        completionHandler()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let model else { return .terminateNow }
        // Zamykanie już trwa (drugie ⌘Q albo wyjście z Docku): nie zaczynamy go drugi raz.
        if model.quitting { return .terminateCancel }
        // Wyjście wybrane przez użytkownika (⌘Q, menu, zamknięcie ostatniego okna) w trakcie
        // pracy radia wymaga potwierdzenia. Wylogowanie, restart i wyłączenie systemu nie czekają.
        if model.radioInUse, !AppDelegate.isSystemQuit() {
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = L("Trwa sesja radiowa albo nasłuch. Rozłączyć i zakończyć?")
            alert.informativeText = L("Maclink zwolni nadajnik (PTT), zatrzyma modem i dopiero wtedy się zamknie.")
            alert.addButton(withTitle: L("Zakończ"))
            alert.addButton(withTitle: L("Anuluj"))
            if alert.runModal() != .alertFirstButtonReturn {
                return .terminateCancel
            }
        }
        Task { @MainActor in
            await model.prepareForQuit()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    /// Wyjście zlecone przez system (wylogowanie, restart, wyłączenie), a nie przez użytkownika.
    /// System wysyła wtedy zdarzenie Apple „quit” z powodem w atrybucie kAEQuitReason.
    static func isSystemQuit() -> Bool {
        guard let event = NSAppleEventManager.shared().currentAppleEvent,
              event.eventClass == AEEventClass(kCoreEventClass),
              event.eventID == AEEventID(kAEQuitApplication),
              let reason = event.attributeDescriptor(forKeyword: AEKeyword(kAEQuitReason)) else {
            return false
        }
        let systemReasons: [OSType] = [
            OSType(kAELogOut), OSType(kAEReallyLogOut),
            OSType(kAEShowRestartDialog), OSType(kAEShowShutdownDialog),
            OSType(kAERestart), OSType(kAEShutDown),
        ]
        return systemReasons.contains(reason.enumCodeValue)
    }
}

@main
struct MaclinkApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var model = AppModel()

    var body: some Scene {
        WindowGroup("Maclink") {
            ContentView()
                .environmentObject(model)
                .frame(minWidth: 1000, minHeight: 640)
                .onAppear {
                    appDelegate.model = model
                    NSApp.setActivationPolicy(.regular)
                    NSApp.activate(ignoringOtherApps: true)
                }
                .task {
                    await model.reloadMailbox()
                    model.startUpdateChecks()
                }
                .alert(L("Aktualizacje"), isPresented: Binding(
                    get: { model.updateMessage != nil && model.updateMessage != L("Sprawdzam…") },
                    set: { if !$0 { model.updateMessage = nil } }
                )) {
                    Button("OK") { model.updateMessage = nil }
                } message: {
                    Text(model.updateMessage ?? "")
                }
                .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                    model.refreshAudioDevices()
                    model.refreshSerialPorts()
                    Task { await model.reloadMailbox() }
                }
                .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in
                    model.shutdown()
                }
        }
        .commands {
            CommandGroup(replacing: .appInfo) {
                Button(L("O programie Maclink")) { AboutInfo.showPanel() }
                CheckForUpdatesButton(model: model)
            }
            CommandGroup(replacing: .help) {
                HelpMenuButton()
            }
        }

        Window(L("Pomoc Maclink"), id: "help") {
            HelpView()
                .environmentObject(model)
        }
    }
}
