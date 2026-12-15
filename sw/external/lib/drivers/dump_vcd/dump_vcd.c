// Copyright 2026 Universidad Politecnica de Madrid.
// Solderpad Hardware License, Version 2.1, see LICENSE.md for details.
// SPDX-License-Identifier: Apache-2.0 WITH SHL-2.1

#include "dump_vcd.h"

#include <stdio.h>

#include "gpio.h"

void dump_on(void)
{
    gpio_cfg_t trigger_cfg = {.pin = VCD_TRIGGER_GPIO, .mode = GpioModeOutPushPull};
    gpio_cfg_t new_file_cfg = {.pin = VCD_NEW_FILE_GPIO, .mode = GpioModeOutPushPull};

    if (gpio_config(trigger_cfg) != GpioOk) printf("dump_vcd: GPIO %d config failed\n", VCD_TRIGGER_GPIO);
    if (gpio_config(new_file_cfg) != GpioOk) printf("dump_vcd: GPIO %d config failed\n", VCD_NEW_FILE_GPIO);

    gpio_write(VCD_NEW_FILE_GPIO, true);
    gpio_write(VCD_NEW_FILE_GPIO, false);

    gpio_write(VCD_TRIGGER_GPIO, true);
}

void dump_off(void)
{
    gpio_write(VCD_TRIGGER_GPIO, false);
}
