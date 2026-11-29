## How it works

This chip turns a USB-C charger that supports USB PD 3.2 EPR AVS (Extended
Power Range Adjustable Voltage Supply) into a bench-style supply: 15.0 V to
28.0 V in 0.5 V steps, at up to 5 A. It targets chargers whose adjustable range
is EPR AVS only, such as Apple's 140 W adapter (EPR AVS 15-28 V, 140 W).

The USB PD physical layer (BMC, 4b5b, CRC-32, GoodCRC, retries) is done by an
onsemi FUSB302B on a daughterboard. The chip drives it over I2C (address 0x22,
400 kHz) and runs the sink policy:

1. Reset and power up the FUSB302B, wait for VBUS, measure CC1 and CC2 to find
   the plug orientation, enable automatic GoodCRC on the active CC line.
2. Read each received packet from the RX FIFO and parse it as it streams in. In
   Source_Capabilities, read the "EPR Mode capable" bit of the 5 V PDO.
3. Request fixed 5 V with the "EPR capable" bit set, then wait for Accept and
   PS_RDY (an SPR explicit contract).
4. Send EPR_Mode (Enter, 140 W). The charger answers Enter Acknowledged, then
   Enter Succeeded within tEnterEPR (500 ms).
5. The charger sends EPR_Source_Capabilities in two chunks. The chip answers
   chunk 0 with a Chunk Request, and from chunk 1 keeps the EPR AVS APDO and its
   position (8 or more).
6. Send EPR_Request: 15.0 V at 5 A (3 A if the APDO's PDP is below 140 W), plus
   a copy of the APDO. After Accept and PS_RDY, `OUT_EN` goes high (`FULL_5A`
   too for a 5 A contract).
7. While idle, send EPR_KeepAlive every 300 ms (tSinkEPRKeepAlive is 250-500
   ms; the charger Hard Resets after about 1 s of silence in EPR Mode).

UP and DOWN then move the voltage in 0.5 V steps between 15.0 V and 28.0 V; the
output stays on during these steps. Every EPR AVS APDO covers at least 15-28 V
(USB PD R3.2 Table 10.15), so no range check is needed. The chip also handles
Get_Sink_Cap, Soft_Reset (Accept), unsupported messages (Not_Supported,
including EPR_Get_Sink_Cap), failed transmissions and Hard Reset in both
directions. A Reject or a timeout restarts negotiation with a Hard Reset. If the
charger refuses EPR Mode (for example Enter Failed because the cable is not EPR
capable) or offers no EPR AVS, the chip stays on 5 V (`-`) until it is unplugged.

To fit one tile, the voltage is kept as a 0.5 V step index, policy timers count
10 ms ticks, and only the first EPR AVS APDO is kept.

The display shows the contract voltage on one digit: the volts above 15 as a hex
digit, with the decimal point meaning ".5".

| Voltage | Display |
|---|---|
| 0 V (no charger) | blank |
| 5 V (before EPR, or EPR refused) | `-` |
| 15.0 V | `0` |
| 15.5 V | `0.` |
| 20.0 V | `5` |
| 24.0 V | `9` |
| 25.0 V | `A` |
| 26.0 V | `b` |
| 27.0 V | `C` |
| 28.0 V | `d` |
| output fault | `E` |

`OUT_EN` turns on the daughterboard's eFuse only in the EPR AVS contract, and is
off while the charger moves from 5 V to 15 V (`LOAD_STANDBY`). If the eFuse pulls
`FAULT_N` low while the output is on, the chip latches a fault: output off and
`E` on the display until the charger is unplugged or the chip is reset.

## How to test

You need the daughterboard on the bidirectional PMOD (`uio`), an EPR AVS charger
and a 5 A EPR cable (e-marked, 50 V). With a non-EPR cable the charger refuses
EPR Mode and the display stays on `-`.

1. Set the clock to 10 MHz and press reset. Plug in the charger. `ATTACHED` goes
   high and the display shows `-`, then `0` within about half a second.
2. `OUT_EN` (and `FULL_5A` on a 140 W charger) go high. The output terminals now
   carry 15.0 V.
3. Press UP (`ui[0]`) to go up 0.5 V per press (`0.`, `1`, ... `d` = 28.0 V).
   Press DOWN (`ui[1]`) to go back down to `0` (15.0 V).

The buttons are sampled every 10 ms, so they need no external debouncing.

## External hardware

A daughterboard on the bidirectional PMOD, specified in `docs/daughterboard.md`
in the project repository:

- USB-C receptacle (VBUS, GND, CC1, CC2) and an onsemi FUSB302BMPX
  (JLCPCB/LCSC C132291), powered from the PMOD 3.3 V, with 4.7 kΩ pull-ups on
  SCL (`uio[0]`) and SDA (`uio[1]`). INT_N goes to `uio[2]` (not used).
- A TI TPD4S480 port protector between the connector and the FUSB302B: CC
  short-to-VBUS protection up to 63 V (the FUSB302B CC pins are rated 6 V) and a
  VBUS divider in front of the FUSB302B VBUS pin (it switches to 0.42x above
  about 24 V). Its FLT output shares `FAULT_N`.
- A TVS on VBUS (standoff about 33 V) and at most 10 µF directly on VBUS.
- An eFuse (60 V class) from VBUS to the output, fitted with the 5.5 A current
  limit for this design, enabled by `OUT_EN` (`uio[4]`), with its fault output
  on `FAULT_N` (`uio[3]`, pulled up).
- Output terminals for power supply cables, rated 10 A, and a 5 A power path.
- Optional LEDs on `FULL_5A` (`uio[5]`), `ATTACHED` (`uio[6]`) and
  `LOAD_STANDBY` (`uio[7]`).

Only 3.3 V logic and ground cross the PMOD. VBUS must never reach the Tiny
Tapeout board.
