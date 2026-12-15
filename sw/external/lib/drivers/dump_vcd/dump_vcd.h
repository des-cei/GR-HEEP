// Copyright 2026 Universidad Politecnica de Madrid.
// Solderpad Hardware License, Version 2.1, see LICENSE.md for details.
// SPDX-License-Identifier: Apache-2.0 WITH SHL-2.1
//
// VCD dump markers for the QuestaSim testbench (tb/tb_top.sv).
// While VCD_TRIGGER_GPIO is high the testbench dumps the gr_heep hierarchy; every
// dump_on() first pulses VCD_NEW_FILE_GPIO, so each window goes to a new file
// (dump001.vcd, dump002.vcd, ...). On silicon the same GPIO can trigger a power capture.

#ifndef DUMP_VCD_H_
#define DUMP_VCD_H_

#ifdef __cplusplus
extern "C" {
#endif

#define VCD_TRIGGER_GPIO 6
#define VCD_NEW_FILE_GPIO 7

void dump_on(void);
void dump_off(void);

#ifdef __cplusplus
}  // extern "C"
#endif

#endif  // DUMP_VCD_H_
