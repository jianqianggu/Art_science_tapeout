# SPDX-FileCopyrightText: © 2024 Tiny Tapeout
# SPDX-License-Identifier: Apache-2.0
#
# Tests for tt_um_jianqianggu_avs_sink (USB PD SPR AVS sink demo).
#
# RTL: tb.v sets CLK_HZ = 10 kHz, so 1 ms = 10 clock cycles and the full
#      negotiation + button walk runs in a few seconds of simulated time.
# GL:  the netlist is built for 10 MHz, so only the short reset check runs.

import os

import cocotb
from cocotb.clock import Clock
from cocotb.triggers import ClockCycles

GL = os.environ.get("GATES") == "yes"
CYCLES_PER_MS = 10_000 if GL else 10

# uo_out[6:0] = segments a..g, uo_out[7] = decimal point (".5")
SEGMENTS = {
    0x3F: "0", 0x06: "1", 0x5B: "2", 0x4F: "3", 0x66: "4",
    0x6D: "5", 0x7D: "6", 0x07: "7", 0x7F: "8", 0x6F: "9",
    0x71: "F", 0x40: "-", 0x00: " ",
}


def display(dut):
    v = int(dut.uo_out.value)
    return SEGMENTS.get(v & 0x7F, "?") + ("." if v & 0x80 else "")


def full_power(dut):
    return (int(dut.uio_out.value) >> 5) & 1


async def wait_ms(dut, ms):
    await ClockCycles(dut.clk, ms * CYCLES_PER_MS)


async def press(dut, bit):
    dut.ui_in.value = 1 << bit
    await wait_ms(dut, 40)
    dut.ui_in.value = 0
    await wait_ms(dut, 40)
    await wait_ms(dut, 80)          # Accept + PS_RDY from the built-in charger


async def start(dut):
    # 10 MHz for the gate-level netlist, 10 kHz for RTL (matches tb.v)
    cocotb.start_soon(Clock(dut.clk, 100, unit="ns" if GL else "us").start())
    dut.ena.value = 1
    dut.ui_in.value = 0
    dut.uio_in.value = 0
    dut.rst_n.value = 0
    await ClockCycles(dut.clk, 10)
    dut.rst_n.value = 1


@cocotb.test()
async def test_reset(dut):
    """After reset the sink sits on the 5 V default contract: display '-'."""
    await start(dut)
    await ClockCycles(dut.clk, 20)
    assert display(dut) == "-", f"display '{display(dut)}'"
    assert int(dut.uio_oe.value) == 0b0011_1111
    assert full_power(dut) == 0


@cocotb.test(skip=GL)
async def test_negotiation_and_buttons(dut):
    """Mismatch unlock to 3 A, then 0.5 V steps between 10.0 and 20.0 V."""
    await start(dut)

    await wait_ms(dut, 20)
    assert display(dut) == "-"

    await wait_ms(dut, 200)          # 10.0 V contract at 2.65 A, CM = 1
    assert display(dut) == "0"
    assert full_power(dut) == 0

    await wait_ms(dut, 400)          # charger re-offers 3 A, sink re-requests
    assert display(dut) == "0"
    assert full_power(dut) == 1

    await press(dut, 0)
    assert display(dut) == "0."      # 10.5 V
    await press(dut, 0)
    assert display(dut) == "1"       # 11.0 V
    for _ in range(7):
        await press(dut, 0)
    assert display(dut) == "4."      # 14.5 V
    for _ in range(12):
        await press(dut, 0)
    assert display(dut) == "F"       # 20.0 V, stays there
    await press(dut, 1)
    assert display(dut) == "9."      # 19.5 V
    for _ in range(25):
        await press(dut, 1)
    assert display(dut) == "0"       # 10.0 V, stays there
    assert full_power(dut) == 1

    # Reset mid-run starts over from 5 V
    dut.rst_n.value = 0
    await wait_ms(dut, 5)
    dut.rst_n.value = 1
    await wait_ms(dut, 20)
    assert display(dut) == "-"
    await wait_ms(dut, 600)
    assert display(dut) == "0"
    assert full_power(dut) == 1
