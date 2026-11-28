# SPDX-FileCopyrightText: © 2024 Tiny Tapeout
# SPDX-License-Identifier: Apache-2.0
#
# Tests for tt_um_jianqianggu_avs_sink (USB PD SPR AVS sink, PD stack on chip).
#
# tb.v puts a USB PD charger model on the CC lines (pd_source_bmc.v: its own
# BMC / 4b5b / CRC-32 implementation) with fake_source.v as its policy.
# RTL: tb.v sets CLK_HZ = 3 MHz, so 1 ms = 3000 cycles.
# GL:  the netlist is built for 10 MHz, so only the short attach check runs.

import os

import cocotb
from cocotb.clock import Clock
from cocotb.triggers import ClockCycles

GL = os.environ.get("GATES") == "yes"
CYCLES_PER_MS = 10_000 if GL else 3_000

# uo_out[6:0] = segments a..g, uo_out[7] = decimal point (".5")
SEGMENTS = {
    0x3F: "0", 0x06: "1", 0x5B: "2", 0x4F: "3", 0x66: "4",
    0x6D: "5", 0x7D: "6", 0x07: "7", 0x7F: "8", 0x6F: "9",
    0x71: "F", 0x40: "-", 0x79: "E", 0x00: " ",
}

# uio_out bits
OUT_EN, FULL_3A, ATTACHED = 3, 4, 5


def display(dut):
    v = int(dut.uo_out.value)
    return SEGMENTS.get(v & 0x7F, "?") + ("." if v & 0x80 else "")


def pin(dut, bit):
    return (int(dut.uio_out.value) >> bit) & 1


async def wait_ms(dut, ms):
    await ClockCycles(dut.clk, ms * CYCLES_PER_MS)


async def press(dut, bit):
    dut.ui_in.value = 1 << bit
    await wait_ms(dut, 40)
    dut.ui_in.value = 0
    await wait_ms(dut, 40)
    await wait_ms(dut, 80)          # Request, GoodCRC, Accept, PS_RDY


async def start(dut):
    # 10 MHz for the gate-level netlist, 3 MHz for RTL (matches tb.v)
    cocotb.start_soon(Clock(dut.clk, 100 if GL else 333, unit="ns").start())
    dut.ena.value = 1
    dut.ui_in.value = 0
    dut.rst_n.value = 0
    await ClockCycles(dut.clk, 10)
    dut.rst_n.value = 1


@cocotb.test()
async def test_attach(dut):
    """VBUS + Rp on CC1 for 20 ms: attached, on the 5 V default contract."""
    await start(dut)
    await wait_ms(dut, 25)
    assert pin(dut, ATTACHED) == 1, "not attached"
    assert display(dut) == "-", f"display '{display(dut)}'"
    assert pin(dut, OUT_EN) == 0
    assert int(dut.uio_oe.value) == 0xFF


@cocotb.test(skip=GL)
async def test_negotiation_and_buttons(dut):
    """BMC negotiation: mismatch unlock to 3 A, then 0.5 V steps and a fault."""
    await start(dut)

    await wait_ms(dut, 200)          # caps at ~150 ms -> 10.0 V at 2.65 A, CM = 1
    assert display(dut) == "0"
    assert pin(dut, FULL_3A) == 0
    assert int(dut.src.last_rdo.value) == 0x54032035

    await wait_ms(dut, 400)          # Get_Sink_Cap, 3 A re-offered, re-request
    assert display(dut) == "0"
    assert pin(dut, FULL_3A) == 1
    assert pin(dut, OUT_EN) == 1
    assert int(dut.src.last_rdo.value) == 0x5003203C

    await press(dut, 0)
    assert display(dut) == "0."      # 10.5 V
    assert int(dut.src.last_rdo.value) == 0x5003483C
    for _ in range(3):
        await press(dut, 0)
    assert display(dut) == "2"       # 12.0 V
    await press(dut, 1)
    assert display(dut) == "1."      # 11.5 V

    # eFuse reports a fault: output off, "E" until unplugged
    dut.fault_n.value = 0
    await wait_ms(dut, 2)
    dut.fault_n.value = 1
    await wait_ms(dut, 2)
    assert display(dut) == "E"
    assert pin(dut, OUT_EN) == 0

    assert int(dut.src.errors.value) == 0
    assert float(dut.src.max_gc_us.value) < 195.0     # GoodCRC within tTransmit
