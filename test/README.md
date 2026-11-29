# Tests

## Files

| File | What it is |
|---|---|
| `tb.v` | Testbench top: the chip, a behavioral FUSB302B on its I2C pins, and a charger policy behind it |
| `fusb302_model.v` | Behavioral FUSB302B: I2C slave at 0x22, registers, read-clear interrupts, RX/TX FIFOs and tokens. Checks every packet the chip sends (framing, header revision and roles, MessageID sequence, TXCC on the active CC) |
| `fake_source.v` | Charger policy: a "40 W dynamic" source that offers AVS 2.65 A / 2.0 A, asks Get_Sink_Cap after a Capability Mismatch, and re-offers 3 A if the sink asks for it |
| `test.py` | cocotb tests run by CI |
| `tb_local.v` | The full scenario as a plain Icarus testbench (no cocotb needed) |

## cocotb (what CI runs)

```sh
make -B
```

- `test_attach` (RTL and gate level): after reset the chip configures the
  FUSB302B, finds CC1, and shows `-` on the 5 V default contract.
- `test_negotiation_and_buttons` (RTL): Capability Mismatch unlock to 3 A with
  the exact Request words, 0.5 V steps up to `F` and back, and an eFuse fault.

RTL runs with `CLK_HZ` = 1 MHz (set in `tb.v`) to keep the test short; the gate
level netlist is built for 10 MHz.

Gate level: harden the project, copy the netlist to `gate_level_netlist.v`, then

```sh
make -B GATES=yes
```

## Full local scenario

```sh
iverilog -g2012 -o sim_local -s tb_local -s tb tb_local.v tb.v fusb302_model.v fake_source.v ../src/*.v
vvp sim_local
```

Besides the cocotb checks it covers Not_Supported for a vendor message, GoodCRC
filtering, Soft_Reset (Accept with MessageID 0), unplug and replug (the chip
sends Hard Reset when the charger stays silent), a transmission that is never
acknowledged, a charger Hard Reset, and the CC2 plug orientation. It ends with
`PASS: all checks passed`.

## Waveforms

```sh
gtkwave tb.fst tb.gtkw
```

or `surfer tb.fst`.
