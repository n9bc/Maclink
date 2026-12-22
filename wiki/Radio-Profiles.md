# Radio profiles

A profile holds everything for one radio. Switch profiles with the menu in the
toolbar; tuning, modem, gateway list and default station follow it.

| Setting | Values |
|---|---|
| Link type | VARA HF, VARA FM |
| Radio mode | HF: DATA-U (PKTUSB) or USB · FM: FM or DATA-FM (PKTFM) |
| Modem | XaraNext (VARA), ARDOP, Mercury, ION-HF, Data2G — see [Modems](Modems) |
| Bandwidth | VARA HF: 500 / 2300 / 2750 Hz · VARA FM: narrow / wide · ARDOP: 200–2000 Hz |
| CAT control | external CAT server, built-in [Hamlib](Hamlib), or TCI (SDR programs) |
| PTT | via CAT server, or VOX |
| Audio | input and output sound device |
| Levels | drive slider (dB, with TX and ALC meters), PTT lead/tail (ms), TX buffer (ms) |
| Busy channel | wait for a clear channel (default) or *connect without waiting* |

**Radio mode.** Prefer DATA-U if the radio has a data mode: it takes audio
from the data input and mutes the microphone. Radios without one (e.g.
IC-706MKIIG on HF) use plain **USB**: unplug or mute the mic, turn off the
speech processor, use a wide TX filter.

**Tuning.** Maclink sets the frequency first and the mode second (many radios
restore the band's last mode on a band change), then reads the radio back.
If the mode is still wrong, it refuses to transmit and says so.

## TCI (SDR programs)

Choose **TCI** under CAT control for an SDR program with a TCI server:
ExpertSDR3, Thetis, deskHPSDR, Lyra and others. Enter the program's address
and port: **50001** (ExpertSDR, the default) or **40001** (Lyra, deskHPSDR).
Turn TCI on in the SDR program first.

Maclink connects to the program over TCI and runs its own small
rigctld-compatible server on 127.0.0.1 for the modems, so frequency, mode,
PTT and split work as with any other CAT server. Use PTT **via CAT server**;
it keys the radio with the TCI `trx` command. Audio does **not** go over TCI
yet: pick the SDR's sound device, or a virtual audio device (e.g. BlackHole)
routed in the SDR program, as input and output. Maclink never sends TCI
`start`/`stop`, so it does not switch the SDR on or off. If the TCI
connection drops during a session, Maclink ends the session; check that the
radio is not left transmitting.

## FM channel

With an FM profile Maclink also sets the rest of the channel after tuning.
VARA FM gateways usually work simplex, so by default it sends `R None` (no
shift), `U TONE 0` and `U TSQL 0` (no tone), which clears a DUP− or a tone left
by another program. For a gateway on a repeater choose **Repeater and tone…**
in the station menu (RMS list or Favorites): direction, offset in kHz, CTCSS
tone and optionally TSQL. Commands the radio or CAT server rejects are logged
as warnings; if `R None` is rejected Maclink tries `R 0`, `R =`, `R OFF` and
finally `O 0`. The “Set repeater shift and tone” switch in the profile turns
it all off.

## Examples (tested)

**Yaesu FT-710** — external CAT server 127.0.0.1:4532 (CAT Share in FT-710
Control, *Allow PTT* on), audio *USB Audio Device*, DATA-U, PTT via CAT server.

**Yaesu FT-710 with built-in Hamlib** — model 1049, `/dev/cu.usbserial-…`,
38400 baud, PTT CAT, audio *USB Audio Device*, DATA-U. In the radio choose a
**digital-mode preset** (e.g. the FT8 preset) that sends receive audio to the
rear USB and takes modulation from USB — without it the modem hears silence
(VU −120 dBFS).

**Icom IC-706MKIIG** — external CAT program on 127.0.0.1:4599 keying PTT with
RTS, sound card connected to the radio, VARA FM narrow on 2 m (or USB on HF).

**Icom IC-9700** — built-in Hamlib, model 3081, `/dev/cu.usbserial-…20`,
115200 baud, PTT via CAT, DATA-FM, audio *USB Audio CODEC*. If the modem keeps
reporting a busy channel, enable *Connect without waiting for a clear channel*
(and check the waterfall before connecting).

Keep CAT servers listening on 127.0.0.1 only: network access lets anyone on
the LAN key your transmitter.

**Modem.** Besides XaraNext (VARA) an HF profile can use ARDOP, Mercury, ION-HF
or Data2G — see [Modems](Modems).
