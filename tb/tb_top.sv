// Copyright 2022 OpenHW Group
// Solderpad Hardware License, Version 2.1, see LICENSE.md for details.
// SPDX-License-Identifier: Apache-2.0 WITH SHL-2.1
//
// GR-HEEP QuestaSim testbench (only used by the modelsim tool; Verilator uses tb_top.cpp).
//
// The firmware is loaded through the JTAG debug module, like on silicon, instead of by
// backdoor: the CPU is power-gated through the power manager, the .srec image is written
// to memory over the System Bus Access of the debug module, the CPU is powered back on and
// BOOT_EXIT_LOOP is set. The end of the program (EXIT_VALID/EXIT_VALUE in soc_ctrl) is also
// polled over JTAG, so the same flow works on post-synthesis/post-layout netlists.
//
// Plusargs:
//   +firmware=<path.srec>  S-record image to load (required unless JTAG_DPI=1)
//   +maxcycles=<n>         abort after n clock cycles
//   +verbose               extra messages
//
// VCD dump: while GPIO 6 is high the full gr_heep hierarchy is dumped to the current VCD
// file; a rising edge on GPIO 7 opens a new file (dump001.vcd, dump002.vcd, ...). Driven from
// software with dump_on()/dump_off() (sw/external/lib/drivers/dump_vcd).

module tb_top #(
    parameter FPU_SS_ZFINX                = 0,
    parameter JTAG_DPI                    = 0,
    parameter USE_EXTERNAL_DEVICE_EXAMPLE = 1,
    parameter CLK_FREQUENCY_KHz           = 100_000
);
  import srec_pkg::*;
  import jtag_pkg::*;

  // ---------------------------------------------------------------------------
  // Clock and reset
  // ---------------------------------------------------------------------------
  // Single external clock. Its frequency must match REFERENCE_CLOCK_Hz of the
  // software target, otherwise the UART baud rate is wrong.
  const realtime CLK_PERIOD = 1ms / CLK_FREQUENCY_KHz;
  const realtime CLK_PHASE_HI = CLK_PERIOD / 2;
  const realtime CLK_PHASE_LO = CLK_PERIOD / 2;
  localparam int RESET_WAIT_CYCLES = 50;

  // Time between polls of soc_ctrl over JTAG while waiting for the end of the program
  const time JTAG_POLL_PERIOD = 50us;

  localparam int EXIT_SUCCESS = 0;
  localparam int EXIT_FAIL = 1;
  localparam int EXIT_ERROR = -1;

  localparam logic [31:0] PM_BASE = core_v_mini_mcu_pkg::POWER_MANAGER_START_ADDRESS;
  localparam logic [31:0] SOC_CTRL_BASE = core_v_mini_mcu_pkg::SOC_CTRL_START_ADDRESS;

  int exit_status = EXIT_ERROR;
  int exit_value_jtag = EXIT_ERROR;
  int exit_valid_jtag = 0;

  logic clk = 1'b1;
  logic rst_n = 1'b0;
  wire clk_w, rst_n_w;

  // Boot selection (0: JTAG, 1: flash). This testbench always boots from JTAG.
  logic boot_sel = 1'b0;
  wire boot_sel_w;

  int unsigned cycle_cnt_q;

  // Testbench result (testharness pins, only used when JTAG_DPI=1)
  wire exit_valid;
  wire [31:0] exit_value;

  // ---------------------------------------------------------------------------
  // JTAG
  // ---------------------------------------------------------------------------
  wire jtag_tck, jtag_trst_n, jtag_tms, jtag_tdi, jtag_tdo;

  logic s_tck = 1'b0;
  logic s_trstn = 1'b0;
  logic s_tms = 1'b0;
  logic s_tdi = 1'b0;
  logic s_tdo;

  int entry_point;
  int rd_cnt;
  int num_stim;
  logic [95:0] stimuli[$];
  logic [255:0][31:0] jtag_data;

  jtag_pkg::debug_mode_if_t debug_mode_if = new;

  // Debug-module memory accesses, to keep the boot sequence readable
  task automatic dm_write(input logic [31:0] addr, input logic [31:0] data);
    debug_mode_if.writeMem(addr, data, s_tck, s_tms, s_trstn, s_tdi, s_tdo);
  endtask

  task automatic dm_read(input logic [31:0] addr, output logic [31:0] data);
    debug_mode_if.readMem(addr, data, s_tck, s_tms, s_trstn, s_tdi, s_tdo);
  endtask

  // Poll bit 0 of addr over JTAG until it equals value. Every 10th read the SBA error
  // flags are cleared: a bus read issued by the debug module can take longer than the
  // next DMI request, which leaves an error in SBCS that would block later reads.
  task automatic dm_poll_bit0(input logic [31:0] addr, input logic value, input string what);
    logic [31:0] data;
    int cnt = 0;
    data = value ? 32'h0 : 32'h1;
    while (data[0] != value) begin
      if (cnt % 10 == 0) debug_mode_if.clear_sbcserrors(s_tck, s_tms, s_trstn, s_tdi, s_tdo);
      dm_read(addr, data);
      cnt++;
      if (data[0] != value) begin
        if ($test$plusargs("verbose")) $display("[TESTBENCH] %t - Waiting for %s", $realtime, what);
        #JTAG_POLL_PERIOD;
      end
    end
  endtask

  // ---------------------------------------------------------------------------
  // JTAG boot
  // ---------------------------------------------------------------------------
  initial begin : load_prog
    automatic string firmware;
    automatic srec_pkg::srec_record_t records[$];

    if (JTAG_DPI != 0) begin
      // JTAG is driven by OpenOCD through the SimJTAG DPI: wait for GDB
      $display("[TESTBENCH]: JTAG_DPI=1, waiting for GDB (OpenOCD on port 4567)");
    end else if (!$value$plusargs("firmware=%s", firmware)) begin
      $display("[TESTBENCH]: No Srecord file specified (+firmware=<path2srec>)");
      $finish;
    end else begin
      $display("[TESTBENCH]: Booting from JTAG with %s", firmware);

      wait (rst_n == 1'b1);
      // The reset is synchronised inside gr_heep: wait a few cycles before using JTAG
      repeat (5) @(posedge clk);

      jtag_pkg::jtag_softreset(s_tck, s_tms, s_trstn, s_tdi);
      jtag_pkg::jtag_get_idcode(s_tck, s_tms, s_trstn, s_tdi, s_tdo);
      #5us;

      // S-records also carry the entry point, so no +ENTRY_POINT is needed
      $display("[TESTBENCH] %t - Loading Srecord from %s", $realtime, firmware);
      srec_read(firmware, records);
      srec_records_to_stimuli(records, stimuli, entry_point);

      $display("[TESTBENCH] %t - Init DMI access", $realtime);
      debug_mode_if.init_dmi_access(s_tck, s_tms, s_trstn, s_tdi);
      debug_mode_if.set_dmactive(1'b1, s_tck, s_tms, s_trstn, s_tdi, s_tdo);

      // Power the CPU off so it does not run while memory is written
      $display("[TESTBENCH] %t - Switching off the CPU", $realtime);
      dm_write(PM_BASE + power_manager_reg_pkg::POWER_MANAGER_CPU_ISO_OFF_COUNTER_OFFSET, 32'd2);
      dm_write(PM_BASE + power_manager_reg_pkg::POWER_MANAGER_CPU_RESET_ASSERT_COUNTER_OFFSET,
               32'd4);
      dm_write(PM_BASE + power_manager_reg_pkg::POWER_MANAGER_CPU_SWITCH_OFF_COUNTER_OFFSET, 32'd8);
      dm_write(PM_BASE + power_manager_reg_pkg::POWER_MANAGER_MASTER_CPU_FORCE_ISO_OFF_OFFSET,
               32'd1);
      dm_write(PM_BASE + power_manager_reg_pkg::POWER_MANAGER_MASTER_CPU_FORCE_RESET_ASSERT_OFFSET,
               32'd1);
      dm_write(PM_BASE + power_manager_reg_pkg::POWER_MANAGER_MASTER_CPU_FORCE_SWITCH_OFF_OFFSET,
               32'd1);

      dm_poll_bit0(PM_BASE + power_manager_reg_pkg::POWER_MANAGER_POWER_GATE_CORE_ACK_OFFSET, 1'b0,
                   "CPU power-off ACK");

      $display("[TESTBENCH] %t - CPU is off", $realtime);
      dm_write(PM_BASE + power_manager_reg_pkg::POWER_MANAGER_MASTER_CPU_FORCE_ISO_OFF_OFFSET,
               32'd0);
      dm_write(PM_BASE + power_manager_reg_pkg::POWER_MANAGER_MASTER_CPU_FORCE_RESET_ASSERT_OFFSET,
               32'd0);
      dm_write(PM_BASE + power_manager_reg_pkg::POWER_MANAGER_MASTER_CPU_FORCE_SWITCH_OFF_OFFSET,
               32'd0);

      $display("[TESTBENCH] %t - Loading memory via JTAG", $realtime);
      debug_mode_if.load_memory(num_stim, stimuli, s_tck, s_tms, s_trstn, s_tdi, s_tdo);

      // load_memory leaves the TAP in a different state: re-init DMI and SBA reads
      debug_mode_if.init_dmi_access(s_tck, s_tms, s_trstn, s_tdi);
      debug_mode_if.set_sbreadonaddr(1'b1, s_tck, s_tms, s_trstn, s_tdi, s_tdo);

      // Power the CPU back on. The counters are long because JTAG is slow.
      $display("[TESTBENCH] %t - Switching on the CPU", $realtime);
      dm_write(PM_BASE + power_manager_reg_pkg::POWER_MANAGER_CPU_SWITCH_ON_COUNTER_OFFSET,
               32'd3000);
      dm_write(PM_BASE + power_manager_reg_pkg::POWER_MANAGER_CPU_RESET_DEASSERT_COUNTER_OFFSET,
               32'd3040);
      dm_write(PM_BASE + power_manager_reg_pkg::POWER_MANAGER_CPU_ISO_ON_COUNTER_OFFSET, 32'd3048);
      dm_write(PM_BASE + power_manager_reg_pkg::POWER_MANAGER_MASTER_CPU_FORCE_SWITCH_ON_OFFSET,
               32'd1);
      dm_write(
          PM_BASE + power_manager_reg_pkg::POWER_MANAGER_MASTER_CPU_FORCE_RESET_DEASSERT_OFFSET,
          32'd1);
      dm_write(PM_BASE + power_manager_reg_pkg::POWER_MANAGER_MASTER_CPU_FORCE_ISO_ON_OFFSET, 32'd1);
      dm_write(PM_BASE + power_manager_reg_pkg::POWER_MANAGER_CPU_COUNTERS_STOP_OFFSET, 32'h3F);

      $display("[TESTBENCH] %t - CPU is on", $realtime);
      dm_write(PM_BASE + power_manager_reg_pkg::POWER_MANAGER_MASTER_CPU_FORCE_ISO_ON_OFFSET, 32'd0);
      dm_write(
          PM_BASE + power_manager_reg_pkg::POWER_MANAGER_MASTER_CPU_FORCE_RESET_DEASSERT_OFFSET,
          32'd0);
      dm_write(PM_BASE + power_manager_reg_pkg::POWER_MANAGER_MASTER_CPU_FORCE_SWITCH_ON_OFFSET,
               32'd0);

      // Release the boot ROM loop: the CPU jumps to the loaded program
      $display("[TESTBENCH] %t - Setting BOOT_EXIT_LOOP", $realtime);
      dm_write(SOC_CTRL_BASE + soc_ctrl_reg_pkg::SOC_CTRL_BOOT_EXIT_LOOP_OFFSET, 32'd1);

      #500us;

      $display("[TESTBENCH] %t - Waiting for end of computation", $realtime);
      dm_poll_bit0(SOC_CTRL_BASE + soc_ctrl_reg_pkg::SOC_CTRL_EXIT_VALID_OFFSET, 1'b1,
                   "EXIT_VALID");
      dm_read(SOC_CTRL_BASE + soc_ctrl_reg_pkg::SOC_CTRL_EXIT_VALUE_OFFSET, jtag_data[0]);

      exit_value_jtag = jtag_data[0][31:0];
      exit_valid_jtag = 1;
    end
  end : load_prog

  // ---------------------------------------------------------------------------
  // VCD dump controlled by GPIO 6 (dump on/off) and GPIO 7 (new file)
  // ---------------------------------------------------------------------------
  wire vcd_trigger = testharness_i.gr_heep_i.gpio_6_io;
  wire vcd_newfile = testharness_i.gr_heep_i.gpio_7_io;
  wire vcd_rst_n = testharness_i.gr_heep_i.rstgen_i.rst_no;

  int vcd_file_idx = 0;
  int vcd_opened_idx = -1;
  // QuestaSim's $fdump* tasks reject `string` variables: the file name must be a packed
  // reg. Fixed width ("dumpNNN.vcd", 11 chars) so it has no leading NUL bytes.
  localparam int VCD_NAME_LEN = 11;
  reg [VCD_NAME_LEN*8-1:0] vcd_filename = "dump000.vcd";
  logic vcd_newfile_q = 1'b0;
  logic vcd_dumping = 1'b0;
  int dump_time_file;

  initial dump_time_file = $fopen("dump_time.log", "w");

  always @(posedge clk or negedge vcd_rst_n) begin : vcd_dump
    if (vcd_rst_n !== 1'b1) begin
      vcd_newfile_q <= 1'b0;
    end else begin
      vcd_newfile_q <= vcd_newfile;
      if (!vcd_dumping) begin
        if (vcd_newfile === 1'b1 && vcd_newfile_q !== 1'b1) begin
          vcd_file_idx++;
          $sformat(vcd_filename, "dump%03d.vcd", vcd_file_idx % 1000);
          $display("[TESTBENCH] %t - New VCD dump file: %s", $realtime, vcd_filename);
        end else if (vcd_trigger === 1'b1) begin
          vcd_dumping = 1'b1;
          $fdisplay(dump_time_file, "%t VCD dump on file %s.", $realtime, vcd_filename);
          // $fdumpvars may only be called once per file; later windows resume it
          if (vcd_opened_idx != vcd_file_idx) begin
            vcd_opened_idx = vcd_file_idx;
            $fdumpfile(vcd_filename);
            $fdumpvars(0, tb_top.testharness_i.gr_heep_i, vcd_filename);
          end else begin
            $fdumpon(vcd_filename);
          end
        end
      end else if (vcd_trigger !== 1'b1) begin
        vcd_dumping = 1'b0;
        $fdumpoff(vcd_filename);
        $fdisplay(dump_time_file, "%t VCD dump off.", $realtime);
      end
    end
  end : vcd_dump

  // ---------------------------------------------------------------------------
  // Clock, reset and end of simulation
  // ---------------------------------------------------------------------------
  initial begin : clock_gen
    forever begin
      #CLK_PHASE_HI clk = 1'b0;
      #CLK_PHASE_LO clk = 1'b1;
    end
  end : clock_gen

  initial begin : reset_gen
    rst_n = 1'b0;
    repeat (RESET_WAIT_CYCLES) @(posedge clk);
    rst_n = 1'b1;
    if ($test$plusargs("verbose")) $display("[TESTBENCH] %t - Reset deasserted", $realtime);
  end : reset_gen

  initial begin : timing_format
    $timeformat(-9, 0, "ns", 9);
  end : timing_format

  // Abort after +maxcycles=<n> cycles
  always_ff @(posedge clk, negedge rst_n) begin
    automatic int maxcycles;
    if ($value$plusargs("maxcycles=%d", maxcycles)) begin
      if (~rst_n) begin
        cycle_cnt_q <= 0;
      end else begin
        cycle_cnt_q <= cycle_cnt_q + 1;
        if (cycle_cnt_q >= maxcycles) begin
          $fatal(2, "Simulation aborted due to maximum cycle limit");
        end
      end
    end
  end

  // With JTAG_DPI=0 the result comes from the JTAG polling; with JTAG_DPI=1
  // (GDB in control) from the testharness exit pins.
  always_ff @(posedge clk) begin
    if ((JTAG_DPI == 0 && exit_valid_jtag) || (JTAG_DPI != 0 && exit_valid === 1'b1)) begin
      automatic int value = (JTAG_DPI == 0) ? exit_value_jtag : int'(exit_value);
      if (value == 0) begin
        exit_status = EXIT_SUCCESS;
        $display("EXIT SUCCESS");
      end else begin
        exit_status = EXIT_FAIL;
        $display("EXIT FAILURE: %0d", value);
      end
      $finish;
    end
  end

  // ---------------------------------------------------------------------------
  // DUT
  // ---------------------------------------------------------------------------
  assign clk_w       = clk;
  assign rst_n_w     = rst_n;
  assign boot_sel_w  = boot_sel;
  assign jtag_tck    = s_tck;
  assign jtag_trst_n = s_trstn;
  assign jtag_tms    = s_tms;
  assign jtag_tdi    = s_tdi;
  assign s_tdo       = jtag_tdo;

  testharness #(
      .JTAG_DPI                   (JTAG_DPI),
      .USE_EXTERNAL_DEVICE_EXAMPLE(USE_EXTERNAL_DEVICE_EXAMPLE),
      .CLK_FREQUENCY              (CLK_FREQUENCY_KHz)
  ) testharness_i (
      .clk_i        (clk_w),
      .rst_ni       (rst_n_w),
      .boot_select_i(boot_sel_w),
      .exit_valid_o (exit_valid),
      .exit_value_o (exit_value),
      .jtag_tck_i   (jtag_tck),
      .jtag_trst_ni (jtag_trst_n),
      .jtag_tms_i   (jtag_tms),
      .jtag_tdi_i   (jtag_tdi),
      .jtag_tdo_o   (jtag_tdo)
  );

endmodule  // tb_top
