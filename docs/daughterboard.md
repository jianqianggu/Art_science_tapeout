# Daughterboard specification

The daughterboard connects the Tiny Tapeout chip (`tt_um_jianqianggu_avs_sink`) to a
USB-C charger and to your power-supply cables. It carries the USB PD PHY (an onsemi
FUSB302B), the power path from VBUS to the output terminals, and nothing else: all
negotiation logic is on the chip.

> Status: this is a design specification, not a finished, tested board. Part
> numbers marked *example* are suggestions that fit the ratings below; check
> current stock (for example on JLCPCB/LCSC) and each part's datasheet before
> layout.

## 1. What the board must do

| # | Function | Requirement |
|---|---|---|
| F1 | USB-C sink connection | Receptacle with VBUS, GND, CC1, CC2. Both CC pins are needed (plug orientation). |
| F2 | USB PD PHY | FUSB302B on CC1/CC2 and VBUS, I2C to the chip. It provides the Rd terminations, BMC, CRC and GoodCRC. |
| F3 | Protection | VBUS transients clamped below 28 V (FUSB302B VBUS abs. max). CC lines protected against a VBUS short (FUSB302B CC abs. max is 6 V). |
| F4 | Switched output | VBUS reaches the output only when the chip asserts `OUT_EN`. Current limited to just under 3 A. Fault reported on `FAULT_N`. |
| F5 | Output connectors | Terminals for power-supply cables, rated at least 5 A. |
| F6 | Logic isolation | Only 3.3 V logic and GND cross the PMOD. VBUS and the output (up to 21 V) never reach the Tiny Tapeout board. |

## 2. Electrical ratings

| Parameter | Value | Why |
|---|---|---|
| VBUS operating range | 5 V default, then 9.0-20.0 V (AVS), +/-5 % at the source | SPR AVS voltage range and tolerance (USB PD R3.2 Table 10.9) |
| VBUS max with tolerance | 21 V | 20 V + 5 % |
| Components on VBUS / output | rated 30 V or more (capacitors 35 V or 50 V) | margin over 21 V |
| Output current | up to 3.0 A continuous | the 3 A AVS contract |
| eFuse current limit | about 2.8-2.9 A | AVS has no current limit at the charger; the sink must not draw more than it requested |
| Capacitance directly on VBUS (before the eFuse) | 1-10 µF | cSnkBulk at attach (USB PD R3.2 Table 7.24) |
| Total capacitance on VBUS with the output on | at most 100 µF (input + output side) | cSnkBulkPd |
| CC receiver capacitance | 200-600 pF per CC line | FUSB302B reference schematic (Table 43) |
| Logic supply | 3.3 V from the PMOD, under 20 mA total | FUSB302B VDD 2.7-5.5 V; pull-ups; LEDs |
| Logic levels | 3.3 V CMOS | Tiny Tapeout IO |

## 3. Block diagram

```mermaid
flowchart LR
    subgraph USB["USB-C receptacle"]
        VB[VBUS]
        CC1[CC1]
        CC2[CC2]
        G[GND]
    end
    VB --> TVS["TVS<br/>Vrwm at least 21 V<br/>clamp under 28 V"]
    TVS --> CIN["C_in<br/>4.7 µF 50 V"]
    CIN --> EF["eFuse<br/>ILIM ~2.9 A"]
    EF --> COUT["C_out<br/>up to 47 µF 35 V"]
    COUT --> OUT["Output terminals<br/>9.0-20.0 V, 3 A"]
    CC1 --> OVP["CC OVP / ESD"]
    CC2 --> OVP
    OVP --> CR["2 x 330 pF C0G"]
    CR --> FUSB["FUSB302BMPX"]
    TVS -->|VBUS sense| FUSB
    FUSB <-->|"SCL, SDA (4.7 kΩ pull-ups)"| PMOD["uio PMOD<br/>to the Tiny Tapeout board"]
    FUSB -->|"INT_N (unused)"| PMOD
    PMOD -->|OUT_EN| EF
    EF -->|FAULT_N| PMOD
    PMOD -->|"FULL_3A, ATTACHED, LOAD_STANDBY"| LEDS["status LEDs (optional)"]
    PMOD -->|3.3 V| FUSB
```

## 4. PMOD connector (uio)

One 2x6 right-angle male header, 2.54 mm pitch, on the board edge. The pin
numbering below is the standard PMOD layout; check it against your Tiny Tapeout
demo board revision before ordering.

| PMOD pin | Signal | Chip pin | Direction (chip view) | Daughterboard side |
|---|---|---|---|---|
| 1 | SCL | uio[0] | open drain | FUSB302B SCL, 4.7 kΩ pull-up to 3.3 V |
| 2 | SDA | uio[1] | open drain, bidirectional | FUSB302B SDA, 4.7 kΩ pull-up to 3.3 V |
| 3 | INT_N | uio[2] | input (not used yet) | FUSB302B INT_N, pull-up to 3.3 V |
| 4 | FAULT_N | uio[3] | input | eFuse fault (open drain), 10 kΩ pull-up to 3.3 V |
| 5 | GND | | | ground |
| 6 | 3.3 V | | | FUSB302B VDD, pull-ups, LEDs |
| 7 | OUT_EN | uio[4] | output | eFuse enable, 100 kΩ pull-down (output off while the chip is not driving it) |
| 8 | FULL_3A | uio[5] | output | LED (optional) |
| 9 | ATTACHED | uio[6] | output | LED (optional) |
| 10 | LOAD_STANDBY | uio[7] | output | LED (optional) |
| 11 | GND | | | ground |
| 12 | 3.3 V | | | |

The UP and DOWN buttons (`ui[0]`, `ui[1]`) and the 7-segment display (`uo_out`)
are on the Tiny Tapeout demo board, not on the daughterboard.

## 5. Bill of materials

| Ref | Part | Value / rating | Notes |
|---|---|---|---|
| J1 | USB-C receptacle, 16-pin (USB 2.0) or 24-pin | VBUS/GND contacts >= 3 A (5 A preferred) | through-hole shell legs for strength; D+/D- and SBU unused. *Example:* GCT USB4105 family |
| U1 | onsemi FUSB302BMPX | MLP-14, I2C address 0x22 | JLCPCB/LCSC C132291. Other suffixes have other I2C addresses: the chip expects 0x22 |
| U2 | CC over-voltage protection | CC OVP >= 22 V, ESD | protects the 6 V CC pins if a cable shorts VBUS to CC. *Example:* TI TPD2S300 or ST TCPP01-M12 |
| D1 | TVS on VBUS | Vrwm >= 21 V, clamp < 28 V at the expected surge | a "flat clamp" type fits; a plain SMBJ22A clamps near 35 V, which exceeds the FUSB302B VBUS rating. *Example:* TI TVS2200 class |
| U3 | eFuse / load switch | Vin 4-21 V operating, >= 28 V abs. max, adjustable ILIM to ~2.9 A, active-high EN at 3.3 V, open-drain fault, soft start, reverse blocking preferred | *Example:* TI TPS1663 (60 V, adjustable current limit) |
| R_ILIM | eFuse current-limit resistor | per eFuse datasheet for ~2.9 A | |
| C1, C2 | CC capacitors | 330 pF C0G, 50 V | 200-600 pF range, close to U1 |
| C3, C4 | FUSB302B VDD decoupling | 0.1 µF + 1 µF, 10 V | at VDD pins |
| C5 | VBUS input capacitor | 4.7 µF X7R, 50 V | keep the total before U3 at or below 10 µF |
| C6 | output capacitor | up to 47 µF, 35 V (electrolytic or polymer) | keeps total VBUS capacitance under 100 µF |
| R1, R2 | I2C pull-ups | 4.7 kΩ | only one set on the bus |
| R3 | INT_N pull-up | 10 kΩ | |
| R4 | FAULT_N pull-up | 10 kΩ to 3.3 V | not to VBUS |
| R5 | OUT_EN pull-down | 100 kΩ | |
| R6 | output bleeder (optional) | 10 kΩ, 0.125 W | discharges C6 after unplugging (2 mA at 20 V) |
| D2-D4 | status LEDs (optional) | with 1-2.2 kΩ resistors | about 1 mA each from the chip pins |
| J2 | output terminals | 2-pin, >= 5 A: 5.08 mm screw terminal, XT30, or 4 mm binding posts | label + and − |
| J3 | PMOD header | 2x6 right-angle male, 2.54 mm | |

FUSB302B pins not listed: the exposed pad goes to GND. VCONN is never switched
on (the chip writes VCONN_CC1 = VCONN_CC2 = 0); follow the datasheet reference
schematic for the VCONN pin.

## 6. PCB guidelines

| Item | Guideline |
|---|---|
| Size | about 50 x 30 mm is enough; PMOD header on one short edge, USB-C and output terminals on the far edge |
| Stack-up | 2 layers, 1.6 mm, 1 oz (35 µm) copper |
| Power traces | VBUS and output at least 1.5 mm wide (3 A at about 10 °C rise on 1 oz outer copper, IPC-2221), or copper pours |
| Power vias | at least 4 x 0.3 mm vias at every layer change on VBUS, output and GND |
| Ground | solid ground pour on both layers, stitched with vias |
| Clearance | at least 1 mm between 21 V nets (VBUS, output) and 3.3 V logic |
| FUSB302B | close to J1; CC traces short and away from VBUS; C1/C2 and C3/C4 next to the pins |
| eFuse | follow its datasheet layout (sense and thermal pad) |
| Isolation | VBUS and the output are never routed toward the PMOD header |

## 7. What happens on the board, step by step

| Step | Chip | FUSB302B | Power path |
|---|---|---|---|
| Charger plugged in | resets the FUSB302B, waits for VBUSOK | Rd on both CC pins, measures VBUS | 5 V on VBUS, eFuse off |
| ~10 ms | measures CC1/CC2, enables AUTO_CRC on the active CC; `ATTACHED` high | | |
| ~150 ms | receives Source_Capabilities, requests 9.0 V at 2.0 A with Capability Mismatch | sends GoodCRC, sends the Request | VBUS ramps 5 V to 9 V |
| ~200 ms | answers Get_Sink_Cap (3 A wanted) | | |
| ~450 ms | re-requests 9.0 V at 3.0 A; `FULL_3A` and `OUT_EN` high | | eFuse turns on: output = 9.0 V |
| UP / DOWN | requests the next 0.5 V step | | VBUS (and output) follow; output stays on |
| Overload | `FAULT_N` low: `OUT_EN` low, display `E` | | eFuse limits, then turns off |
| Unplugged | detach after VBUS drops; fault cleared | | output discharges through R6 |

The output stays on during 0.5 V steps. It is off (`LOAD_STANDBY` high) only while
the charger moves from the 5 V default to the first AVS voltage, because the load
may then draw at most 500 mA (iSnkStdby).

## 8. Bring-up checklist

1. **No charger:** plug the daughterboard into the demo board, select the project,
   set the clock to 10 MHz. Check 3.3 V on the FUSB302B. `ATTACHED` stays low, the
   display is blank, `OUT_EN` is low.
2. **Charger, no load:** plug in an SPR AVS charger. `ATTACHED` goes high, the
   display shows `-` then `q`, and `FULL_3A` and `OUT_EN` go high within about a
   second. The output reads 9.0 V +/-5 % (display `q`).
3. **Steps:** press UP; the output steps 0.5 V per press up to 20.0 V (`F`), and
   DOWN steps back.
4. **Load:** with an electronic load, draw 1 A, 2 A, then 2.8 A at 9 V and 20 V.
   Check the eFuse and connector temperatures.
5. **Fault:** raise the load past the eFuse limit (or short the output through the
   load). The eFuse trips, `OUT_EN` drops, the display shows `E`. Unplug the
   charger to clear it.
6. **Non-AVS charger:** the display stays at `-` (5 V) and `OUT_EN` stays low; the
   chip sends a Hard Reset every 30 s.
