![](../../workflows/gds/badge.svg) ![](../../workflows/docs/badge.svg) ![](../../workflows/test/badge.svg) ![](../../workflows/fpga/badge.svg)

# USB PD EPR AVS sink: a 140 W USB-C charger as a 15-28 V bench supply

A Tiny Tapeout chip (GF180, one 1x1 tile) that turns a USB-C charger with
**USB PD 3.2 EPR AVS** (Extended Power Range Adjustable Voltage Supply) into an
adjustable supply: **15.0 V to 28.0 V in 0.5 V steps, up to 5 A**, set with two
buttons and shown on the demo board's 7-segment display.

It is written for chargers whose adjustable range is EPR AVS only, such as
Apple's 140 W USB-C Power Adapter (EPR AVS 15-28 V, 140 W). EPR needs more than
a Request: the chip enters EPR Mode, reassembles the chunked
EPR_Source_Capabilities, sends EPR_Request with a copy of the APDO, and keeps the
EPR contract alive with EPR_KeepAlive.

This is the `epr-1x1` branch. The SPR AVS chip (9.0-20.0 V, 3 A, for chargers
such as the Apple 40 W Dynamic) is on `main`; both use the same daughterboard.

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
    participant C as Charger (EPR AVS)
    participant F as FUSB302B (daughterboard)
    participant S as Chip (this design)
    C->>F: VBUS 5 V, Rp on CC
    S->>F: I2C: reset, power up, measure CC1/CC2, AUTO_CRC on the active CC
    C->>F: Source_Capabilities (5 V PDO: EPR Mode capable)
    F->>S: RX FIFO (FUSB302B already sent GoodCRC)
    S->>F: Request: fixed 5 V, EPR capable (0x10419064)
    C->>F: Accept, PS_RDY (SPR contract, 5 V)
    S->>F: EPR_Mode: Enter, 140 W (0x018C0000)
    C->>F: EPR_Mode: Enter Acknowledged, then Enter Succeeded
    C->>F: EPR_Source_Capabilities chunk 0 (26 of 36 bytes)
    S->>F: Chunk Request (chunk 1)
    C->>F: EPR_Source_Capabilities chunk 1 (28 V fixed, EPR AVS 15-28 V 140 W)
    S->>F: EPR_Request: 15.0 V, 5 A (0x9044B064) + APDO copy
    C->>F: Accept, PS_RDY (VBUS = 15.0 V)
    Note over S: FULL_5A and OUT_EN high: output on
    S->>F: EPR_KeepAlive every 300 ms (charger answers EPR_KeepAlive_Ack)
    Note over S: UP / DOWN: EPR_Request the next 0.5 V step
```

## Roles and responsibilities

| Part | Responsible for | Not responsible for |
|---|---|---|
| **Chip** (`tt_um_jianqianggu_avs_sink`) | sink policy (what to request and when), PD message building and parsing, MessageID counter, FUSB302B setup and polling over I2C, timeouts and Hard Reset decisions, button handling, display, `OUT_EN` and fault latch | anything analog; CC signalling; current limiting |
| **FUSB302B** (daughterboard) | Rd terminations on CC1/CC2, BMC encode/decode, 4b5b, CRC-32, automatic GoodCRC, retries, VBUS detection, TX/RX FIFOs | message content (AVS is just data to it) |
| **Daughterboard protection and power path** | TPD4S480 (CC short-to-VBUS protection, VBUS divider for the FUSB302B), TVS, input/output capacitance limits, the eFuse (current limit 5.5 A, switching on `OUT_EN`, `FAULT_N`), output terminals; sized for 5 A and 28 V | deciding the voltage |
| **Tiny Tapeout demo board** | 10 MHz clock, reset, 3.3 V supply, UP/DOWN inputs (`ui[0]`, `ui[1]`), 7-segment display (`uo_out`) | |
| **Charger** | the actual voltage and current, checking the cable's e-marker before EPR Mode, its own over-current protection | |

Interface between chip and daughterboard (all 3.3 V, one PMOD on `uio`):

| Signal | Pin | Driver | Meaning / timing |
|---|---|---|---|
| SCL | uio[0] | chip, open drain | I2C clock, 400 kHz, 4.7 kΩ pull-up on the daughterboard |
| SDA | uio[1] | both, open drain | I2C data; FUSB302B address 0x22 |
| INT_N | uio[2] | FUSB302B, open drain | interrupt; not used (the chip polls) |
| FAULT_N | uio[3] | eFuse and TPD4S480 FLT, open drain | low = over-current, or a CC over-voltage event; latched by the chip while the output is on |
| OUT_EN | uio[4] | chip | high = connect VBUS to the output: only in the EPR AVS contract and not during the 5 V to 15 V transition |
| FULL_5A | uio[5] | chip | EPR AVS contract is at 5 A (charger PDP 140 W or more) |
| ATTACHED | uio[6] | chip | FUSB302B configured, VBUS present |
| LOAD_STANDBY | uio[7] | chip | voltage transition from 5 V into EPR AVS in progress (load must stay under 500 mA) |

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
    DRV -->|"events: SPR caps, EPR caps, EPR_Mode result,<br/>Accept, Reject, PS_RDY, Get_Sink_Cap, Hard Reset, error"| FSM
    FSM -->|"Request 5 V / EPR_Request (step), EPR_Mode Enter,<br/>EPR_KeepAlive, Sink_Caps, Hard Reset"| DRV
    DRV <-->|"START / STOP / WRITE / READ"| I2C
    I2C <-->|"SCL, SDA"| FUSB["FUSB302B"]
    FSM -->|"mode, step, standby"| DISP
    FSM --> OUTEN
    FLT["FAULT_N"] --> OUTEN
    OUTEN -->|"OUT_EN"| EFUSE["eFuse"]
    DISP -->|"uo_out"| SEG["7-segment"]
```

| File | Module | Job | Interface |
|---|---|---|---|
| `src/tt_um_jianqianggu_avs_sink.v` | top | pins, 1 ms prescaler, button sampling (10 ms), `OUT_EN` and fault latch | Tiny Tapeout pins |
| `src/avs_sink_fsm.v` | `avs_sink_fsm` | sink policy: SPR 5 V contract, EPR entry, EPR_Request, keep-alive, timers (10 ms ticks), Hard Reset decisions | events in; message requests out; contract (mode, step) out |
| `src/fusb302_ctrl.v` | `fusb302_ctrl` | FUSB302B setup, CC orientation, polling, RX FIFO parse (EPR Mode capable bit, EPR_Mode action, chunked EPR caps: keeps the EPR AVS APDO), Chunk Request, TX FIFO packets (Request, EPR_Mode, EPR_Request, EPR_KeepAlive, Sink_Capabilities, Accept, Not_Supported), MessageID | I2C master commands; PD events to the FSM |
| `src/i2c_master.v` | `i2c_master` | one I2C command at a time: START, STOP, WRITE byte, READ byte + ACK/NACK | `go`/`busy` handshake, open-drain pin controls |
| `src/vdisp_1digit.v` | `vdisp_1digit` | contract voltage on one digit | mode, step, fault in; segments out |

Compact encodings used to fit one tile:

- **Voltage** is a 5-bit step index: 0 = 15.0 V, 1 = 15.5 V ... 26 = 28.0 V. The
  EPR_Request voltage field is 600 + 20 x step (25 mV units). After plugging in,
  the chip starts at 15.0 V. Every EPR AVS APDO covers at least 15-28 V (R3.2
  Table 10.15), so the step needs no range check against the APDO.
- **Current** is 5 A if the APDO's PDP is 140 W or more, else 3 A.
- **Capabilities:** only chunk 1 of EPR_Source_Capabilities is parsed (EPR
  objects always start at position 8, which is in chunk 1), and only the first
  EPR AVS APDO is kept (28 bits plus its position) for the EPR_Request copy.
- **Events** from the driver are decodes of the packet just read, not registers.

## State diagrams

### Sink policy (`avs_sink_fsm`)

State numbers are the values of the internal `state` register: 0 UNATTACHED,
1 WAIT_CAPS, 2 EVAL, 3 WAIT_ACCEPT, 4 WAIT_PS_RDY, 5 EPR_READY, 6 WAIT_EPR,
7 HARD_RESET, 8 ONLY_5V. From any state, a detach goes to UNATTACHED, and a
received Hard Reset, a Reject / Wait / Not_Supported or an unacknowledged message
goes to HARD_RESET. `epr` is set in EPR Mode; `epr_skip` is set when EPR did not
work and is cleared only by unplugging.

```mermaid
stateDiagram-v2
    [*] --> UNATTACHED
    UNATTACHED --> WAIT_CAPS: attached, 5 V
    WAIT_CAPS --> EVAL: Source_Capabilities (epr = 0), EPR_Source_Capabilities (epr = 1)
    WAIT_CAPS --> HARD_RESET: 620 ms without caps
    EVAL --> WAIT_ACCEPT: Request 5 V (epr = 0) or EPR_Request at the step (epr = 1)
    EVAL --> HARD_RESET: epr = 1 and no EPR AVS APDO (sets epr_skip)
    WAIT_ACCEPT --> WAIT_PS_RDY: Accept
    WAIT_ACCEPT --> HARD_RESET: no Accept in 30 ms
    WAIT_PS_RDY --> WAIT_EPR: epr = 0 and EPR Mode capable and not epr_skip, send EPR_Mode Enter
    WAIT_PS_RDY --> ONLY_5V: epr = 0, no EPR or epr_skip
    WAIT_PS_RDY --> EPR_READY: epr = 1
    WAIT_PS_RDY --> HARD_RESET: no PS_RDY in 800 ms
    WAIT_EPR --> WAIT_CAPS: Enter Succeeded (epr = 1)
    WAIT_EPR --> ONLY_5V: Enter Failed (sets epr_skip)
    WAIT_EPR --> HARD_RESET: 500 ms, or refused (sets epr_skip)
    EPR_READY --> EVAL: UP, DOWN, new EPR caps
    EPR_READY --> EPR_READY: 300 ms idle, send EPR_KeepAlive
    EPR_READY --> HARD_RESET: SPR caps or EPR_Mode Exit
    ONLY_5V --> EVAL: new caps
    HARD_RESET --> WAIT_CAPS: after 1 s (epr = 0)
```

`OUT_EN` is high only in the EPR AVS contract (`mode` 2). Get_Sink_Cap is
answered from any attached state except `HARD_RESET`, without leaving the
current state.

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
    FIFO --> IDLE: parse packet, raise event, queue a reply
```

- `POLL` reads Interrupta, Interruptb, Status0 and Status1 (0x3E-0x41) in one
  burst. I_TXSENT increments the MessageID, I_RETRYFAIL reports an error to the
  policy, and I_HARDRST / I_HARDSENT reset the counters.
- `TX` writes `SOP1 SOP1 SOP1 SOP2 PACKSYM|len header data JAM_CRC EOP TXOFF TXON`
  into the TX FIFO in one burst.
- `FIFO` reads the token byte, the header, the data objects and the 4 CRC bytes,
  and parses them as they arrive (no packet buffer). Chunk 0 of
  EPR_Source_Capabilities queues a Chunk Request; chunk 1 raises the EPR caps
  event. Replies (Accept for Soft_Reset, Chunk Request, Not_Supported) are queued
  and sent from `IDLE`, one at a time.

## Pins

| Pin | Use |
|---|---|
| `ui[0]` | UP (+0.5 V) |
| `ui[1]` | DOWN (-0.5 V) |
| `uo[6:0]` | display segments a-g |
| `uo[7]` | display decimal point (".5 V") |
| `uio[0..7]` | daughterboard, see the interface table above |

Display: the decimal point means ".5"; the digit is the volts above 15, in hex:

| Display | Voltage |
|---|---|
| `0` / `0.` | 15.0 V / 15.5 V |
| `1` ... `9.` | 16.0 V ... 24.5 V |
| `A` / `A.` | 25.0 V / 25.5 V |
| `b` / `b.` | 26.0 V / 26.5 V |
| `C` / `C.` | 27.0 V / 27.5 V |
| `d` | 28.0 V |
| `-` | 5 V (no EPR contract yet, or EPR refused) |
| blank | no charger |
| `E` | output fault |

## Build results

GF180 (`gf180mcuD`), 1x1 tile, 10 MHz timing constraint (`CLOCK_PERIOD` 100 ns).
Generic synthesis estimate (Yosys, before the flow): about 32.3k µm², against
30.4k µm² for the SPR chip on `main`, which the flow placed at 74 %
utilization. The CI flow numbers for this branch are in its `gds` run.

Other variants on other branches: `main` (SPR AVS 9.0-20.0 V, 3 A, 1x1),
`avs-sink` (SPR AVS before the 1x1 compaction, 1x2) and `avs-sink-bmc` (the whole
USB PD PHY on the chip, no FUSB302B, 1x2).

## Tests

| Test | How to run | What it covers |
|---|---|---|
| cocotb (CI) | `cd test && make -B` | attach on reset (RTL and gate level); SPR 5 V, EPR entry, 2-chunk EPR caps, EPR_Request 15-28 V, keep-alive, eFuse fault (RTL) |
| Local scenario | see [test/README.md](test/README.md) | everything above plus Not_Supported (VDM, EPR_Get_Sink_Cap), Get_Sink_Cap, GoodCRC filtering, replug, failed transmission, charger Hard Reset, Enter Failed (non-EPR cable), a 100 W charger with 36 V fixed (APDO at position 10, 3 A), CC2 orientation |

The testbench (`test/tb.v`) puts a behavioral FUSB302B with a 140 W EPR charger
behind it (`test/fusb302_model.v`) on the chip's I2C pins. The model checks every
packet the chip sends: framing tokens, header revision and roles, MessageID
sequence, that the transmitter is enabled on the right CC, the EPR_Mode and
EPR_Request contents (position, APDO copy, voltage range and step, current
limit), and that the chip never leaves EPR Mode silent for more than 875 ms.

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
