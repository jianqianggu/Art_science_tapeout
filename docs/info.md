## How it works

This chip turns a USB-C charger that supports USB PD 3.2 SPR AVS (Adjustable
Voltage Supply) into a bench-style supply: 9.0 V to 20.0 V in 0.5 V steps, at up
to 3 A. It targets "40 W dynamic, 60 W max" chargers such as Apple's, which offer
2.65 A / 2.0 A at first and only offer 3 A when the sink asks for it with the
Capability Mismatch bit (USB PD R3.2 section 6.4.2.3).

The USB PD physical layer (BMC, 4b5b, CRC-32, GoodCRC, retries) is done by an
onsemi FUSB302B on a daughterboard. The chip drives it over I2C (address 0x22,
400 kHz) and runs the sink policy:

1. Reset and power up the FUSB302B, wait for VBUS, measure CC1 and CC2 to find
   the plug orientation, enable automatic GoodCRC on the active CC line.
2. Read each received packet from the RX FIFO and parse it as it streams in. In
   Source_Capabilities, find the SPR AVS APDO.
3. Request AVS 9.0 V at 2.0 A with Capability Mismatch set, then wait for Accept
   and PS_RDY.
4. Answer the charger's Get_Sink_Cap with 5 V fixed plus an SPR AVS APDO asking
   for 3 A in both ranges. The charger re-offers 3 A and the chip re-requests
   9.0 V at 3.0 A. `FULL_3A` and `OUT_EN` go high.

UP and DOWN then move the voltage in 0.5 V steps between 9.0 V and 20.0 V; the
output stays on during these steps. The chip also handles Soft_Reset (Accept),
unsupported messages (Not_Supported), failed transmissions and Hard Reset in both
directions. A Reject or a timeout restarts negotiation with a Hard Reset. If the
charger offers no AVS, the chip holds 5 V and sends a Hard Reset every 30 s.

To fit one tile, the voltage is kept as a 0.5 V step index and the charger's
current offer as a class (at least 3 A, at least 2 A, or less); the chip requests
3.0 A, 2.0 A or 1.0 A to match.

The display shows the contract voltage on one digit: the volts above 10, with
the decimal point meaning ".5". 9 V shows as `q` (the 9 shape without the bottom
bar), so the normal `9` stays 19 V.

| Voltage | Display |
|---|---|
| 0 V (no charger) | blank |
| 5 V (before AVS) | `-` |
| 9.0 V | `q` |
| 9.5 V | `q.` |
| 10.0 V | `0` |
| 13.5 V | `3.` |
| 19.0 V | `9` |
| 19.5 V | `9.` |
| 20.0 V | `F` |
| output fault | `E` |

`OUT_EN` turns on the daughterboard's eFuse only in the 3 A AVS contract, and is
off while the charger moves from 5 V to the first AVS voltage (`LOAD_STANDBY`).
If the eFuse pulls `FAULT_N` low while the output is on, the chip latches a
fault: output off and `E` on the display until the charger is unplugged or the
chip is reset.

## How to test

You need the daughterboard on the bidirectional PMOD (`uio`).

1. Set the clock to 10 MHz and press reset. Plug in the charger. `ATTACHED` goes
   high and the display shows `-`, then `q` within about half a second.
2. `FULL_3A` and `OUT_EN` go high once the charger has re-offered 3 A. The output
   terminals now carry 9.0 V.
3. Press UP (`ui[0]`) to go up 0.5 V per press (`q.`, `0`, `0.` ... `F` = 20.0 V).
   Press DOWN (`ui[1]`) to go back down to `q` (9.0 V).

The buttons are sampled every 10 ms, so they need no external debouncing.

## External hardware

A daughterboard on the bidirectional PMOD, specified in `docs/daughterboard.md`
in the project repository:

- USB-C receptacle (VBUS, GND, CC1, CC2) and an onsemi FUSB302BMPX
  (JLCPCB/LCSC C132291), powered from the PMOD 3.3 V, with 4.7 kΩ pull-ups on
  SCL (`uio[0]`) and SDA (`uio[1]`). INT_N goes to `uio[2]` (not used).
- A TI TPD4S480 port protector between the connector and the FUSB302B: CC
  short-to-VBUS protection up to 63 V (the FUSB302B CC pins are rated 6 V) and a
  VBUS divider in front of the FUSB302B VBUS pin. Its FLT output shares `FAULT_N`.
- A TVS on VBUS (standoff about 33 V) and at most 10 µF directly on VBUS.
- An eFuse (60 V class, current limit 2.9 A for this chip) from VBUS to the
  output, enabled by `OUT_EN` (`uio[4]`), with its fault output on `FAULT_N`
  (`uio[3]`, pulled up).
- Output terminals for power supply cables, rated 10 A. The power path is sized
  for 5 A so the same board can serve a later EPR (28 V) design.
- Optional LEDs on `FULL_3A` (`uio[5]`), `ATTACHED` (`uio[6]`) and
  `LOAD_STANDBY` (`uio[7]`).

Only 3.3 V logic and ground cross the PMOD. VBUS must never reach the Tiny
Tapeout board.
