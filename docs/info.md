<!---

This file is used to generate your project datasheet. Please fill in the information below and delete any unused
sections.

You can also include images in this folder and reference them in the markdown. Each image must be less than
512 kb in size, and the combined size of all images must be less than 1 MB.
-->

## How it works

This chip turns a USB-C charger that supports USB PD 3.2 SPR AVS (Adjustable
Voltage Supply) into a bench-style supply: 10.0 V to 20.0 V in 0.5 V steps, at up
to 3 A. It targets "40 W dynamic, 60 W max" chargers such as Apple's, which offer
2.65 A / 2.0 A at first and only offer 3 A when the sink asks for it with the
Capability Mismatch bit (USB PD R3.2 section 6.4.2.3).

The whole USB PD stack is on the chip. The daughterboard only provides the analog
parts of the CC line (comparators and a 1.2 V driver).

| Block | Module | What it does |
|---|---|---|
| Timebase, buttons | `tick_1ms`, `ui_buttons` | 1 ms tick; UP/DOWN sampled every 10 ms |
| Type-C | `pd_attach` | VBUS + Rp on exactly one CC for 20 ms = attached; that CC is active |
| PHY receive | `pd_bmc_rx`, `pd_rx_framer` | BMC edge timing to bits; SOP / Hard Reset detection; 4b5b to bytes; CRC-32 check |
| PHY transmit | `pd_tx_framer`, `pd_bmc_tx` | preamble, SOP, 4b5b bytes + CRC-32, EOP; BMC with trailing edge and hold-low |
| PHY helpers | `pd_4b5b_enc`, `pd_4b5b_dec`, `pd_crc32` | symbol tables; CRC-32 (04C11DB7, one nibble per update) |
| Protocol | `pd_link` | GoodCRC replies, GoodCRC wait (~1 ms) with 2 retries, inter-frame gap, Hard Reset |
| Messages | `pd_msg` | builds Request / Sink_Capabilities / Accept / Not_Supported, parses Source_Capabilities for the SPR AVS APDO, MessageIDs |
| Policy | `avs_sink_fsm` | 5 V, then AVS 10.0 V with Capability Mismatch, answers Get_Sink_Cap with 3 A, re-requests at 3 A, voltage steps, resets |
| Output | `out_guard`, `vdisp_1digit` | eFuse enable and fault latch; voltage on one digit |

Negotiation after the charger is plugged in:

1. 5 V default contract (display `-`).
2. Source_Capabilities with the 40 W set; the chip requests AVS 10.0 V at 2.65 A
   with Capability Mismatch set, then Accept and PS_RDY follow.
3. The charger asks Get_Sink_Cap; the chip answers 5 V fixed + an SPR AVS APDO
   asking for 3 A in both ranges (`0xE004B12C`).
4. The charger re-offers 3 A; the chip re-requests 10.0 V at 3.0 A. `FULL_3A` and
   `OUT_EN` go high.

UP and DOWN then move the voltage in 0.5 V steps between 10.0 V and 20.0 V. The
chip also handles Soft_Reset (Accept), unsupported messages (Not_Supported),
lost GoodCRCs (retries), and Hard Reset in both directions. If the charger offers
no AVS, it holds 5 V and sends a Hard Reset every 30 s.

The display shows the contract voltage on one digit: volts above 10, with the
decimal point meaning ".5".

| Voltage | Display |
|---|---|
| 0 V (no charger) | blank |
| 5 V (before AVS) | `-` |
| 10.0 V | `0` |
| 10.5 V | `0.` |
| 13.5 V | `3.` |
| 19.5 V | `9.` |
| 20.0 V | `F` |
| output fault | `E` |

`OUT_EN` turns on the daughterboard's eFuse only in the 3 A AVS contract and
turns it off while the voltage is changing (`LOAD_STANDBY`). If the eFuse pulls
`FAULT_N` low while the output is on, the chip latches a fault: output off and
`E` on the display until the charger is unplugged or the chip is reset.

## How to test

You need the daughterboard (below) on the input PMOD (`ui`) and the
bidirectional PMOD (`uio`). Keep the demo board's DIP switches for `ui[2..5]` off.

1. Set the clock to 10 MHz and press reset. Plug in the charger. `ATTACHED` goes
   high after about 20 ms and the display shows `-`, then `0` within about half a
   second.
2. `FULL_3A` and `OUT_EN` go high once the charger has re-offered 3 A. The output
   terminals now carry 10.0 V.
3. Press UP (`ui[0]`) to go up 0.5 V per press (`0.`, `1`, `1.` ... `F` = 20.0 V),
   DOWN (`ui[1]`) to go back down.

## External hardware

A daughterboard across the input and bidirectional PMODs:

- USB-C receptacle (VBUS, GND, CC1, CC2) and 5.1 kΩ Rd from each CC to ground.
- One comparator per CC line, threshold about 0.55 V with some hysteresis, output
  to `CC1_RX` (`ui[2]`) / `CC2_RX` (`ui[3]`) at 3.3 V logic. A small RC filter
  (about 100 ns) in front of each comparator.
- A 1.2 V supply and two tri-state buffers powered from it (e.g. 74AUP1G126),
  input from `CC_TX` (`uio[0]`), enables from `CC1_TX_EN` / `CC2_TX_EN`
  (`uio[1]`, `uio[2]`), each driving its CC line through a series resistor. The
  driver output impedance must be 33-75 Ω and the rise/fall times at least
  300 ns (USB PD R3.2 5.8.5), so size the series R and a small capacitor for that.
- VBUS detection to `VBUS_DET` (`ui[4]`): for example a divider into a comparator
  or a small MOSFET, high above about 4 V, never more than 3.3 V on the pin.
- TVS diode on VBUS rated above 21 V, and no more than 10 µF directly on VBUS.
- An eFuse or load switch (24 V+, about 3 A limit) from VBUS to the output,
  enabled by `OUT_EN` (`uio[3]`), its fault output on `FAULT_N` (`ui[5]`, pulled up).
- Output terminals for power supply cables.

Only 3.3 V logic and ground cross the PMODs. VBUS (up to 20 V) must never reach
the Tiny Tapeout board.
