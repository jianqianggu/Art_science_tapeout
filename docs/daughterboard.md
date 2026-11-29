# Daughterboard specification

The daughterboard connects the Tiny Tapeout chip (`tt_um_jianqianggu_avs_sink`) to a
USB-C charger and to your power-supply cables. It carries the USB PD PHY (an onsemi
FUSB302B), a Type-C port protector (TI TPD4S480), the power path from VBUS to the
output terminals, and nothing else: all negotiation logic is on the chip.

The board is specified for USB PD EPR: its protection, voltage ratings and
current path cover VBUS up to 28 V at 5 A. This chip (the `epr-1x1` design) uses
EPR AVS, 15.0-28.0 V at up to 5 A. The SPR AVS chip on `main` (9.0-20.0 V, 3 A)
uses the same board with the 2.9 A current-limit resistor.

> Status: this is a design specification, not a finished, tested board. Part
> numbers marked *example* are suggestions that fit the ratings below; check
> current stock (for example on JLCPCB/LCSC) and each part's datasheet before
> layout.

## 1. What the board must do

| # | Function | Requirement |
|---|---|---|
| F1 | USB-C sink connection | Receptacle with VBUS, GND, CC1, CC2, rated 5 A. Both CC pins are needed (plug orientation). |
| F2 | USB PD PHY | FUSB302B on CC1/CC2 and VBUS (through the TPD4S480), I2C to the chip. It provides the Rd terminations, BMC, CRC and GoodCRC. |
| F3 | Protection | TPD4S480 between the connector and the FUSB302B: CC short-to-VBUS protection up to 63 V (FUSB302B CC pins are rated 6 V), and its VBUS divider in front of the FUSB302B VBUS pin (rated 28 V). TVS on VBUS. |
| F4 | Switched output | VBUS reaches the output only when the chip asserts `OUT_EN`. Current limit set for the chip's contract (5.5 A for this EPR chip, 2.9 A for the SPR chip). Faults reported on `FAULT_N`. |
| F5 | Output connectors | Terminals for power-supply cables, rated 10 A or more. |
| F6 | Logic isolation | Only 3.3 V logic and GND cross the PMOD. VBUS and the output (up to 29.4 V with EPR) never reach the Tiny Tapeout board. |

## 2. Electrical ratings

| Parameter | Value | Why |
|---|---|---|
| VBUS operating range (this chip) | 5 V, then 15.0-28.0 V (EPR AVS), +/-5 % at the source | EPR AVS 15-28 V (140 W chargers) |
| VBUS range the board must survive | up to 28 V, +5 % = 29.4 V | top of the EPR AVS range |
| Components on VBUS / output | rated 60 V or more (capacitors 63 V or 100 V) | margin over 29.4 V and the TVS clamp voltage |
| Output current (this chip) | up to 5.0 A continuous (3.0 A on chargers below 140 W) | EPR AVS at 140 W: 140 W / 28 V = 5 A |
| eFuse current limit | **about 5.5 A with this chip** (2.9 A with the SPR chip on `main`) | AVS has no current limit at the charger; the sink must not draw more than it requested |
| Capacitance directly on VBUS (before the eFuse) | 1-10 µF | cSnkBulk at attach (USB PD R3.2 Table 7.24) |
| Total capacitance on VBUS with the output on | at most 100 µF (input + output side) | cSnkBulkPd |
| CC capacitance (each line, including the TPD4S480's ~74 pF) | 200-600 pF | FUSB302B reference schematic (Table 43) |
| Logic supply | 3.3 V from the PMOD, under 25 mA total | FUSB302B VDD 2.7-5.5 V; TPD4S480 VPWR 2.7-4.5 V; pull-ups; LEDs |
| Logic levels | 3.3 V CMOS | Tiny Tapeout IO |

## 3. Block diagram

```mermaid
flowchart LR
    subgraph USB["USB-C receptacle (5 A)"]
        VB[VBUS]
        CC1[CC1]
        CC2[CC2]
    end
    VB --> TVS["TVS<br/>standoff about 33 V"]
    TVS --> CIN["C_in<br/>4.7 µF 100 V"]
    CIN --> EF["eFuse 60 V, 6 A class<br/>ILIM 5.5 A (EPR chip)"]
    EF --> COUT["C_out<br/>up to 47 µF 63 V"]
    COUT --> OUT["Output terminals<br/>15.0-28.0 V (EPR chip)"]
    CC1 -->|C_CC1| TPD["TPD4S480<br/>CC OVP 63 V<br/>VBUS divider"]
    CC2 -->|C_CC2| TPD
    TVS -->|VBUS| TPD
    TPD -->|"CC1, CC2 (protected)"| FUSB["FUSB302BMPX"]
    TPD -->|"VBUS_LV (= VBUS up to 24 V, x0.42 above)"| FUSB
    FUSB <-->|"SCL, SDA (4.7 kΩ pull-ups)"| PMOD["uio PMOD<br/>to the Tiny Tapeout board"]
    FUSB -->|"INT_N (unused)"| PMOD
    PMOD -->|OUT_EN| EF
    EF -->|"fault (open drain)"| FLT((FAULT_N))
    TPD -->|"FLT (open drain)"| FLT
    FLT --> PMOD
    PMOD -->|"FULL_5A, ATTACHED, LOAD_STANDBY"| LEDS["status LEDs (optional)"]
    PMOD -->|3.3 V| FUSB
    PMOD -->|3.3 V| TPD
```

## 4. TPD4S480 port protector

From the TI TPD4S480 datasheet (SLVSH00, November 2024), WQFN-20 (RUK), 3 x 3 mm:

| TPD4S480 pin | Connect to | Notes |
|---|---|---|
| C_CC1 (4), C_CC2 (5) | USB-C CC1, CC2 | connector side, 63 V abs. max, ±65 V surge |
| CC1 (12), CC2 (11) | FUSB302B CC1, CC2 | protected side (6 V abs. max); the OVP FETs are about 0.27 Ω and turn off when CC rises above about 5.6-5.9 V |
| VBUS (20) | VBUS after the TVS | 63 V abs. max while powered |
| VBUS_LV (19) | FUSB302B VBUS, 0.1 µF to GND | equals VBUS (minus about 0.5 V) in SPR; VBUS x 0.42 when the divider is on. 24 V abs. max |
| EPR_EN (16) | GND | with EPR_EN low the divider switches on by itself above about 24 V (falls back below about 23 V), so the FUSB302B VBUS pin sees about 10-12 V at 24-28 V and VBUSOK stays high. The EPR chip does not drive it |
| EPR_BLK_G (17) | not connected | gate driver for an optional VBUS blocking FET; not needed here |
| FLT (9) | `FAULT_N`, wired with the eFuse fault output | open drain; one 10 kΩ pull-up to 3.3 V serves both |
| VPWR (10) | 3.3 V, 1 µF to GND | 2.7-4.5 V |
| VBIAS (3) | 0.1 µF to GND, **100 V rated** | the datasheet requires at least 63 V rating, recommends 100 V |
| RPD_G1 (7), RPD_G2 (6) | GND | dead-battery Rd not needed: the FUSB302B's Rd are on whenever the board has 3.3 V |
| C_SBU1/2, SBU1/2 (1, 2, 15, 14) | not used | follow the datasheet for unused SBU pins |
| GND (8, 13, 18), thermal pad | GND | |

Why it fixes both FUSB302B limits:

- **CC pins:** a damaged plug or cable can short VBUS (up to 28 V with EPR) onto CC.
  The TPD4S480's CC FETs open above about 5.9 V, so the FUSB302B (6 V) never sees it.
- **VBUS pin:** the FUSB302B VBUS pin is rated 28 V and only used to detect VBUS
  (threshold 4.0 V). Through VBUS_LV it sees about 4.5 V at 5 V (still above the
  threshold), the full voltage up to about 24 V, and VBUS x 0.42 above that
  (about 12.3 V at 29.4 V).

Caveat: with VPWR unpowered the TPD4S480 VBUS pin is only rated 24 V. Do not
remove the Tiny Tapeout board's power while a charger is in EPR mode (28 V).

## 5. PMOD connector (uio)

One 2x6 right-angle male header, 2.54 mm pitch, on the board edge. The pin
numbering below is the standard PMOD layout; check it against your Tiny Tapeout
demo board revision before ordering.

| PMOD pin | Signal | Chip pin | Direction (chip view) | Daughterboard side |
|---|---|---|---|---|
| 1 | SCL | uio[0] | open drain | FUSB302B SCL, 4.7 kΩ pull-up to 3.3 V |
| 2 | SDA | uio[1] | open drain, bidirectional | FUSB302B SDA, 4.7 kΩ pull-up to 3.3 V |
| 3 | INT_N | uio[2] | input (not used yet) | FUSB302B INT_N, pull-up to 3.3 V |
| 4 | FAULT_N | uio[3] | input | eFuse fault and TPD4S480 FLT (both open drain), 10 kΩ pull-up to 3.3 V |
| 5 | GND | | | ground |
| 6 | 3.3 V | | | FUSB302B VDD, TPD4S480 VPWR, pull-ups, LEDs |
| 7 | OUT_EN | uio[4] | output | eFuse enable, 100 kΩ pull-down (output off while the chip is not driving it) |
| 8 | FULL_5A | uio[5] | output | LED (optional) |
| 9 | ATTACHED | uio[6] | output | LED (optional) |
| 10 | LOAD_STANDBY | uio[7] | output | LED (optional) |
| 11 | GND | | | ground |
| 12 | 3.3 V | | | |

The UP and DOWN buttons (`ui[0]`, `ui[1]`) and the 7-segment display (`uo_out`)
are on the Tiny Tapeout demo board, not on the daughterboard.

## 6. Bill of materials

| Ref | Part | Value / rating | Notes |
|---|---|---|---|
| J1 | USB-C receptacle, 16-pin (USB 2.0) or 24-pin | VBUS/GND contacts rated 5 A | through-hole shell legs for strength; D+/D- and SBU unused. *Example:* GCT USB4105 family |
| U1 | onsemi FUSB302BMPX | MLP-14, I2C address 0x22 | JLCPCB/LCSC C132291. Other suffixes have other I2C addresses: the chip expects 0x22 |
| U2 | TI TPD4S480RUKR | WQFN-20 3 x 3 mm | LCSC C43131250 (about 3,000 in stock, about $1.7, at the time of writing). Wiring in section 4 |
| D1 | TVS on VBUS | standoff about 33 V (above 29.4 V), clamp under the eFuse and capacitor ratings | *Example:* SMBJ33A class (clamps around 53 V), so parts behind it are 60 V+ |
| U3 | eFuse / load switch | 60 V class, 6 A, adjustable ILIM, active-high EN at 3.3 V, open-drain fault, soft start, reverse blocking preferred | *Example:* TI TPS1663 (60 V, 6 A) |
| R_ILIM | eFuse current-limit resistor | per eFuse datasheet for 5.5 A | a second footprint (or jumper) for the 2.9 A value of the SPR chip |
| C1, C2 | CC capacitors (FUSB302B side) | 220 pF C0G, 50 V | with the TPD4S480's ~74 pF this stays inside 200-600 pF |
| C3, C4 | FUSB302B VDD decoupling | 0.1 µF + 1 µF, 10 V | at the VDD pins |
| C5 | TPD4S480 VBIAS | 0.1 µF X7R, 100 V | |
| C6 | TPD4S480 VPWR | 1 µF, 10 V | |
| C7 | TPD4S480 VBUS_LV | 0.1 µF, 50 V | |
| C8 | VBUS input capacitor | 4.7 µF X7R, 100 V | keep the total before U3 at or below 10 µF |
| C9 | output capacitor | up to 47 µF, 63 V (electrolytic or polymer) | keeps total VBUS capacitance under 100 µF |
| R1, R2 | I2C pull-ups | 4.7 kΩ | only one set on the bus |
| R3 | INT_N pull-up | 10 kΩ | |
| R4 | FAULT_N pull-up | 10 kΩ to 3.3 V | shared by the eFuse fault and TPD4S480 FLT (datasheet allows 1.7-300 kΩ) |
| R5 | OUT_EN pull-down | 100 kΩ | |
| R6 | output bleeder (optional) | 10 kΩ, 0.25 W | discharges C9 after unplugging (2.8 mA at 28 V) |
| D2-D4 | status LEDs (optional) | with 1-2.2 kΩ resistors | about 1 mA each from the chip pins |
| J2 | output terminals | 2-pin, 10 A or more: XT30, or 4 mm binding posts | label + and − |
| J3 | PMOD header | 2x6 right-angle male, 2.54 mm | |

FUSB302B pins not listed: the exposed pad goes to GND. VCONN is never switched
on (the chip writes VCONN_CC1 = VCONN_CC2 = 0); follow the FUSB302B datasheet
reference schematic for the VCONN pin.

## 7. PCB guidelines

| Item | Guideline |
|---|---|
| Size | about 55 x 35 mm; PMOD header on one short edge, USB-C and output terminals on the far edge |
| Stack-up | 2 layers, 1.6 mm, **2 oz (70 µm) copper** recommended for 5 A; 1 oz works with wider pours |
| Power traces | VBUS and output for 5 A: at least 1.5 mm on 2 oz, or about 3 mm on 1 oz (about 10 °C rise, IPC-2221); copper pours preferred |
| Power vias | at least 6 x 0.3 mm vias at every layer change on VBUS, output and GND |
| Ground | solid ground pour on both layers, stitched with vias |
| Clearance | at least 1 mm between VBUS/output nets (up to 29.4 V) and 3.3 V logic |
| TPD4S480 | right next to J1; C_CC traces short; VBIAS capacitor at the pin; thermal pad to the ground plane |
| FUSB302B | next to the TPD4S480; CC traces short and away from VBUS; C1/C2 and C3/C4 next to the pins |
| eFuse | follow its datasheet layout; at 5 A it dissipates about 0.75 W (with ~30 mΩ on-resistance), so give it copper area |
| Isolation | VBUS and the output are never routed toward the PMOD header |

## 8. What happens on the board, step by step

| Step | Chip | FUSB302B / TPD4S480 | Power path |
|---|---|---|---|
| Charger plugged in | resets the FUSB302B, waits for VBUSOK | Rd on both CC pins; VBUS_LV ≈ VBUS | 5 V on VBUS, eFuse off |
| ~10 ms | measures CC1/CC2, enables AUTO_CRC on the active CC; `ATTACHED` high | | |
| ~150 ms | receives Source_Capabilities, requests fixed 5 V with "EPR capable" | sends GoodCRC, sends the Request | VBUS stays 5 V (SPR contract) |
| ~200 ms | sends EPR_Mode Enter; charger checks the cable e-marker, acknowledges, succeeds | | |
| ~240 ms | receives EPR_Source_Capabilities chunk 0, sends a Chunk Request, receives chunk 1 | | |
| ~250 ms | sends EPR_Request 15.0 V at 5 A | | VBUS ramps 5 V to 15 V |
| ~300 ms | PS_RDY: `FULL_5A` and `OUT_EN` high | | eFuse turns on: output = 15.0 V |
| every 300 ms idle | sends EPR_KeepAlive | | |
| UP / DOWN | requests the next 0.5 V step | above about 24 V the TPD4S480 divider switches to 0.42x | VBUS (and output) follow; output stays on |
| Overload | `FAULT_N` low: `OUT_EN` low, display `E` | | eFuse limits, then turns off |
| CC short to VBUS | `FAULT_N` low (TPD4S480 FLT) | CC FETs open, FUSB302B protected | |
| Unplugged | detach after VBUS drops; fault cleared | | output discharges through R6 |

The output stays on during 0.5 V steps. It is off (`LOAD_STANDBY` high) only while
the charger moves from 5 V to the first AVS voltage (15 V), because the load may
then draw at most 500 mA (iSnkStdby).

## 9. Bring-up checklist

1. **No charger:** plug the daughterboard into the demo board, select the project,
   set the clock to 10 MHz. Check 3.3 V on the FUSB302B and the TPD4S480. `ATTACHED`
   stays low, the display is blank, `OUT_EN` is low, `FAULT_N` is high.
2. **Charger, no load:** plug in an EPR AVS charger (Apple 140 W) with a 5 A EPR
   cable. `ATTACHED` goes high, the display shows `-` then `0`, and `FULL_5A` and
   `OUT_EN` go high within about a second. The output reads 15.0 V +/-5 %.
   VBUS_LV reads about 0.5 V below VBUS.
3. **Steps:** press UP; the output steps 0.5 V per press up to 28.0 V (`d`), and
   DOWN steps back. Above about 24 V, VBUS_LV drops to about 0.42 x VBUS.
4. **Load:** with an electronic load, draw 1 A, 3 A, then 4.8 A at 15 V and 28 V.
   Check the eFuse and connector temperatures.
5. **Fault:** raise the load past the eFuse limit (or short the output through the
   load). The eFuse trips, `OUT_EN` drops, the display shows `E`. Unplug the
   charger to clear it.
6. **Non-EPR charger or cable:** the display stays at `-` (5 V) and `OUT_EN`
   stays low until the charger is unplugged. An SPR AVS charger (such as the Apple
   40 W) needs the SPR chip on `main`.
