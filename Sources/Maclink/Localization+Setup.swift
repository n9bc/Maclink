import Foundation

extension Loc {
    /// Tłumaczenia tekstów dodanych w tej części (klucz: tekst polski).
    static let englishSetup: [String: String] = [
        "brak połączenia z serwerem CAT (%@). Sprawdź, czy program CAT działa, a przy wbudowanym Hamlib: kabel USB radia, model radia i port szeregowy.":
            "no connection to the CAT server (%@). Check that the CAT program is running or, with built-in Hamlib, the radio's USB cable, radio model and serial port.",
        "PRZERWANO: nie udało się ustawić radia przez CAT": "ABORTED: could not set the radio via CAT",
        "PRZERWANO: modem zakończył pracę zaraz po starcie (sprawdź ścieżkę programu, serwer CAT i urządzenia audio)":
            "ABORTED: the modem quit right after starting (check the program path, the CAT server and audio devices)",
        "Przewijaj do końca": "Follow",
        "Pokazuj najnowsze wpisy logu. Wyłącz, żeby czytać starsze.": "Keep showing the newest log entries. Turn off to read older ones.",
        "Brak bramek – kliknij „Odśwież z winlink.org”, żeby pobrać listę.": "No gateways – click “Refresh from winlink.org” to download the list.",
        "Brak bramek – kliknij „Zamów listę przez radio”; lista przyjdzie przy kolejnym połączeniu.": "No gateways – click “Request list by radio”; the list arrives with the next connection.",
    ]
}
