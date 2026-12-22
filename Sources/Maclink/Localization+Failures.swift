import Foundation

extension Loc {
    /// Tłumaczenia tekstów dodanych w tej części (klucz: tekst polski).
    static let englishFailures: [String: String] = [
        "Wymiana poczty nie powiodła się: %@": "Mail exchange failed: %@",
        "Połączono z %@, ale wymiana poczty nie powiodła się: %@": "Connected to %@, but the mail exchange failed: %@",
        "Sprawdź hasło Winlink w Ustawieniach (Konto Winlink).": "Check the Winlink password in Settings (Winlink account).",
        "Nie udało się połączyć z %@: %@": "Could not connect to %@: %@",
        "Sesję zatrzymano po 30-minutowym limicie czasu": "Session stopped after the 30-minute limit",
        "Nadal w „Do wysłania”: %ld": "Still in the Outbox: %ld",
        "Pat nie wystartował (szczegóły w logu)": "Pat did not start (see the Log)",
        "Sprawdzam porty modemu i urządzenia audio…": "Checking modem ports and audio devices…",
        "PRZERWANO: %@": "ABORTED: %@",
        "radio nie przyjęło ustawień przez CAT": "the radio did not accept the settings via CAT",
        "modem zakończył pracę zaraz po starcie": "the modem quit right after starting",
        "przekaźnik między Pat a modemem nie wystartował": "the relay between Pat and the modem did not start",
        "nie udało się zapisać konfiguracji Pat: %@": "could not write the Pat configuration: %@",
        "modem nie wystartował (szczegóły w logu)": "the modem did not start (see the Log)",
    ]
}
