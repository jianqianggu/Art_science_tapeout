# SPDX-FileCopyrightText: © 2024 Tiny Tapeout
# SPDX-License-Identifier: Apache-2.0
#
# Tests for tt_um_jianqianggu_avs_sink (USB PD SPR AVS sink with FUSB302B).
#
# tb.v puts a behavioral FUSB302B (fusb302_model.v) on the chip's I2C pins and
# a charger policy (fake_source.v) behind it.
# RTL: tb.v sets CLK_HZ = 1 MHz, so 1 ms = 1000 cycles.
# GL:  the netlist is built for 10 MHz, so only the short attach check runs.

import os

import cocotb
from cocotb.clock import Clock
from cocotb.triggers import ClockCycles

GL = os.environ.get("GATES") == "yes"
CYCLES_PER_MS = 10_000 if GL else 1_000

# uo_out[6:0] = segments a..g, uo_out[7] = decimal point (".5")
SEGMENTS = {
    0x3F: "0", 0x06: "1", 0x5B: "2", 0x4F: "3", 0x66: "4",
    0x6D: "5", 0x7D: "6", 0x07: "7", 0x7F: "8", 0x6F: "9", 0x67: "q",
    0x71: "F", 0x40: "-", 0x79: "E", 0x00: " ",
}

# uio_out bits
OUT_EN, FULL_3A, ATTACHED = 4, 5, 6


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
    await wait_ms(dut, 80)          # Request, Accept, PS_RDY


async def start(dut):
    # 10 MHz for the gate-level netlist, 1 MHz for RTL (matches tb.v)
    cocotb.start_soon(Clock(dut.clk, 100 if GL else 1000, unit="ns").start())
    dut.ena.value = 1
    dut.ui_in.value = 0
    dut.rst_n.value = 0
    await ClockCycles(dut.clk, 10)
    dut.rst_n.value = 1


@cocotb.test()
async def test_attach(dut):
    """After reset the chip configures the FUSB302B, finds CC1 and sits on 5 V."""
    await start(dut)
    await wait_ms(dut, 10)
    assert pin(dut, ATTACHED) == 1, "not attached"
    assert display(dut) == "-", f"display '{display(dut)}'"
    assert pin(dut, OUT_EN) == 0
    assert int(dut.uio_oe.value) & 0xFC == 0xF0   # SCL/SDA are open drain


@cocotb.test(skip=GL)
async def test_negotiation_and_buttons(dut):
    """Mismatch unlock to 3 A through the FUSB302B, then 0.5 V steps."""
    await start(dut)

    await wait_ms(dut, 200)          # caps at ~150 ms -> 9.0 V at 2.0 A, CM = 1
    assert display(dut) == "q"       # 9.0 V
    assert pin(dut, FULL_3A) == 0
    assert int(dut.phy.last_rdo.value) == 0x5402D028

    await wait_ms(dut, 400)          # Get_Sink_Cap, 3 A re-offered, re-request
    assert display(dut) == "q"
    assert pin(dut, FULL_3A) == 1
    assert pin(dut, OUT_EN) == 1
    assert int(dut.phy.last_rdo.value) == 0x5002D03C

    await press(dut, 0)
    assert display(dut) == "q."      # 9.5 V
    assert int(dut.phy.last_rdo.value) == 0x5002F83C
    await press(dut, 0)
    assert display(dut) == "0"       # 10.0 V
    for _ in range(21):
        await press(dut, 0)
    assert display(dut) == "F"       # 20.0 V, stays there
    await press(dut, 1)
    assert display(dut) == "9."      # 19.5 V

    # eFuse reports a fault: output off, "E" until unplugged
    dut.fault_n.value = 0
    await wait_ms(dut, 2)
    dut.fault_n.value = 1
    await wait_ms(dut, 2)
    assert display(dut) == "E"
    assert pin(dut, OUT_EN) == 0

    assert int(dut.phy.errors.value) == 0
