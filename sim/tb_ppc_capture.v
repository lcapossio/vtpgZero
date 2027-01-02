//-----------------------------------------------------------------------------
// tb_ppc_capture.v - iverilog capture harness for pixels-per-clock (M1).
//
// Drives vtpgz_core (port-driven, no AXI-Lite) with configuration supplied
// via plusargs, captures exactly one frame of AXI-Stream beats, and writes
// each beat as one hex line to +out=<file>. A companion Python script
// (check_ppc_vs_model.py) compares that against render_frame_beats().
//
// Build-time PIXELS_PER_CLOCK / OUTPUT_MODE / BPC / pattern-enables are
// overridden per run via -P<top>.<param>=<val> (iverilog) so one harness
// covers PPC=1/2/4/8 across the M1 patterns.
//
// SPDX-FileCopyrightText: 2026 Leonardo Capossio - bard0 design - hello@bard0.com
// SPDX-License-Identifier: Apache-2.0
//-----------------------------------------------------------------------------
`timescale 1ns/1ps
`include "vtpgz_defs.vh"

module tb_ppc_capture;
    // Overridable build-time configuration (set via -P on the iverilog cmd line).
    parameter integer PIXELS_PER_CLOCK = 1;
    parameter integer OUTPUT_MODE      = `VTPGZ_MODE_RGB;
    parameter integer YUV_SUBSAMPLE    = `VTPGZ_YUV_444;
    parameter integer RAW_BAYER        = `VTPGZ_RAW_RGGB;
    parameter integer RGB_ORDER        = `VTPGZ_RGB_ORDER_XILINX;
    parameter integer BPC              = 8;
    parameter integer YUV_RANGE        = `VTPGZ_YUV_FULL;
    parameter integer YUV_MATRIX       = `VTPGZ_YUV_BT601;
    parameter integer BAR_LEVEL        = 100;
    // Only M1 patterns are legal at PPC>1, so the non-M1 enables default off.
    // For a PPC=1 regression they can be turned on via -P to re-check the
    // refactored pack stage against the model for every pattern.
    parameter integer EN_SOLID    = 1;
    parameter integer EN_GRID     = 1;
    parameter integer EN_CHECKER  = 1;
    parameter integer EN_BOX      = 1;
    parameter integer EN_COLORBAR = 0;
    parameter integer EN_HGRAD    = 0;
    parameter integer EN_VGRAD    = 0;
    parameter integer EN_RAMP     = 0;
    parameter integer EN_NOISE    = 0;
    parameter integer EN_IMAGE    = 0;
    parameter integer EN_SMPTE    = 0;
    parameter integer IMAGE_W     = 16;
    parameter integer IMAGE_H     = 16;
    parameter integer IMAGE_OUT_W = 16;
    parameter integer IMAGE_OUT_H = 16;
    // Width the image window size is passed to the core at. The core's
    // IMAGE_OUT_W/H have no declared width, so a sized value (16'd8) keeps
    // its own width there; 32 passes them as plain integers.
    parameter integer IMAGE_OUT_BITS = 32;
    localparam [IMAGE_OUT_BITS-1:0] IMAGE_OUT_W_P = IMAGE_OUT_W;
    localparam [IMAGE_OUT_BITS-1:0] IMAGE_OUT_H_P = IMAGE_OUT_H;
    parameter IMAGE_HEX_FILE = "tests/images/mandrill_128x128.mem";
    parameter integer EN_BOX_IMAGE = 0;
    parameter integer BOX_IMAGE_W  = 8;
    parameter integer BOX_IMAGE_H  = 8;
    parameter BOX_IMAGE_HEX_FILE = "tests/images/mandrill_32x32.mem";
    // Runtime Q16 box-image scaler steps (host-computed). 0 = box-image
    // inactive (solid box). Set non-zero to exercise the overlay.
    parameter [31:0] BOX_IMG_X_STEP = 32'h0;
    parameter [31:0] BOX_IMG_Y_STEP = 32'h0;

    localparam integer PIX_TDATA_WIDTH =
        (OUTPUT_MODE == `VTPGZ_MODE_RGB) ? (((3*BPC + 7) / 8) * 8) :
        (OUTPUT_MODE == `VTPGZ_MODE_RAW) ? (((  BPC + 7) / 8) * 8) :
            (YUV_SUBSAMPLE == `VTPGZ_YUV_444 ? (((3*BPC + 7) / 8) * 8)
                                             : (((2*BPC + 7) / 8) * 8));
    localparam integer TDATA_WIDTH = PIXELS_PER_CLOCK * PIX_TDATA_WIDTH;

    reg aclk = 1'b0;
    reg aresetn = 1'b0;
    always #5 aclk = ~aclk;

    // config
    reg  [15:0] cfg_img_width;
    reg  [15:0] cfg_img_height;
    reg  [3:0]  cfg_pattern;
    reg         cfg_enable;
    // SMPTE RP 219 geometry, from plusargs (defaults: the check script's
    // HARNESS_CFG).
    reg  [15:0] cfg_sm_d, cfg_sm_c, cfg_sm_p, cfg_sm_h, cfg_sm_step;
    // Q12.16 gradient steps, from plusargs. The defaults have fraction bits
    // set (64.6 and 128.2 codes), so the per-lane carries at PPC>1 are
    // exercised.
    reg  [27:0] cfg_hg_step, cfg_vg_step;
    // Bar width, checker size and grid spacing, from plusargs, so the wrap
    // counters can be run at sizes near PIXELS_PER_CLOCK.
    reg  [15:0] cfg_bar_w, cfg_chk_sz, cfg_grid_sp;

    wire [TDATA_WIDTH-1:0] m_tdata;
    wire                   m_tvalid;
    wire                   m_tlast;
    wire                   m_tuser;
    reg                    m_tready;

    vtpgz_core #(
        .EN_COLORBAR  (EN_COLORBAR),
        .EN_HGRAD     (EN_HGRAD),
        .EN_VGRAD     (EN_VGRAD),
        .EN_CHECKER   (EN_CHECKER),
        .EN_SOLID     (EN_SOLID),
        .EN_MOVING_BOX(EN_BOX),
        .EN_GRID      (EN_GRID),
        .EN_RAMP      (EN_RAMP),
        .EN_NOISE     (EN_NOISE),
        .EN_IMAGE     (EN_IMAGE),
        .EN_SMPTE     (EN_SMPTE),
        .IMAGE_W      (IMAGE_W),
        .IMAGE_H      (IMAGE_H),
        .IMAGE_OUT_W  (IMAGE_OUT_W_P),
        .IMAGE_OUT_H  (IMAGE_OUT_H_P),
        .IMAGE_HEX_FILE(IMAGE_HEX_FILE),
        .EN_BOX_IMAGE (EN_BOX_IMAGE),
        .BOX_IMAGE_W  (BOX_IMAGE_W),
        .BOX_IMAGE_H  (BOX_IMAGE_H),
        .BOX_IMAGE_HEX_FILE(BOX_IMAGE_HEX_FILE),
        .OUTPUT_MODE  (OUTPUT_MODE),
        .YUV_SUBSAMPLE(YUV_SUBSAMPLE),
        .YUV_RANGE    (YUV_RANGE),
        .YUV_MATRIX   (YUV_MATRIX),
        .BAR_LEVEL    (BAR_LEVEL),
        .RAW_BAYER    (RAW_BAYER),
        .RGB_ORDER    (RGB_ORDER),
        .BPC          (BPC),
        .PIXELS_PER_CLOCK(PIXELS_PER_CLOCK),
        .LINE_GAP_CYCLES(2)
    ) dut (
        .aclk(aclk), .aresetn(aresetn),
        .cfg_enable(cfg_enable),
        .cfg_sw_fsync(1'b0),
        .cfg_ext_sync(1'b0),
        .cfg_interlace(1'b0),
        .cfg_img_width(cfg_img_width),
        .cfg_img_height(cfg_img_height),
        .cfg_pattern(cfg_pattern),
        .cfg_solid_color(24'h3C_A5_10),
        .cfg_box_color(24'h00_FF_00),
        .cfg_box_width(16'd12),
        .cfg_box_height(16'd8),
        .cfg_box_dx(16'd1),
        .cfg_box_dy(16'd1),
        .cfg_grid_spacing(cfg_grid_sp),
        .cfg_grid_color(24'hFF_FF_FF),
        .cfg_checker_size(cfg_chk_sz),
        .cfg_frame_rate_div(32'd50),
        .cfg_bar_width(cfg_bar_w),
        .cfg_hg_step(cfg_hg_step),
        .cfg_vg_step(cfg_vg_step),
        .cfg_box_border_color(24'hFF_00_00),
        .cfg_box_border_width(8'd2),
        .cfg_box_img_x_step(BOX_IMG_X_STEP),
        .cfg_box_img_y_step(BOX_IMG_Y_STEP),
        .cfg_tid(16'h0),
        .cfg_tdest(16'h0),
        .cfg_smpte_side_d(cfg_sm_d),
        .cfg_smpte_bar_c(cfg_sm_c),
        .cfg_smpte_row_h(cfg_sm_h),
        .cfg_smpte_pluge_p(cfg_sm_p),
        .cfg_smpte_ramp_step(cfg_sm_step),
        .sts_busy(),
        .sts_frame_count(),
        .m_axis_tdata(m_tdata),
        .m_axis_tvalid(m_tvalid),
        .m_axis_tready(m_tready),
        .m_axis_tlast(m_tlast),
        .m_axis_tuser(m_tuser),
        .eof              (),
        .fid    (),
        .m_axis_tid(),
        .m_axis_tdest(),
        .frame_sync_in(1'b0),
        .fid_in            (1'b0)
    );

    integer out_fd;
    integer i;
    integer count;
    integer total_beats;
    integer max_cycles;
    integer started;
    integer skip, n_sof;   // frames to let pass before the captured one
    integer width, height, pat;
    integer sm_d, sm_c, sm_p, sm_h, sm_step, hg_step, vg_step;
    integer bar_w, chk_sz, grid_sp;
    integer start;         // clocks from reset release to cfg_enable
    integer n_tuser, n_tlast, bad_flag;
    reg [1023:0] out_path;

    initial begin
        if (!$value$plusargs("width=%d",  width))  width  = 32;
        if (!$value$plusargs("height=%d", height)) height = 12;
        if (!$value$plusargs("pat=%d",    pat))    pat    = `VTPGZ_PAT_SOLID;
        if (!$value$plusargs("out=%s",    out_path)) out_path = "ppc_cap.hex";
        if (!$value$plusargs("sm_d=%d",    sm_d))    sm_d    = 3;
        if (!$value$plusargs("sm_c=%d",    sm_c))    sm_c    = 3;
        if (!$value$plusargs("sm_p=%d",    sm_p))    sm_p    = 1;
        if (!$value$plusargs("sm_h=%d",    sm_h))    sm_h    = 1;
        if (!$value$plusargs("sm_step=%d", sm_step)) sm_step = 18000;
        cfg_sm_d    = sm_d[15:0];
        cfg_sm_c    = sm_c[15:0];
        cfg_sm_p    = sm_p[15:0];
        cfg_sm_h    = sm_h[15:0];
        cfg_sm_step = sm_step[15:0];
        if (!$value$plusargs("hg_step=%d", hg_step)) hg_step = 32'h0409A5B;
        if (!$value$plusargs("vg_step=%d", vg_step)) vg_step = 32'h0803C71;
        cfg_hg_step = hg_step[27:0];
        cfg_vg_step = vg_step[27:0];
        if (!$value$plusargs("bar_w=%d",   bar_w))   bar_w   = 8;
        if (!$value$plusargs("chk_sz=%d",  chk_sz))  chk_sz  = 5;
        if (!$value$plusargs("grid_sp=%d", grid_sp)) grid_sp = 7;
        cfg_bar_w   = bar_w[15:0];
        cfg_chk_sz  = chk_sz[15:0];
        cfg_grid_sp = grid_sp[15:0];
        // +start=N raises cfg_enable N clocks after reset is released (0:
        // already high at the release). The internal sync then starts the
        // first frame a couple of clocks later, so small N checks that
        // everything registered from the configuration has settled by then.
        if (!$value$plusargs("start=%d", start)) start = 5;

        total_beats = (width / PIXELS_PER_CLOCK) * height;
        // +skip=N captures frame N+1 of a free-running stream instead of the
        // first frame after enable (which frame_init starts from reset), so
        // the state a frame leaves behind for the next one is checked too.
        if (!$value$plusargs("skip=%d", skip)) skip = 0;
        max_cycles  = (total_beats * 40 + 10000) * (skip + 1);

        cfg_img_width  = width[15:0];
        cfg_img_height = height[15:0];
        cfg_pattern    = pat[3:0];
        cfg_enable     = (start == 0);
        m_tready       = 1'b1;

        // reset
        aresetn = 1'b0;
        repeat (10) @(posedge aclk);
        aresetn = 1'b1;
        repeat (start) @(posedge aclk);
        cfg_enable = 1'b1;   // internal free-run sync

        out_fd = $fopen(out_path, "w");
        if (out_fd == 0) begin
            $display("ERROR: cannot open %0s", out_path);
            $finish;
        end

        count   = 0;
        started = 0;
        n_sof   = 0;
        i       = 0;
        n_tuser = 0;
        n_tlast = 0;
        bad_flag = 0;
        while (i < max_cycles && count < total_beats) begin
            @(posedge aclk);
            #1;
            if (m_tvalid && m_tready) begin
                if (!started && m_tuser) begin
                    if (n_sof == skip) started = 1;
                    n_sof = n_sof + 1;
                end
                if (started) begin
                    $fdisplay(out_fd, "%0h", m_tdata);
                    // Structural flag checks: tuser only on the first beat of
                    // the frame; tlast only on the last beat of each line
                    // (beat index congruent to beats_per_line-1).
                    if (m_tuser)  n_tuser = n_tuser + 1;
                    if (m_tuser && count != 0) bad_flag = 1;
                    if (m_tlast)  n_tlast = n_tlast + 1;
                    if (m_tlast != ((count % (width / PIXELS_PER_CLOCK))
                                     == (width / PIXELS_PER_CLOCK) - 1))
                        bad_flag = 1;
                    count = count + 1;
                end
            end
            i = i + 1;
        end
        if (n_tuser != 1 || n_tlast != height || bad_flag)
            $display("ERROR: flag check failed tuser=%0d(exp 1) tlast=%0d(exp %0d) bad=%0d",
                     n_tuser, n_tlast, height, bad_flag);
        $fclose(out_fd);
        if (count != total_beats)
            $display("ERROR: captured %0d of %0d beats", count, total_beats);
        else if (n_tuser != 1 || n_tlast != height || bad_flag)
            $display("ERROR: flag check failed");
        else
            $display("OK: pat=%0d %0dx%0d ppc=%0d -> %0d beats",
                     pat, width, height, PIXELS_PER_CLOCK, count);
        $finish;
    end
endmodule
