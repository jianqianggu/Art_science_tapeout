![](../../workflows/gds/badge.svg) ![](../../workflows/docs/badge.svg) ![](../../workflows/test/badge.svg) ![](../../workflows/fpga/badge.svg)

# USB PD AVS sink: a USB-C charger as a 9-20 V bench supply

A Tiny Tapeout chip (GF180, one 1x1 tile) that turns a USB-C charger with
**USB PD 3.2 SPR AVS** (Adjustable Voltage Supply) into an adjustable supply:
**9.0 V to 20.0 V in 0.5 V steps, up to 3 A** (the whole SPR AVS range), set with two buttons and shown on
the demo board's 7-segment display.

It is written for "40 W dynamic, 60 W max" chargers such as Apple's 40 W Dynamic
Power Adapter (A3365). These first offer only 2.65 A / 2.0 A on their AVS ranges
and offer 3 A once the sink asks for it with the Capability Mismatch bit
(USB PD R3.2 section 6.4.2.3). The chip does exactly that.

- Datasheet page for the shuttle: [docs/info.md](docs/info.md)
- Daughterboard specification: [docs/daughterboard.md](docs/daughterboard.md)
- Top module: `tt_um_jianqianggu_avs_sink`, clock 10 MHz

## Contents

1. [How it works](#how-it-works)
2. [Roles and responsibilities](#roles-and-responsibilities)
3. [Module layout](#module-layout)
4. [State diagrams](#state-diagrams)
5. [Pins](#pins)
6. [Build results](#build-results)
7. [Tests](#tests)
8. [Repository layout](#repository-layout)

## How it works

```mermaid
sequenceDiagram
    participant C as Charger (SPR AVS)
    participant F as FUSB302B (daughterboard)
    participant S as Chip (this design)
    C->>F: VBUS 5 V, Rp on CC
    S->>F: I2C: reset, power up, measure CC1/CC2, AUTO_CRC on the active CC
    C->>F: Source_Capabilities (AVS 9-15 V 2.65 A, 15-20 V 2.0 A)
    F->>S: RX FIFO (FUSB302B already sent GoodCRC)
    S->>F: Request: AVS 9.0 V, 2.0 A, Capability Mismatch
    F->>C: Request
    C->>F: Accept, then PS_RDY (VBUS = 9.0 V)
    C->>F: Get_Sink_Cap
    S->>F: Sink_Capabilities: 5 V fixed + AVS APDO asking 3 A (0xE004B12C)
    C->>F: Source_Capabilities (AVS 3.0 A / 3.0 A)
    S->>F: Request: AVS 9.0 V, 3.0 A
    C->>F: Accept, PS_RDY
    Note over S: FULL_3A and OUT_EN high: output on
    Note over S: UP / DOWN: Request the next 0.5 V step
```

## Roles and responsibilities

| Part | Responsible for | Not responsible for |
|---|---|---|
| **Chip** (`tt_um_jianqianggu_avs_sink`) | sink policy (what to request and when), PD message building and parsing, MessageID counter, FUSB302B setup and polling over I2C, timeouts and Hard Reset decisions, button handling, display, `OUT_EN` and fault latch | anything analog; CC signalling; current limiting |
| **FUSB302B** (daughterboard) | Rd terminations on CC1/CC2, BMC encode/decode, 4b5b, CRC-32, automatic GoodCRC, retries, VBUS detection, TX/RX FIFOs | message content (AVS is just data to it) |
| **Daughterboard protection and power path** | TPD4S480 (CC short-to-VBUS protection, VBUS divider for the FUSB302B), TVS, input/output capacitance limits, the eFuse (current limit 2.9 A, switching on `OUT_EN`, `FAULT_N`), output terminals; sized for 5 A and 28 V so it is EPR-ready | deciding the voltage |
| **Tiny Tapeout demo board** | 10 MHz clock, reset, 3.3 V supply, UP/DOWN inputs (`ui[0]`, `ui[1]`), 7-segment display (`uo_out`) | |
| **Charger** | the actual voltage and current, its own over-current protection | |

Interface between chip and daughterboard (all 3.3 V, one PMOD on `uio`):

| Signal | Pin | Driver | Meaning / timing |
|---|---|---|---|
| SCL | uio[0] | chip, open drain | I2C clock, 400 kHz, 4.7 kΩ pull-up on the daughterboard |
| SDA | uio[1] | both, open drain | I2C data; FUSB302B address 0x22 |
| INT_N | uio[2] | FUSB302B, open drain | interrupt; not used (the chip polls) |
| FAULT_N | uio[3] | eFuse and TPD4S480 FLT, open drain | low = over-current, or a CC over-voltage event; latched by the chip while the output is on |
| OUT_EN | uio[4] | chip | high = connect VBUS to the output: only in the 3 A AVS contract and not during the first 5 V to AVS transition |
| FULL_3A | uio[5] | chip | contract is at 3 A |
| ATTACHED | uio[6] | chip | FUSB302B configured, VBUS present |
| LOAD_STANDBY | uio[7] | chip | voltage transition into AVS in progress (load must stay under 500 mA) |

Full electrical requirements, BOM and layout rules: [docs/daughterboard.md](docs/daughterboard.md).

## Module layout

```mermaid
flowchart TB
    subgraph TOP["tt_um_jianqianggu_avs_sink (top)"]
        TICK["1 ms prescaler<br/>and 10 ms button sampler"]
        FSM["avs_sink_fsm<br/>sink policy"]
        DRV["fusb302_ctrl<br/>FUSB302B driver and message layer"]
        I2C["i2c_master<br/>byte level, open drain"]
        DISP["vdisp_1digit<br/>voltage on one digit"]
        OUTEN["OUT_EN and fault latch"]
    end
    BTN["UP / DOWN<br/>ui[0], ui[1]"] --> TICK
    TICK -->|"press pulses, 10 ms tick"| FSM
    TICK -->|"1 ms tick"| DRV
    DRV -->|"events: caps, Accept, Reject, PS_RDY,<br/>Get_Sink_Cap, Hard Reset, error;<br/>AVS position and current classes"| FSM
    FSM -->|"Request (step, class, CM),<br/>Sink_Caps, Hard Reset"| DRV
    DRV <-->|"START / STOP / WRITE / READ"| I2C
    I2C <-->|"SCL, SDA"| FUSB["FUSB302B"]
    FSM -->|"mode, step, FULL_3A, standby"| DISP
    FSM --> OUTEN
    FLT["FAULT_N"] --> OUTEN
    OUTEN -->|"OUT_EN"| EFUSE["eFuse"]
    DISP -->|"uo_out"| SEG["7-segment"]
```

| File | Module | Job | Interface |
|---|---|---|---|
| `src/tt_um_jianqianggu_avs_sink.v` | top | pins, 1 ms prescaler, button sampling (10 ms), `OUT_EN` and fault latch | Tiny Tapeout pins |
| `src/avs_sink_fsm.v` | `avs_sink_fsm` | sink policy: what to request, timers (10 ms ticks), Hard Reset decisions | events in; Request (step, current class, CM) out; contract (mode, step, full) out |
| `src/fusb302_ctrl.v` | `fusb302_ctrl` | FUSB302B setup, CC orientation, polling, RX FIFO parse (finds the SPR AVS APDO), TX FIFO packets (Request, Sink_Capabilities, Accept, Not_Supported), MessageID | I2C master commands; PD events to the FSM |
| `src/i2c_master.v` | `i2c_master` | one I2C command at a time: START, STOP, WRITE byte, READ byte + ACK/NACK | `go`/`busy` handshake, open-drain pin controls |
| `src/vdisp_1digit.v` | `vdisp_1digit` | contract voltage on one digit | mode, step, fault in; segments out |

Compact encodings used to fit one tile:

- **Voltage** is a 5-bit step index: 0 = 9.0 V, 1 = 9.5 V ... 22 = 20.0 V. The
  Request voltage field is 360 + 20 x step (25 mV units). After plugging in, the
  chip starts at 9.0 V.
- **Charger current** per AVS range is kept as a class: 3 = at least 3 A, 2 = at
  least 2 A, 1 = less. The chip requests 3.0 A, 2.0 A or 1.0 A to match, and sets
  Capability Mismatch whenever it is not 3 A.

## State diagrams

### Sink policy (`avs_sink_fsm`)

State numbers are the values of the internal `state` register: 0 UNATTACHED,
1 WAIT_CAPS, 2 EVAL, 3 WAIT_ACCEPT, 4 WAIT_PS_RDY, 5 AVS_LOW, 6 AVS_FULL,
7 HARD_RESET, 8 NO_AVS. From any state, a detach goes to UNATTACHED, and a
received Hard Reset or an unacknowledged message goes to HARD_RESET.

```mermaid
stateDiagram-v2
    [*] --> UNATTACHED
    UNATTACHED --> WAIT_CAPS: attached, 5 V default
    WAIT_CAPS --> EVAL: Source_Capabilities
    WAIT_CAPS --> HARD_RESET: 620 ms without caps
    EVAL --> NO_AVS: no SPR AVS APDO
    EVAL --> WAIT_ACCEPT: send Request (step, class, CM)
    WAIT_ACCEPT --> WAIT_PS_RDY: Accept
    WAIT_ACCEPT --> HARD_RESET: Reject, or no Accept in 30 ms
    WAIT_PS_RDY --> AVS_LOW: PS_RDY, CM set (below 3 A)
    WAIT_PS_RDY --> AVS_FULL: PS_RDY, 3 A
    WAIT_PS_RDY --> HARD_RESET: no PS_RDY in 800 ms
    AVS_LOW --> EVAL: new caps (3 A offered), UP, DOWN
    AVS_FULL --> EVAL: new caps, UP, DOWN
    NO_AVS --> EVAL: new caps
    NO_AVS --> HARD_RESET: 30 s on 5 V
    HARD_RESET --> WAIT_CAPS: after 1 s
```

`OUT_EN` is high only in `AVS_FULL`. Get_Sink_Cap is answered from any attached
state except `HARD_RESET`, without leaving the current state.

### FUSB302B driver (`fusb302_ctrl`)

Each state is one I2C transaction (a register write or a burst read).

```mermaid
stateDiagram-v2
    [*] --> SWRES
    SWRES --> PWR: Reset = SW_RES
    PWR --> CTL3: Power = 0x0F
    CTL3 --> WAITV: Control3 = AUTO_RETRY, 3 retries
    WAITV --> WAITV: read Status0 every 1 ms
    WAITV --> MEAS_CC1: VBUSOK
    MEAS_CC1 --> MEAS_CC2: MEAS_CC1, read BC_LVL after 2 ms
    MEAS_CC2 --> WAITV: no Rp on either CC
    MEAS_CC2 --> CONFIG: MEAS_CC2, read BC_LVL
    CONFIG --> PD_RESET: active CC, AUTO_CRC, TXCC, flush FIFOs
    PD_RESET --> IDLE: attached
    IDLE --> HARD_RESET_TX: Hard Reset requested
    IDLE --> TX: message pending, nothing in flight
    IDLE --> POLL: otherwise
    HARD_RESET_TX --> IDLE: Control3 SEND_HARD_RESET
    TX --> IDLE: packet into the TX FIFO, TXON
    POLL --> WAITV: VBUS lost (detach)
    POLL --> PD_RESET: Hard Reset received or sent
    POLL --> FIFO: RX FIFO not empty
    POLL --> IDLE: nothing received
    FIFO --> IDLE: parse packet, raise event
```

- `POLL` reads Interrupta, Interruptb, Status0 and Status1 (0x3E-0x41) in one
  burst. I_TXSENT increments the MessageID, I_RETRYFAIL reports an error to the
  policy, and I_HARDRST / I_HARDSENT reset the counters.
- `TX` writes `SOP1 SOP1 SOP1 SOP2 PACKSYM|len header data JAM_CRC EOP TXOFF TXON`
  into the TX FIFO in one burst.
- `FIFO` reads the token byte, the header, the data objects and the 4 CRC bytes,
  and parses them as they arrive (no packet buffer).

## Pins

| Pin | Use |
|---|---|
| `ui[0]` | UP (+0.5 V) |
| `ui[1]` | DOWN (-0.5 V) |
| `uo[6:0]` | display segments a-g |
| `uo[7]` | display decimal point (".5 V") |
| `uio[0..7]` | daughterboard, see the interface table above |

Display: the decimal point means ".5"; the digit is the volts above 10, with
two special shapes:

| Display | Voltage |
|---|---|
| `q` / `q.` | 9.0 V / 9.5 V (`q` is the 9 shape without the bottom bar) |
| `0` ... `8.` | 10.0 V ... 18.5 V |
| `9` / `9.` | 19.0 V / 19.5 V (normal 9, with the bottom bar) |
| `F` | 20.0 V |
| `-` | 5 V default (no AVS contract yet) |
| blank | no charger |
| `E` | output fault |

## Build results

GF180 (`gf180mcuD`), 1x1 tile, 10 MHz timing constraint (`CLOCK_PERIOD` 100 ns):

| Item | Value |
|---|---|
| Cell area | 32,430 µm² (flip-flops 13,814 µm²) |
| Core area | 51,967 µm² |
| Placement utilization | 74 % (`PL_TARGET_DENSITY_PCT` 80) |
| GDS, precheck, gate-level test, viewer | pass |

Two larger variants exist on other branches: `avs-sink` (the same design before
the 1x1 compaction, 1x2 tile) and `avs-sink-bmc` (the whole USB PD PHY on the
chip, no FUSB302B, 1x2 tile).

## Tests

| Test | How to run | What it covers |
|---|---|---|
| cocotb (CI) | `cd test && make -B` | attach on reset (RTL and gate level); full negotiation, 0.5 V steps, eFuse fault (RTL) |
| Local scenario | see [test/README.md](test/README.md) | everything above plus Not_Supported, GoodCRC filtering, Soft_Reset, replug, failed transmission, charger Hard Reset, CC2 orientation |

The testbench (`test/tb.v`) puts a behavioral FUSB302B (`test/fusb302_model.v`:
I2C slave, registers, FIFOs, token checks) on the chip's I2C pins, with a charger
policy (`test/fake_source.v`) behind it that behaves like a 40 W dynamic charger.
The model checks every packet the chip sends: framing tokens, header revision and
roles, MessageID sequence, and that the transmitter is enabled on the right CC.

## Repository layout

```
src/                  Verilog sources and the Tiny Tapeout flow config (config.json)
test/                 cocotb test, testbench, FUSB302B and charger models
docs/info.md          datasheet page used by Tiny Tapeout
docs/daughterboard.md daughterboard specification
info.yaml             Tiny Tapeout project description and pinout
```

## About Tiny Tapeout

Tiny Tapeout is an educational project that makes it easier and cheaper than ever
to get digital and analog designs manufactured on a real chip. See
https://tinytapeout.com and the [FAQ](https://tinytapeout.com/faq/).
