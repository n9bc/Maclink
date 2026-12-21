import XCTest
@testable import Maclink

final class FMChannelTests: XCTestCase {
    func testSimplexCommands() {
        XCTAssertEqual(FMChannelSetup.simplex.rigctlCommands, ["R None", "U TONE 0", "U TSQL 0"])
        XCTAssertTrue(FMChannelSetup.simplex.isSimplex)
    }

    func testRepeaterWithToneCommands() {
        let setup = FMChannelSetup(shift: .minus, offsetHz: 600_000, toneHz: 88.5, toneSquelch: false)
        XCTAssertEqual(setup.rigctlCommands, ["R -", "O 600000", "C 885", "U TONE 1", "U TSQL 0"])
        XCTAssertFalse(setup.isSimplex)
    }

    func testToneSquelchCommands() {
        let setup = FMChannelSetup(shift: .plus, offsetHz: 7_600_000, toneHz: 123.0, toneSquelch: true)
        XCTAssertEqual(setup.rigctlCommands, ["R +", "O 7600000", "C 1230", "U TONE 1", "\\set_ctcss_sql 1230", "U TSQL 1"])
        let simplexTSQL = FMChannelSetup(shift: .none, toneHz: 88.5, toneSquelch: true)
        XCTAssertEqual(simplexTSQL.rigctlCommands, ["R None", "C 885", "U TONE 1", "\\set_ctcss_sql 885", "U TSQL 1"])
    }

    /// Bez subtonu nie ma tonu blokady do ustawienia: samo wyłączenie TSQL, bez dodatkowych poleceń.
    func testToneSquelchWithoutToneOnlyDisablesTSQL() {
        let setup = FMChannelSetup(shift: .none, toneHz: 0, toneSquelch: true)
        XCTAssertEqual(setup.rigctlCommands, ["R None", "U TONE 0", "U TSQL 0"])
    }

    /// `c` to w Hamlib odczyt tonu (get_ctcss_tone), a nie ustawienie: rigctld odpowiada wartością
    /// zamiast RPRT i bierze dopisaną liczbę za kolejne polecenia. Ton blokady ustawia tylko
    /// `\set_ctcss_sql`, tuż przed włączeniem TSQL, i tylko gdy jest subton i blokada.
    func testToneSquelchNeverUsesToneGetter() {
        for shift in RepeaterShift.allCases {
            for tone in [0.0] + FMChannelSetup.ctcssTones {
                for squelch in [false, true] {
                    let commands = FMChannelSetup(shift: shift, toneHz: tone, toneSquelch: squelch).rigctlCommands
                    XCTAssertFalse(commands.contains { $0 == "c" || $0.hasPrefix("c ") }, "\(commands)")
                    let squelchTone = commands.filter { $0.hasPrefix("\\set_ctcss_sql") }
                    if tone > 0, squelch {
                        let tenths = Int((tone * 10).rounded())
                        XCTAssertTrue(commands.contains("C \(tenths)"), "\(commands)")
                        XCTAssertEqual(squelchTone, ["\\set_ctcss_sql \(tenths)"])
                        XCTAssertEqual(Array(commands.suffix(2)), ["\\set_ctcss_sql \(tenths)", "U TSQL 1"])
                    } else {
                        XCTAssertTrue(squelchTone.isEmpty, "\(commands)")
                        XCTAssertEqual(commands.last, "U TSQL 0")
                    }
                }
            }
        }
    }

    func testSummaryAndKey() {
        Loc.language = .pl
        defer { Loc.language = .pl }
        XCTAssertEqual(FMChannelSetup(shift: .minus, offsetHz: 600_000, toneHz: 88.5).summary, "przemiennik −600 kHz, subton 88.5 Hz")
        XCTAssertEqual(FMChannelSetup.simplex.summary, "simpleks, bez subtonu")
        XCTAssertEqual(FMChannelSetup.key(callsign: "sr5wlk", dialHz: 145_312_500), "SR5WLK|145312500")
        XCTAssertEqual(FMChannelSetup.ctcssTones.count, 50)
    }
}
