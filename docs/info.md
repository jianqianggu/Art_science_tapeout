<!---

This file is used to generate your project datasheet. Please fill in the information below and delete any unused
sections.

You can also include images in this folder and reference them in the markdown. Each image must be less than
512 kb in size, and the combined size of all images must be less than 1 MB.
-->

## How it works

This is the policy state machine of a USB Power Delivery 3.2 sink that uses SPR AVS
(Adjustable Voltage Supply). It is written to get the full 3 A out of "40 W dynamic,
60 W max" chargers. These advertise 2.65 A / 2.0 A at first and only offer 3 A when
the sink asks for it with the Capability Mismatch bit (USB PD R3.2 section 6.4.2.3).

The chip has no USB-C PHY. A small built-in charger model plays the other side, so
the whole negotiation runs on its own after reset:

1. The sink starts on the 5 V default contract (display `-`).
2. The charger sends Source_Capabilities with the 40 W set.
3. The sink requests AVS 10.0 V at 2.65 A with Capability Mismatch set, then the
   charger replies Accept and PS_RDY.
4. The charger asks the sink what it needs (Get_Sink_Cap). The sink answers with a
   5 V fixed PDO and an SPR AVS APDO asking for 3 A in both ranges (`0xE004B12C`).
5. Because the sink asked for 3 A, the charger re-advertises 3.0 A, and the sink
   re-requests 10.0 V at 3.0 A. `FULL_3A` goes high.

After that, UP and DOWN move the AVS voltage in 0.5 V steps between 10.0 V and
20.0 V. Each press sends a new Request and waits for Accept and PS_RDY.

The display shows the voltage of the current contract on one digit: the volts above
10, with the decimal point meaning ".5".

| Voltage | Display |
|---|---|
| 5 V (default contract) | `-` |
| 10.0 V | `0` |
| 10.5 V | `0.` |
| 13.5 V | `3.` |
| 19.5 V | `9.` |
| 20.0 V | `F` |

`STATE[3:0]` on the bidirectional pins shows the sink state:

| Value | State |
|---|---|
| 0 | unattached |
| 1 | waiting for capabilities |
| 2 | evaluating capabilities |
| 3 | waiting for Accept |
| 4 | waiting for PS_RDY |
| 5 | AVS below 3 A, upgrade pending |
| 6 | AVS at 3 A |
| 7 | hard reset |
| 8 | no AVS offered (holds 5 V, sends Hard Reset after 30 s) |

`LOAD_STANDBY` is high during large voltage steps, when the load must drop to
standby current.

## How to test

1. Set the clock to 10 MHz and press reset. The display shows `-`, then `0` within
   about half a second, and `FULL_3A` goes high.
2. Press UP (`ui[0]`) to go up 0.5 V per press, for example `0.` then `1` then `1.`,
   until `F` (20.0 V).
3. Press DOWN (`ui[1]`) to go back down, to `0` (10.0 V) at the lowest.

The buttons are sampled every 10 ms, so they need no external debouncing.

## External hardware

None. The demo board's 7-segment display shows the voltage, and buttons or DIP
switches on `ui[0]` and `ui[1]` act as UP and DOWN.
