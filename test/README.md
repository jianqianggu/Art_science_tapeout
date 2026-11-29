# Tests

## Files

| File | What it is |
|---|---|
| `tb.v` | Testbench top: the chip, and a behavioral FUSB302B with an EPR charger behind it on its I2C pins |
| `fusb302_model.v` | Behavioral FUSB302B: I2C slave at 0x22, registers, read-clear interrupts, RX/TX FIFOs and tokens. Checks every packet the chip sends (framing, header revision and roles, MessageID sequence, TXCC on the active CC). Behind it, a 140 W EPR charger like the Apple 140 W: SPR caps with EPR Mode capable, EPR_Mode Ack / Succeeded (or Failed with `epr_fail`), EPR_Source_Capabilities in 2 chunks, EPR_Request checks (position, APDO copy, 15-28 V in 100 mV steps, PDP / V current limit), EPR_KeepAlive_Ack, and a Hard Reset after 875 ms of silence in EPR Mode |
| `test.py` | cocotb tests run by CI |
| `tb_local.v` | The full scenario as a plain Icarus testbench (no cocotb needed) |

## cocotb (what CI runs)

```sh
make -B
```

- `test_attach` (RTL and gate level): after reset the chip configures the
  FUSB302B, finds CC1, and shows `-` on the 5 V default contract.
- `test_epr_and_buttons` (RTL): SPR 5 V Request with EPR capable, EPR entry,
  the Chunk Request, EPR_Request 15.0 V 5 A with the exact words, keep-alive
  while idle, 0.5 V steps up to `d` (28.0 V) and back, and an eFuse fault.

RTL runs with `CLK_HZ` = 1 MHz (set in `tb.v`) to keep the test short; the gate
level netlist is built for 10 MHz.

Gate level: harden the project, copy the netlist to `gate_level_netlist.v`, then

```sh
make -B GATES=yes
```

## Full local scenario

```sh
iverilog -g2012 -o sim_local -s tb_local -s tb tb_local.v tb.v fusb302_model.v ../src/*.v
vvp sim_local
```

Besides the cocotb checks it covers 2 s of keep-alive, the 15.0 V floor and the
28.0 V ceiling, Not_Supported for a vendor message and for EPR_Get_Sink_Cap,
Get_Sink_Cap, GoodCRC filtering, unplug and replug (the chip sends Hard Reset
when the charger stays silent), a transmission that is never acknowledged, a
charger Hard Reset, Enter Failed (non-EPR cable: the chip stays on 5 V and does
not retry), a 100 W charger that also offers 36 V fixed (EPR AVS APDO at
position 10, 3 A), and the CC2 plug orientation. It takes about 2 minutes and
ends with `PASS: all checks passed`.

## Waveforms

```sh
gtkwave tb.fst tb.gtkw
```

or `surfer tb.fst`.
