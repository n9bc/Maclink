import Foundation

extension Loc {
    /// Tłumaczenia tekstów obsługi TCI (klucz: tekst polski).
    static let englishTCI: [String: String] = [
        "BŁĄD uruchomienia serwera rigctld dla TCI: %@": "ERROR starting the rigctld server for TCI: %@",
        "BŁĄD: %@ (%@)": "ERROR: %@ (%@)",
        "Brak połączenia TCI z %@. Czy program SDR działa i ma włączone TCI? Domyślne porty: 50001 (ExpertSDR) albo 40001.": "No TCI connection to %@. Is the SDR program running with TCI enabled? Default ports: 50001 (ExpertSDR) or 40001.",
        "PTT „przez serwer CAT” kluczuje radio poleceniem TCI trx (przez Maclink).": "PTT “via CAT server” keys the radio with the TCI trx command (through Maclink).",
        "Połączenie TCI z programem SDR przerwane w trakcie sesji. Sprawdź, czy radio nie nadaje.": "The TCI connection to the SDR program was lost during the session. Check that the radio is not transmitting.",
        "Połączenie TCI z programem SDR przerwane: %@": "The TCI connection to the SDR program was lost: %@",
        "Programy SDR z TCI: ExpertSDR3, Thetis, deskHPSDR, Lyra… Port 50001 albo 40001. Dźwięk nadal idzie przez urządzenie dźwiękowe albo wirtualne urządzenie audio.": "SDR programs with TCI: ExpertSDR3, Thetis, deskHPSDR, Lyra… Port 50001 or 40001. Audio still goes through a sound device or a virtual audio device.",
        "TCI: podaj adres i port programu SDR w profilu.": "TCI: enter the SDR program's address and port in the profile.",
        "łączę z serwerem TCI %@": "connecting to the TCI server %@",
        "połączenie TCI przerwane: %@": "TCI connection lost: %@",
        "połączono z %@": "connected to %@",
        "serwer rigctld dla modemów: 127.0.0.1:%ld": "rigctld server for the modems: 127.0.0.1:%ld",
    ]
}
