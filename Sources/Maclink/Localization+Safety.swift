import Foundation

extension Loc {
    /// Tłumaczenia tekstów dodanych w tej części (klucz: tekst polski).
    static let englishSafety: [String: String] = [
        "Maclink zwolni nadajnik (PTT), zatrzyma modem i dopiero wtedy się zamknie.": "Maclink will release the transmitter (PTT), stop the modem and only then quit.",
        "Najpierw wyłącz nasłuch P2P albo czat – połączenie przez internet zamknęłoby ich Pat.": "Turn off P2P listening or chat first – an internet connection would close their Pat.",
        "Niedostępne w trakcie nasłuchu P2P albo czatu – połączenie przez internet zamknęłoby ich Pat.": "Unavailable during P2P listening or chat – an internet connection would close their Pat.",
        "Niedostępne, gdy radio jest zajęte (sesja, podgląd pasma, nasłuch P2P albo czat).": "Unavailable while the radio is in use (session, band view, P2P listening or chat).",
        "PRZERWANO: modem zakończył pracę w trakcie sesji": "ABORTED: the modem exited during the session",
        "Pat zakończył pracę": "Pat exited",
        "RADIO NADAL NADAJE po poleceniu T 0. Wyłącz nadajnik ręcznie (przycisk PTT/MOX w radiu)!": "THE RADIO IS STILL TRANSMITTING after the T 0 command. Turn the transmitter off by hand (PTT/MOX button on the radio)!",
        "Stacja %@ wymaga profilu „%@”. Najpierw wyłącz nasłuch P2P albo podgląd pasma.": "Station %@ needs the profile “%@”. Turn off P2P listening or the band view first.",
        "Trwa sesja radiowa albo nasłuch. Rozłączyć i zakończyć?": "A radio session or listening is in progress. Disconnect and quit?",
        "UWAGA: polecenie T 0 nie powiodło się: %@": "WARNING: the T 0 command failed: %@",
        "Zakończ": "Quit",
        "modem nie zakończył pracy po SIGTERM – zamykam go siłowo (SIGKILL)": "the modem did not exit after SIGTERM – force-killing it (SIGKILL)",
        "modem zakończył pracę – wyłączam nasłuch P2P": "the modem exited – turning off P2P listening",
        "modem zakończył pracę": "the modem exited",
        "nie można odczytać stanu PTT: %@": "cannot read the PTT state: %@",
        "zamykanie aplikacji": "quitting the app",
        "zamykanie: zwalniam PTT i zatrzymuję modem": "quitting: releasing PTT and stopping the modem",
        "zwalniam PTT (T 0): %@": "releasing PTT (T 0): %@",
    ]
}
