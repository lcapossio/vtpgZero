//-----------------------------------------------------------------------------
// vtpgz_core.v - vtpgZero Video Test Pattern Generator (core, port-driven)
//
// Verilog-2001. This is the substance of the design. Configuration is
// provided directly via the cfg_* input ports -- there is no AXI-Lite
// slave here. For an AXI-Lite-controlled build, instantiate
// vtpgz_axilite_top, which wraps this core with the vtpgz_axil_regs
// register file. For a fully static build, tie the cfg_* ports to
// constants and tie cfg_enable high.
//
// Contains:
//   - Timing engine (x/y counters with frame_sync support)
//   - All pattern generators (combinational, muxed by cfg_pattern)
//   - Inline pack stage (bit-shrink/grow + Xilinx PG044 reorder, no DSPs)
//   - AXI4-Stream master output stage with backpressure
//
// SPDX-FileCopyrightText: 2026 Leonardo Capossio - bard0 design - hello@bard0.com
// SPDX-License-Identifier: Apache-2.0
//-----------------------------------------------------------------------------
`include "vtpgz_defs.vh"

module vtpgz_core #(
    // ----- per-pattern build-time enables (1 = include, 0 = strip) -----
    parameter EN_COLORBAR   = 1,
    parameter EN_HGRAD      = 1,
    parameter EN_VGRAD      = 1,
    parameter EN_CHECKER    = 1,
    parameter EN_SOLID      = 1,
    parameter EN_MOVING_BOX = 1,
    parameter EN_GRID       = 1,
    parameter EN_RAMP       = 1,
    parameter EN_NOISE      = 1,
    parameter EN_IMAGE      = 0,
    // SMPTE RP 219 HD colour bars (pattern 5). Off by default: stripping it
    // also strips its geometry registers in vtpgz_axil_regs.
    parameter EN_SMPTE      = 0,
    // ---- IMAGE pattern (only used when EN_IMAGE=1) ----
    // IMAGE_W / IMAGE_H: source image dimensions in the BRAM. Both MUST be
    //                   powers of two so the BRAM index is a bit slice.
    //                   Stored as 24-bit packed RGB888 and 8->12 upsampled
    //                   at read time by MSB replication.
    // IMAGE_OUT_W / IMAGE_OUT_H: rendered window dimensions in the active
    //                   region. Any integer >= 1. When equal to IMAGE_W /
    //                   IMAGE_H the image is drawn 1:1 (no scaling);
    //                   otherwise a Bresenham fixed-point accumulator
    //                   nearest-neighbour-scales between source and output
    //                   per axis. Aspect is NOT preserved unless the
    //                   user-chosen ratio matches IMAGE_W:IMAGE_H. The
    //                   window is centred in the active region with black
    //                   padding outside.
    parameter IMAGE_W       = 128,
    parameter IMAGE_H       = 128,
    parameter IMAGE_OUT_W   = IMAGE_W,
    parameter IMAGE_OUT_H   = IMAGE_H,
    parameter IMAGE_HEX_FILE = "tests/images/mandrill_128x128.mem",
    // ---- BOX-image overlay (only used when EN_BOX_IMAGE=1 and
    // ----   EN_MOVING_BOX=1). Same Q16 nearest-neighbour scaler as the
    // ----   IMAGE pattern, but the source rectangle is the bouncing box
    // ----   instead of the whole active region. Step values come from
    // ----   cfg_box_img_{x,y}_step which the host computes whenever
    // ----   cfg_box_{width,height} changes.
    parameter EN_BOX_IMAGE     = 0,
    parameter BOX_IMAGE_W      = 32,
    parameter BOX_IMAGE_H      = 32,
    parameter BOX_IMAGE_HEX_FILE = "tests/images/mandrill_32x32.mem",
    // ----- output mode -----
    // OUTPUT_MODE = 0  RGB only, no DSPs
    //               1  RAW (single-component, see RAW_BAYER), no DSPs
    //               2  YUV (see YUV_SUBSAMPLE / YUV_RANGE / YUV_MATRIX)
    // No mode uses DSPs: patterns are generated directly in the build's
    // colour space, so there is no run-time colour-conversion multiplier.
    parameter OUTPUT_MODE   = `VTPGZ_MODE_RGB,
    // ----- YUV sub-mode (only meaningful when OUTPUT_MODE=2) -----
    // 0 = 4:4:4 (3 components per pixel)
    // 1 = 4:2:2 ({Y,C} pairs, C alternates Cb/Cr by x[0])
    parameter YUV_SUBSAMPLE = `VTPGZ_YUV_444,
    // ----- YUV quantisation range (only meaningful when OUTPUT_MODE=2) -----
    // 0 = FULL    codes 0..full scale. Default; historical behaviour.
    // 1 = LIMITED Y 64..940, C 64..960 at 10 bits (16..235 / 16..240 at 8).
    // HDMI, SDI and most video IP carry YCbCr as limited range, so a FULL
    // stream is clipped at both ends by a conforming sink. LIMITED affects
    // the colour-bar palette and compresses the runtime-valued grey patterns;
    // it deliberately does NOT rescale the colour registers (SOLID_COLOR,
    // BOX_COLOR, GRID_COLOR), which stay raw code values the host owns.
    parameter YUV_RANGE     = `VTPGZ_YUV_FULL,
    // ----- YUV matrix (only meaningful when OUTPUT_MODE=2) -----
    // 0 = BT.601 default, correct for SD.
    // 1 = BT.709 correct for HD and UHD, which HDMI and SDI assume there.
    // Selects the colour-bar palette only -- no run-time conversion.
    parameter YUV_MATRIX    = `VTPGZ_YUV_BT601,
    // ----- colour-bar level, percent (every output mode) -----
    // 100 (default) 100% bars, as always.
    // 75            75% bars (RGB 0.75 of full scale; in YUV the bars of
    //               SMPTE RP 219 / EG 1), the level most broadcast gear
    //               expects so the bars stay inside the legal gamut.
    // Selects the colour-bar palette only.
    parameter BAR_LEVEL     = 100,
    // ----- RAW sub-mode (only meaningful when OUTPUT_MODE=1) -----
    // 0 = plain (monochrome, take G channel)
    // 1 = RGGB Bayer
    parameter RAW_BAYER     = `VTPGZ_RAW_RGGB,
    // ----- RGB component order -----
    // 0 = Xilinx PG044: { pad, B, G, R }    (R in LSBs) -- default
    // 1 = legacy       : { R, G, B, pad }   (R in MSBs)
    parameter RGB_ORDER     = `VTPGZ_RGB_ORDER_XILINX,
    // ----- bits per component -----
    // Allowed values: 8, 10, 12, 14, 16. Internal pattern precision is
    // 12-bit; for BPC<=12 the pack stage truncates LSBs, for BPC>12 it
    // zero-extends LSBs (the upper 12 bits carry the pattern data).
    parameter BPC           = 8,
    // ----- pixels emitted per AXI-Stream beat (build-time) -----
    // 1 (default)  classic one-pixel-per-beat, netlist identical to prior
    //              releases.
    // 2 / 4 / 8    pack that many horizontally-adjacent pixels into one wider
    //              beat, lane 0 (leftmost pixel) in the tdata LSBs. cfg_img_width
    //              is clamped down to a multiple of PIXELS_PER_CLOCK.
    //
    // Every pattern and overlay is supported at every PIXELS_PER_CLOCK.
    parameter integer PIXELS_PER_CLOCK = 1,
    // ----- AXI4-Stream video line pacing -----
    // Insert this many TVALID-low cycles after each non-final TLAST before
    // emitting the next line. Values below 1 are clamped to the mandatory
    // one-cycle minimum gap.
    parameter integer LINE_GAP_CYCLES = 1,
    // ----- optional AXI4-Stream routing sidebands (m_axis_tid / m_axis_tdest).
    // Width 0 (default) strips the sideband: the port is tied to a 1-bit zero
    // and no logic is generated, so the netlist is unchanged from builds
    // without the feature. Set to the number of ID/DEST bits you need; the
    // value is driven from cfg_tid / cfg_tdest (a runtime register on the
    // AXI-Lite wrapper), held constant across every beat. -----
    parameter integer TID_WIDTH   = 0,
    parameter integer TDEST_WIDTH = 0,
    // ----- interlaced-video support (AMD/Xilinx AXI4-Stream video
    // convention, see v_tpg PG103 / UG934). 0 (default) strips every field
    // register and ties fid / sts_field_id to zero, so no interlace state
    // logic is generated (the ports stay, as constants). At 1, cfg_interlace
    // selects interlaced operation at runtime. -----
    parameter integer EN_INTERLACE = 0,
    // ----- derived per-PIXEL tdata width: the smallest multiple-of-8 that
    // holds the active components for the chosen mode/bpc (do NOT override) --
    parameter PIX_TDATA_WIDTH =
        (OUTPUT_MODE == `VTPGZ_MODE_RGB) ? (((3*BPC + 7) / 8) * 8) :
        (OUTPUT_MODE == `VTPGZ_MODE_RAW) ? (((  BPC + 7) / 8) * 8) :
        /* MODE_YUV */
            (YUV_SUBSAMPLE == `VTPGZ_YUV_444 ? (((3*BPC + 7) / 8) * 8)
                                              : (((2*BPC + 7) / 8) * 8)),
    // ----- derived AXI-Stream beat width = PIXELS_PER_CLOCK per-pixel slots
    // (do NOT override) -----
    parameter C_AXIS_TDATA_WIDTH = PIXELS_PER_CLOCK * PIX_TDATA_WIDTH
)(
    input  wire                          aclk,
    input  wire                          aresetn,

    // ----- direct configuration ports (drive these from your own logic;
    // for an AXI-Lite-controlled build instantiate vtpgz_axilite_top
    // instead) -----
    input  wire        cfg_enable,
    input  wire        cfg_sw_fsync,
    input  wire        cfg_ext_sync,
    // Interlaced-video enable (only used when EN_INTERLACE=1). coverage_off:
    // a stripped build never reads it, so it never toggles.
    /*verilator coverage_off*/ input wire cfg_interlace, /*verilator coverage_on*/
    input  wire [15:0] cfg_img_width,
    input  wire [15:0] cfg_img_height,
    input  wire [3:0]  cfg_pattern,
    input  wire [23:0] cfg_solid_color,
    input  wire [23:0] cfg_box_color,
    input  wire [15:0] cfg_box_width,
    input  wire [15:0] cfg_box_height,
    input  wire [15:0] cfg_box_dx,
    input  wire [15:0] cfg_box_dy,
    input  wire [15:0] cfg_grid_spacing,
    input  wire [23:0] cfg_grid_color,
    input  wire [15:0] cfg_checker_size,
    input  wire [31:0] cfg_frame_rate_div,
    input  wire [15:0] cfg_bar_width,
    input  wire [27:0] cfg_hg_step,   // Q12.16 codes per pixel
    input  wire [27:0] cfg_vg_step,   // Q12.16 codes per line
    input  wire [23:0] cfg_box_border_color,
    input  wire [7:0]  cfg_box_border_width,
    input  wire [31:0] cfg_box_img_x_step,
    input  wire [31:0] cfg_box_img_y_step,
    // Stream-routing sideband values (used only when TID_WIDTH/TDEST_WIDTH>0).
    input  wire [15:0] cfg_tid,
    input  wire [15:0] cfg_tdest,
    // SMPTE RP 219 geometry (used only when EN_SMPTE=1; see g_smpte and the
    // SMPTE_* registers in vtpgz_defs.vh). coverage_off: a stripped build
    // never reads them, and the AXI-Lite wrapper ties them to 0 there.
    /*verilator coverage_off*/
    input  wire [15:0] cfg_smpte_side_d,
    input  wire [15:0] cfg_smpte_bar_c,
    input  wire [15:0] cfg_smpte_row_h,
    input  wire [15:0] cfg_smpte_pluge_p,
    input  wire [15:0] cfg_smpte_ramp_step,
    /*verilator coverage_on*/

    // ----- status outputs -----
    output reg         sts_busy,
    output reg  [7:0]  sts_frame_count,
    // Field ID of the field the timing engine is currently producing
    // (source side, ahead of fid by the output pipeline depth).
    /*verilator coverage_off*/ output wire sts_field_id, /*verilator coverage_on*/

    // AXI4-Stream master (video out)
    /*verilator coverage_off*/ output wire [C_AXIS_TDATA_WIDTH-1:0] m_axis_tdata, /*verilator coverage_on*/
    output wire                          m_axis_tvalid,
    input  wire                          m_axis_tready,
    output wire                          m_axis_tlast,   // end of line
    output wire                          m_axis_tuser,   // SOF (first pixel of frame)
    // End of frame (end of FIELD when interlaced): asserted on the SAME beat
    // as the final m_axis_tlast of the frame. Not an AXI4-Stream signal --
    // AXIS video (UG934) leaves EOF implicit -- but the core already computes
    // it to suppress the inter-line gap after the last line, and a parallel
    // video sink needs it to close FVAL. Named `eof` rather than `m_axis_eof`
    // so Vivado does not fold it into an inferred AXIS interface.
    output wire                          eof,
    // Optional routing sidebands (see TID_WIDTH/TDEST_WIDTH). At width 0 the
    // port is a 1-bit constant zero. Inline width expr because Verilog-2001
    // localparams are not visible in the ANSI port list. coverage_off: the
    // default (stripped) build ties these to a constant, so they never toggle.
    /*verilator coverage_off*/
    output wire [((TID_WIDTH   > 0) ? TID_WIDTH   : 1)-1:0] m_axis_tid,
    output wire [((TDEST_WIDTH > 0) ? TDEST_WIDTH : 1)-1:0] m_axis_tdest,
    /*verilator coverage_on*/
    // Interlaced field ID sideband: 0 = even (top) field, 1 = odd (bottom)
    // field, sampled coincident with SOF (m_axis_tuser) and held stable for
    // every beat of the field. Constant 0 when EN_INTERLACE=0 or while
    // cfg_interlace is low -- the progressive case, as UG934 requires.
    /*verilator coverage_off*/ output wire fid, /*verilator coverage_on*/

    // External frame sync
    input  wire                          frame_sync_in,
    // Field ID of the externally-synced source, sampled on the frame_sync_in
    // edge that starts each field (only used when EN_INTERLACE=1 and both
    // cfg_interlace and cfg_ext_sync are set). Mirrors v_tpg's fid_in.
    /*verilator coverage_off*/ input wire fid_in /*verilator coverage_on*/
);

    // Clamp to >=1 so a stripped sideband is a 1-bit tie-off (Verilog-2001
    // has no zero-width nets).
    localparam integer TID_W   = (TID_WIDTH   > 0) ? TID_WIDTH   : 1;
    localparam integer TDEST_W = (TDEST_WIDTH > 0) ? TDEST_WIDTH : 1;

    // ---------------- pixels-per-clock shorthands ----------------
    localparam integer NPPC = PIXELS_PER_CLOCK;

    // ---------------- black, for this build ----------------
    // What "black" means depends on the build, and it is not always zero:
    //   RGB / RAW          {0, 0, 0}
    //   YUV, full range    {Y=0,     Cb=0x800, Cr=0x800}
    //   YUV, limited range {Y=0x100, Cb=0x800, Cr=0x800}  (64/512/512 @10b)
    // In YUV the all-zero triple is saturated GREEN, so every place that
    // emits a constant black (unused pattern codes, stripped-pattern stubs,
    // the grid background) must use these rather than 12'h000.
    localparam YUV_LIMITED_BUILD =
        (OUTPUT_MODE == `VTPGZ_MODE_YUV) && (YUV_RANGE == `VTPGZ_YUV_LIMITED);
    localparam [11:0] Y_BLACK_LIM = YUV_LIMITED_BUILD ? 12'h100 : 12'h000;
    localparam [11:0] BLACK_C0    = Y_BLACK_LIM;
    localparam [11:0] BLACK_C12   = (OUTPUT_MODE == `VTPGZ_MODE_YUV) ? 12'h800 : 12'h000;

    // ---------------- image bytes -> 12 bits ----------------
    // IMAGE and BOX_IMAGE memories hold 8-bit components. In RGB/RAW they
    // are intensities, widened by bit replication so 0xFF stays full scale.
    // In YUV they are already YCbCr CODES, converted at build time by
    // scripts/image_to_hex.py --yuv for this build's matrix and range, and
    // codes widen by a plain shift: 8-bit 128 is 10-bit 512 (0x800 here),
    // where replication would give 514. No limiter is applied -- the
    // converter already produced codes in the build's range.
    function [11:0] img_expand;
        input [7:0] v;
        img_expand = (OUTPUT_MODE == `VTPGZ_MODE_YUV) ? {v, 4'h0} : {v, v[7:4]};
    endfunction

    // ---------------- colour-bar palette selectors ----------------
    // One palette per build, chosen at elaboration (see the generated table
    // above bar_palette). PAL_BITS is the build's BPC capped at 12: each
    // palette holds the exact PAL_BITS-bit code, left-aligned in 12 bits, so
    // the pack stage's truncation lands on it (an 8-bit limited code is not
    // the 10-bit one truncated). BPC 14/16 zero-extend the 12-bit code.
    localparam PAL_YUV   = (OUTPUT_MODE == `VTPGZ_MODE_YUV);
    localparam PAL_709   = (YUV_MATRIX  == `VTPGZ_YUV_BT709);
    localparam PAL_LIM   = (YUV_RANGE   == `VTPGZ_YUV_LIMITED);
    localparam integer PAL_LEVEL = BAR_LEVEL;
    localparam integer PAL_BITS  = (BPC <= 8) ? 8 : (BPC <= 10) ? 10 : 12;

    // ---------------- elaboration guards ----------------
    generate
        if (!(BAR_LEVEL == 100 || BAR_LEVEL == 75)) begin : g_bar_level_bad
            VTPGZ_BAR_LEVEL_MUST_BE_100_OR_75 guard();
        end
    endgenerate

    // A YUV build's image memories must hold YCbCr codes, converted for the
    // build by scripts/image_to_hex.py --yuv. The shipped mandrill files --
    // the IMAGE_HEX_FILE / BOX_IMAGE_HEX_FILE defaults -- are RGB, so a YUV
    // build that enables an image without pointing it at a converted file
    // would show wrong colours with no other sign. Refuse it here. The
    // check is on the file NAME's tail, so it also catches the RGB mandrill
    // passed by absolute path; assigning the path to a fixed-width
    // localparam keeps its last N characters (a shorter path zero-pads and
    // cannot match).
    localparam [8*20-1:0] IMG_FILE_TAIL  = IMAGE_HEX_FILE;
    localparam [8*18-1:0] BIMG_FILE_TAIL = BOX_IMAGE_HEX_FILE;
    generate
        if ((OUTPUT_MODE == `VTPGZ_MODE_YUV) && EN_IMAGE &&
            (IMG_FILE_TAIL == "mandrill_128x128.mem")) begin : g_yuv_rgb_image
            VTPGZ_YUV_IMAGE_NEEDS_YCBCR_HEX_FILE_SEE_IMAGE_TO_HEX_YUV guard();
        end
        if ((OUTPUT_MODE == `VTPGZ_MODE_YUV) && EN_BOX_IMAGE &&
            (BIMG_FILE_TAIL == "mandrill_32x32.mem")) begin : g_yuv_rgb_box_image
            VTPGZ_YUV_BOX_IMAGE_NEEDS_YCBCR_HEX_FILE_SEE_IMAGE_TO_HEX_YUV guard();
        end
    endgenerate

    // PIXELS_PER_CLOCK must be one of 1/2/4/8. As of M3 every pattern (and
    // the box + box-image overlays) is supported at PPC>1, so there is no
    // longer a per-pattern restriction -- only the legal-value check remains.
    generate
        if (!(NPPC == 1 || NPPC == 2 || NPPC == 4 || NPPC == 8)) begin : g_ppc_bad
            VTPGZ_PIXELS_PER_CLOCK_MUST_BE_1_2_4_OR_8 guard();
        end
    endgenerate

    // Bit-shrink/grow shift amounts (constant): mirror the BPC pack stage.
    localparam integer SHIFT_DN = (BPC <= 12) ? (12 - BPC) : 0;  // truncate LSBs
    localparam integer SHIFT_UP = (BPC >  12) ? (BPC - 12) : 0;  // zero-extend LSBs
    // Legacy-order (components in MSBs) left-shift amounts, clamped to be
    // non-negative for every build. Only the build's native mode is reachable;
    // in a non-native mode's dead branch these could otherwise go negative
    // (3*BPC/2*BPC > PIX_TDATA_WIDTH), so clamp to 0 to keep the dead code
    // width-legal on Verilator 5.020.
    localparam integer PAD3 = (PIX_TDATA_WIDTH >= 3*BPC) ? (PIX_TDATA_WIDTH - 3*BPC) : 0;
    localparam integer PAD2 = (PIX_TDATA_WIDTH >= 2*BPC) ? (PIX_TDATA_WIDTH - 2*BPC) : 0;

    // ---------------- effective configuration ----------------
    // Clamp unsafe zero / over-large geometry values so malformed software
    // writes cannot underflow the timing or moving-box arithmetic.
    // img_*_eff are registered (not pure wires) for the same reason as
    // box_*_eff below: when left combinational, the zero-clamp's small
    // LUT cone gets shared across box_max_x/y arithmetic *and* the
    // last_x/last_y comparators (both have cfg_img_* as an operand),
    // pulling cfg_img_* onto the box_y/box_x reset path with high-fanout
    // shared LUTs.  cfg_img_* is host-programmed before cfg_enable, so a
    // 1-cycle clamp latency is harmless.
    // Width is clamped DOWN to a multiple of NPPC (and to at least NPPC) so a
    // whole number of beats covers each line; at NPPC==1 the mask is 0xFFFF
    // and this reduces to the original "zero -> 1" clamp exactly.
    localparam [15:0] WIDTH_ALIGN_MASK = 16'hFFFF - (NPPC - 1);
    reg [15:0] img_width_eff;
    reg [15:0] img_height_eff;
    // Line and frame end positions (img_*_eff less one beat / one line),
    // registered with the clamps so the last_x/last_y compares that steer
    // every pattern accumulator do not carry a subtractor.
    reg [15:0] x_last_pos;
    reg [15:0] y_last_pos;
    always @(posedge aclk) begin
        if (!aresetn) begin
            img_width_eff  <= NPPC[15:0];
            img_height_eff <= 16'h1;
            x_last_pos     <= 16'h0;
            y_last_pos     <= 16'h0;
        end else begin
            img_width_eff  <= ((cfg_img_width & WIDTH_ALIGN_MASK) == 16'h0)
                                  ? NPPC[15:0]
                                  : (cfg_img_width & WIDTH_ALIGN_MASK);
            img_height_eff <= (cfg_img_height == 16'h0) ? 16'h1 : cfg_img_height;
            x_last_pos     <= ((cfg_img_width & WIDTH_ALIGN_MASK) == 16'h0)
                                  ? 16'h0
                                  : ((cfg_img_width & WIDTH_ALIGN_MASK) - NPPC[15:0]);
            y_last_pos     <= (cfg_img_height == 16'h0) ? 16'h0
                                                        : (cfg_img_height - 16'd1);
        end
    end
    // Wrap threshold for the internal-sync divider, pre-computed and
    // registered so the 32-bit `>=` compare on every clock doesn't have
    // to chain a `cfg_frame_rate_div − 1` subtractor in front of it.
    // Same rationale as box_*_eff above: cfg_frame_rate_div is stable
    // across a frame, so a 1-cycle latency on this register is harmless.
    reg [31:0] frame_rate_wrap_thr;
    always @(posedge aclk) begin
        if (!aresetn)
            frame_rate_wrap_thr <= 32'h0;
        else
            frame_rate_wrap_thr <= (cfg_frame_rate_div == 32'h0) ? 32'h0
                                                                  : (cfg_frame_rate_div - 32'h1);
    end
    wire [15:0] bar_width_eff =
        (cfg_bar_width == 16'h0) ? 16'h1 : cfg_bar_width;
    // box_width_eff / box_height_eff are registered (not pure wires) so the
    // clamp's compare/mux cone cannot be LUT-shared with the box_max_x/y or
    // box_y_reflect cones downstream.  Without this, Vivado computes the
    // shared `img_eff − box_eff` partial sums once and high-fanouts the
    // intermediate LUTs (fo=30+) into both the FSM next-state cone *and*
    // the per-pixel border test, which costs ~6 ns of routing under any
    // moderately congested integration.  Registering the clamp output adds
    // 32 FFs, but cfg_box_* is host-programmed before cfg_enable and stable
    // across a frame, so the 1-cycle clamp latency is irrelevant.
    reg [15:0] box_width_eff;
    reg [15:0] box_height_eff;
    always @(posedge aclk) begin
        if (!aresetn) begin
            box_width_eff  <= 16'h1;
            box_height_eff <= 16'h1;
        end else begin
            box_width_eff  <= (cfg_box_width  == 16'h0) ? 16'h1 :
                              (cfg_box_width  > img_width_eff)  ? img_width_eff  : cfg_box_width;
            box_height_eff <= (cfg_box_height == 16'h0) ? 16'h1 :
                              (cfg_box_height > img_height_eff) ? img_height_eff : cfg_box_height;
        end
    end
    wire [15:0] box_max_x =
        (img_width_eff > box_width_eff) ? (img_width_eff - box_width_eff) : 16'h0;
    wire [15:0] box_max_y =
        (img_height_eff > box_height_eff) ? (img_height_eff - box_height_eff) : 16'h0;

    // ---------------- frame sync source ----------------
    // Internal sync: assert one pulse every cfg_frame_rate_div clocks.
    // External sync: rising edge of frame_sync_in.
    // verilator coverage_off
    reg [31:0] fr_div_cnt;
    // verilator coverage_on
    reg        int_sync_pulse;
    always @(posedge aclk) begin
        if (!aresetn) begin
            fr_div_cnt     <= 32'h0;
            int_sync_pulse <= 1'b0;
        end else if (cfg_enable && !cfg_ext_sync) begin
            if (fr_div_cnt >= frame_rate_wrap_thr) begin
                fr_div_cnt     <= 32'h0;
                int_sync_pulse <= 1'b1;
            end else begin
                fr_div_cnt     <= fr_div_cnt + 32'h1;
                int_sync_pulse <= 1'b0;
            end
        end else begin
            fr_div_cnt     <= 32'h0;
            int_sync_pulse <= 1'b0;
        end
    end

    reg ext_sync_q;
    always @(posedge aclk) begin
        if (!aresetn) ext_sync_q <= 1'b0;
        else          ext_sync_q <= frame_sync_in;
    end
    wire ext_sync_pulse = frame_sync_in & ~ext_sync_q;
    // No frame starts until what the core registers from the configuration
    // has settled after reset. The deepest chain is the image window's at
    // NPPC>1: img_width_eff, then the window thresholds, then their matches,
    // which the frame start loads, so a frame may start on the fourth clock
    // after reset at the earliest. A sync before then is not taken.
    reg [1:0] settle_cnt;
    always @(posedge aclk) begin
        if (!aresetn)                settle_cnt <= 2'd0;
        else if (settle_cnt != 2'd3) settle_cnt <= settle_cnt + 2'd1;
    end
    wire cfg_settled    = (settle_cnt == 2'd3);
    wire frame_start    = cfg_settled &
                          (cfg_sw_fsync | (cfg_ext_sync ? ext_sync_pulse : int_sync_pulse));

    // ---------------- timing engine ----------------
    // States: IDLE -> ACTIVE (one frame) -> IDLE
    reg        active;
    reg [15:0] x;
    /*verilator coverage_off*/ reg [15:0] y; /*verilator coverage_on*/
    /*verilator coverage_off*/ reg [15:0] frame_num; /*verilator coverage_on*/

    // Source state advances only while the output pipe can accept another
    // beat. The output register inserts the configured inter-line TVALID-low
    // gap after a non-final TLAST handshake and stalls the upstream pipe while
    // that bubble is emitted.
    localparam [31:0] LINE_GAP_CYCLES_MIN1 =
        (LINE_GAP_CYCLES < 1) ? 32'd1 : LINE_GAP_CYCLES;
    /*verilator coverage_off*/ reg [31:0] axis_gap_cnt; /*verilator coverage_on*/
    reg        teof_r;
    wire axis_handshake = m_axis_tvalid && m_axis_tready;
    wire axis_gap_start =
        axis_handshake && m_axis_tlast && !teof_r;
    wire axis_gap_active = (axis_gap_cnt != 32'h0);
    wire axis_can_advance =
        (!m_axis_tvalid || m_axis_tready) && !axis_gap_start && !axis_gap_active;
    wire source_advance   = active && axis_can_advance;

    // At NPPC pixels/beat the base counter x holds lane 0's coordinate and
    // advances by NPPC; the final beat of a line starts NPPC pixels before
    // the width (width is a multiple of NPPC). At NPPC==1 this is (x==W-1).
    wire        last_x = (x == x_last_pos);
    wire        last_y = (y == y_last_pos);
    wire        end_of_frame = last_x & last_y;

    // Frame init pulse: high for the single cycle when the FIRST frame
    // after a fresh cfg_enable is starting. Pattern counters use this to
    // clear their state at the same edge that x/y get reset, so the very
    // first pixel of a fresh enable doesn't read residual register values
    // from a previous run. After the first frame, subsequent frames within
    // the SAME enable do NOT re-trigger frame_init, so stateful patterns
    // (moving box, LFSR noise) accumulate state across frames as expected.
    reg first_frame_pending;
    wire frame_init;
    always @(posedge aclk) begin
        if (!aresetn)            first_frame_pending <= 1'b1;
        else if (!cfg_enable)    first_frame_pending <= 1'b1;
        else if (frame_init)     first_frame_pending <= 1'b0;
    end
    // frame_init only when first_pending is set, the FSM is idle, and a
    // sync pulse just arrived. Clearing of first_pending is gated on
    // frame_init itself so that a frame_start arriving while a leftover
    // frame is still in flight (active=1) doesn't consume the pending bit.
    assign frame_init = first_frame_pending & (~active) & cfg_enable & frame_start;


    always @(posedge aclk) begin
        if (!aresetn) begin
            active     <= 1'b0;
            x          <= 16'h0;
            y          <= 16'h0;
            frame_num  <= 16'h0;
            sts_busy   <= 1'b0;
            sts_frame_count <= 8'h0;
        end else begin
            if (!active) begin
                if (cfg_enable && frame_start) begin
                    active   <= 1'b1;
                    x        <= 16'h0;
                    y        <= 16'h0;
                    sts_busy <= 1'b1;
                end
            end else if (source_advance) begin
                if (end_of_frame) begin
                    active          <= 1'b0;
                    sts_busy        <= 1'b0;
                    frame_num       <= frame_num + 16'h1;
                    sts_frame_count <= sts_frame_count + 8'h1;
                end else if (last_x) begin
                    x <= 16'h0;
                    y <= y + 16'h1;
                end else begin
                    x <= x + NPPC[15:0];
                end
            end
        end
    end

    wire pix_valid = active;
    wire pix_sof   = pix_valid && (x == 16'h0) && (y == 16'h0);
    wire pix_eol   = pix_valid && last_x;
    wire pix_eof   = pix_valid && end_of_frame;

    // ---------------- pattern generators (combinational) ----------------
    // Each pattern is wrapped in a `generate if (EN_xxx)` so disabled patterns
    // are stripped at elaboration time. Disabled patterns drive their outputs
    // to 0 so the mux is still well-formed.
    //
    // All patterns produce 12-bit RGB on these wires:
    wire [11:0] cb_r,    cb_g,    cb_b;
    wire [11:0] hg_val;
    wire [11:0] vg_val;
    wire [11:0] chk_v;
    wire [11:0] solid_r, solid_g, solid_b;
    wire [11:0] grid_r,  grid_g,  grid_b;
    wire [11:0] ramp_v;
    wire [11:0] noise_v;
    wire [11:0] image_r, image_g, image_b;
    wire [11:0] box_img_r, box_img_g, box_img_b;

    // ---- Per-lane pattern buses (only meaningful for the M1 patterns) ----
    // Lane l (l=0..NPPC-1) occupies bits [12*l +: 12]. Lane 0 always equals
    // the corresponding scalar wire above, so the existing NPPC==1 pattern
    // mux/pipeline is byte-identical. Lanes 1..NPPC-1 carry the value the
    // per-pixel path would produce at (x+l, y) and only exist for NPPC>1.
    wire [12*NPPC-1:0] chk_v_bus;
    wire [12*NPPC-1:0] grid_r_bus, grid_g_bus, grid_b_bus;
    wire [12*NPPC-1:0] cb_r_bus, cb_g_bus, cb_b_bus;   // colorbar palette triple
    wire [12*NPPC-1:0] hg_bus, vg_bus, ramp_bus;       // gray-value patterns
    wire [12*NPPC-1:0] noise_bus;                      // per-lane LFSR value
    wire [12*NPPC-1:0] image_r_bus, image_g_bus, image_b_bus; // per-lane IMAGE
    wire [12*NPPC-1:0] box_img_r_bus, box_img_g_bus, box_img_b_bus; // per-lane box-image
    // SMPTE RP 219 triple. coverage_off: constant black in a stripped build,
    // and the coverage build is EN_SMPTE=0.
    // verilator coverage_off
    wire [11:0] sm_c0, sm_c1, sm_c2;
    wire [12*NPPC-1:0] sm_c0_bus, sm_c1_bus, sm_c2_bus;
    // verilator coverage_on

    // ---- Color bars (8 SMPTE bars) ----
    // Counter-based: increment bar index every cfg_bar_width pixels.
    // Host writes BAR_WIDTH = img_width/8 once per resolution change.
    //
    // Palette as a function so each lane can look up its own bar index. In
    // RGB/RAW the triple is {R,G,B}; in YUV it is {Y,Cb,Cr}. Returns
    // {c0[12], c1[12], c2[12]}. Constants only -- no DSPs.
    //
    // The palettes are generated by scripts/gen_yuv_palettes.py from the
    // colorimetry, NOT transcribed -- the Python model derives its tables
    // from the same script, so neither side is a copy of the other and a
    // wrong constant cannot agree with itself. Every selector is an
    // elaboration constant, so exactly one palette survives synthesis.
    //
    // Two palettes are frozen rather than computed: RGB 100% and YUV BT.601
    // full-range 100%, the shipped defaults. The BT.601 one has green and
    // magenta chroma one LSB from what the formula gives (the original used
    // a different rounding), and that LSB survives to the output at BPC>=10,
    // so regenerating it would change every existing 10- and 12-bit build.
    // The generator keeps it verbatim and asserts the difference stays
    // within one LSB.
    // BEGIN GENERATED PALETTES (scripts/gen_yuv_palettes.py --write-rtl)
    // Each palette is 8 bars x {c0, c1, c2} x 12 bits, bar 7 (black)
    // in the MSBs down to bar 0 (white) in the LSBs. Do not edit by
    // hand; change the generator and re-run it.
    localparam [287:0] PAL_RGB_100        = 288'h000000000_000000FFF_FFF000000_FFF000FFF_000FFF000_000FFFFFF_FFFFFF000_FFFFFFFFF;
    localparam [287:0] PAL_RGB_75_8       = 288'h000000000_000000BF0_BF0000000_BF0000BF0_000BF0000_000BF0BF0_BF0BF0000_BF0BF0BF0;
    localparam [287:0] PAL_RGB_75_10      = 288'h000000000_000000BFC_BFC000000_BFC000BFC_000BFC000_000BFCBFC_BFCBFC000_BFCBFCBFC;
    localparam [287:0] PAL_RGB_75_12      = 288'h000000000_000000BFF_BFF000000_BFF000BFF_000BFF000_000BFFBFF_BFFBFF000_BFFBFFBFF;
    localparam [287:0] PAL_601_FULL_100   = 288'h000800800_1D3FFF6B3_4C854DFFF_69BD4CEB2_9642B414E_B37AB3000_E2C00094D_FFF800800;
    localparam [287:0] PAL_601_FULL_75_8  = 288'h000800800_160E00700_390600E00_4F0BF0D00_700410300_860A00200_A90200900_BF0800800;
    localparam [287:0] PAL_601_FULL_75_10 = 288'h000800800_15CE00708_3945FCE00_4F4BF8D04_7084082FC_868A04200_AA02008F8_BFC800800;
    localparam [287:0] PAL_601_FULL_75_12 = 288'h000800800_15EE00706_3965FAE00_4F4BF9D06_70B4072FA_869A06200_AA12008FA_BFF800800;
    localparam [287:0] PAL_601_LIM_100_8  = 288'h100800800_290F006E0_5105A0F00_6A0CA0DE0_910360220_AA0A60100_D20100920_EB0800800;
    localparam [287:0] PAL_601_LIM_100_10 = 288'h100800800_290F006DC_5185A4F00_6A8CA4DDC_90835C224_A98A5C100_D20100924_EB0800800;
    localparam [287:0] PAL_601_LIM_100_12 = 288'h100800800_28FF006DD_5185A3F00_6A7CA3DDD_90935D223_A98A5D100_D21100923_EB0800800;
    localparam [287:0] PAL_601_LIM_75_8   = 288'h100800800_230D40720_410640D40_540B80C60_7004803A0_8309C02C0_A202C08E0_B40800800;
    localparam [287:0] PAL_601_LIM_75_10  = 288'h100800800_22CD40724_41063CD40_53CB7CC64_70848439C_8349C42C0_A182C08DC_B44800800;
    localparam [287:0] PAL_601_LIM_75_12  = 288'h100800800_22CD40725_41263AD40_53DB7AC65_70748639B_8329C62C0_A182C08DB_B44800800;
    localparam [287:0] PAL_709_FULL_100_8 = 288'h000800800_120FF0740_360630FF0_490E20F40_B601E00C0_C909D0010_ED00108C0_FF0800800;
    localparam [287:0] PAL_709_FULL_100_10 = 288'h000800800_128FFC744_36462CFFC_48CE28F44_B701D80BC_C989D4004_ED40048BC_FFC800800;
    localparam [287:0] PAL_709_FULL_100_12 = 288'h000800800_128FFF744_36762BFFF_48EE2AF44_B711D60BC_C989D5001_ED70018BC_FFF800800;
    localparam [287:0] PAL_709_FULL_75_8  = 288'h000800800_0E0E00770_2906A0E00_360CA0D70_890360290_970960200_B10200890_BF0800800;
    localparam [287:0] PAL_709_FULL_75_10 = 288'h000800800_0DCE00774_28C6A0E00_36CCA0D70_894360290_970960200_B2020088C_BFC800800;
    localparam [287:0] PAL_709_FULL_75_12 = 288'h000800800_0DEE00773_28D6A0E00_36BCA0D73_89536028D_972960200_B2220088D_BFF800800;
    localparam [287:0] PAL_709_LIM_100_8  = 288'h100800800_200F00760_3F0660F00_4E0D60E60_AD02A01A0_BC09A0100_DB01008A0_EB0800800;
    localparam [287:0] PAL_709_LIM_100_10 = 288'h100800800_1FCF0075C_3E8664F00_4E4D64E5C_ACC29C1A4_BC899C100_DB41008A4_EB0800800;
    localparam [287:0] PAL_709_LIM_100_12 = 288'h100800800_1FDF0075C_3E9665F00_4E6D65E5C_ACA29B1A4_BC799B100_DB31008A4_EB0800800;
    localparam [287:0] PAL_709_LIM_75_8   = 288'h100800800_1C0D40780_3306D0D40_3F0C10CC0_8503F0340_9109302C0_A802C0880_B40800800;
    localparam [287:0] PAL_709_LIM_75_10  = 288'h100800800_1BCD40784_3306CCD40_3ECC0CCC4_8583F433C_9149342C0_A882C087C_B44800800;
    localparam [287:0] PAL_709_LIM_75_12  = 288'h100800800_1BED40785_32F6CCD40_3ECC0CCC5_8583F433B_9159342C0_A862C087B_B44800800;
    localparam [287:0] PAL_TABLE =
        (!PAL_YUV && PAL_LEVEL == 100) ? PAL_RGB_100 :
        (!PAL_YUV && PAL_LEVEL == 75 && PAL_BITS == 8) ? PAL_RGB_75_8 :
        (!PAL_YUV && PAL_LEVEL == 75 && PAL_BITS == 10) ? PAL_RGB_75_10 :
        (!PAL_YUV && PAL_LEVEL == 75 && PAL_BITS == 12) ? PAL_RGB_75_12 :
        (PAL_YUV && !PAL_709 && !PAL_LIM && PAL_LEVEL == 100) ? PAL_601_FULL_100 :
        (PAL_YUV && !PAL_709 && !PAL_LIM && PAL_LEVEL == 75 && PAL_BITS == 8) ? PAL_601_FULL_75_8 :
        (PAL_YUV && !PAL_709 && !PAL_LIM && PAL_LEVEL == 75 && PAL_BITS == 10) ? PAL_601_FULL_75_10 :
        (PAL_YUV && !PAL_709 && !PAL_LIM && PAL_LEVEL == 75 && PAL_BITS == 12) ? PAL_601_FULL_75_12 :
        (PAL_YUV && !PAL_709 && PAL_LIM && PAL_LEVEL == 100 && PAL_BITS == 8) ? PAL_601_LIM_100_8 :
        (PAL_YUV && !PAL_709 && PAL_LIM && PAL_LEVEL == 100 && PAL_BITS == 10) ? PAL_601_LIM_100_10 :
        (PAL_YUV && !PAL_709 && PAL_LIM && PAL_LEVEL == 100 && PAL_BITS == 12) ? PAL_601_LIM_100_12 :
        (PAL_YUV && !PAL_709 && PAL_LIM && PAL_LEVEL == 75 && PAL_BITS == 8) ? PAL_601_LIM_75_8 :
        (PAL_YUV && !PAL_709 && PAL_LIM && PAL_LEVEL == 75 && PAL_BITS == 10) ? PAL_601_LIM_75_10 :
        (PAL_YUV && !PAL_709 && PAL_LIM && PAL_LEVEL == 75 && PAL_BITS == 12) ? PAL_601_LIM_75_12 :
        (PAL_YUV && PAL_709 && !PAL_LIM && PAL_LEVEL == 100 && PAL_BITS == 8) ? PAL_709_FULL_100_8 :
        (PAL_YUV && PAL_709 && !PAL_LIM && PAL_LEVEL == 100 && PAL_BITS == 10) ? PAL_709_FULL_100_10 :
        (PAL_YUV && PAL_709 && !PAL_LIM && PAL_LEVEL == 100 && PAL_BITS == 12) ? PAL_709_FULL_100_12 :
        (PAL_YUV && PAL_709 && !PAL_LIM && PAL_LEVEL == 75 && PAL_BITS == 8) ? PAL_709_FULL_75_8 :
        (PAL_YUV && PAL_709 && !PAL_LIM && PAL_LEVEL == 75 && PAL_BITS == 10) ? PAL_709_FULL_75_10 :
        (PAL_YUV && PAL_709 && !PAL_LIM && PAL_LEVEL == 75 && PAL_BITS == 12) ? PAL_709_FULL_75_12 :
        (PAL_YUV && PAL_709 && PAL_LIM && PAL_LEVEL == 100 && PAL_BITS == 8) ? PAL_709_LIM_100_8 :
        (PAL_YUV && PAL_709 && PAL_LIM && PAL_LEVEL == 100 && PAL_BITS == 10) ? PAL_709_LIM_100_10 :
        (PAL_YUV && PAL_709 && PAL_LIM && PAL_LEVEL == 100 && PAL_BITS == 12) ? PAL_709_LIM_100_12 :
        (PAL_YUV && PAL_709 && PAL_LIM && PAL_LEVEL == 75 && PAL_BITS == 8) ? PAL_709_LIM_75_8 :
        (PAL_YUV && PAL_709 && PAL_LIM && PAL_LEVEL == 75 && PAL_BITS == 10) ? PAL_709_LIM_75_10 :
        PAL_709_LIM_75_12;  // PAL_YUV && PAL_709 && PAL_LIM && PAL_LEVEL == 75 && PAL_BITS == 12
    // END GENERATED PALETTES

    function [35:0] bar_palette;
        input [2:0] idx;
        bar_palette = PAL_TABLE[36*idx +: 36];
    endfunction

    // BEGIN GENERATED SMPTE RP 219 TABLES (scripts/gen_yuv_palettes.py --write-rtl)
    // Each palette is 21 colours x {c0, c1, c2} x 12 bits, colour 20
    // (the ramp placeholder) in the MSBs down to colour 0 in the LSBs. Colour
    // order: gray40, white75, yellow75, cyan75, green75, magenta75, red75, blue75, cyan100, minus_i, blue100, yellow100, plus_q, white100, red100, black, gray15, pluge_m2, pluge_p2, pluge_p4.
    // SM_MAP holds a 5-bit colour index per {row[1:0], seg[3:0]}, row 3 in the
    // MSBs; index 20 (SM_RAMP) marks a Y-ramp pixel. Do not edit by hand.
    localparam [755:0] SM_PAL_RGB_8       = 756'h000000000_0A00A00A0_050050050_000000000_260260260_000000000_FF0000000_FF0FF0FF0_410000780_FF0FF0000_000000FF0_0003F0690_000FF0FF0_000000BF0_BF0000000_BF0000BF0_000BF0000_000BF0BF0_BF0BF0000_BF0BF0BF0_660660660;
    localparam [755:0] SM_PAL_RGB_10      = 756'h000000000_0A40A40A4_050050050_000000000_264264264_000000000_FFC000000_FFCFFCFFC_40C000784_FFCFFC000_000000FFC_0003EC698_000FFCFFC_000000BFC_BFC000000_BFC000BFC_000BFC000_000BFCBFC_BFCBFC000_BFCBFCBFC_664664664;
    localparam [755:0] SM_PAL_RGB_12      = 756'h000000000_0A40A40A4_052052052_000000000_266266266_000000000_FFF000000_FFFFFFFFF_40E000787_FFFFFF000_000000FFF_0003EE69A_000FFFFFF_000000BFF_BFF000000_BFF000BFF_000BFF000_000BFFBFF_BFFBFF000_BFFBFFBFF_666666666;
    localparam [755:0] SM_PAL_601_FULL_8  = 756'h000800800_0A0800800_050800800_000800800_260800800_000800800_4C0550FF0_FF0800800_210B10970_E20010950_1D0FF06B0_310A005D0_B30AB0010_160E00700_390600E00_4F0BF0D00_700410300_860A00200_A90200900_BF0800800_660800800;
    localparam [755:0] SM_PAL_601_FULL_10 = 756'h000800800_0A4800800_050800800_000800800_264800800_000800800_4C854CFFC_FFC800800_210B1496C_E2800494C_1D4FFC6B4_310A005D0_B34AB4004_15CE00708_3945FCE00_4F4BF8D04_7084082FC_868A04200_AA02008F8_BFC800800_664800800;
    localparam [755:0] SM_PAL_601_FULL_12 = 756'h000800800_0A4800800_052800800_000800800_266800800_000800800_4C854DFFF_FFF800800_212B1496A_E2C00194D_1D3FFF6B3_30FA005D1_B37AB3001_15EE00706_3965FAE00_4F4BF9D06_70B4072FA_869A06200_AA12008FA_BFF800800_666800800;
    localparam [755:0] SM_PAL_601_LIM_8   = 756'h100800800_190800800_140800800_0C0800800_310800800_100800800_5105A0F00_EB0800800_2C0AB0940_D20100920_290F006E0_3A09C0610_AA0A60100_230D40720_410640D40_540B80C60_7004803A0_8309C02C0_A202C08E0_B40800800_680800800;
    localparam [755:0] SM_PAL_601_LIM_10  = 756'h100800800_18C800800_148800800_0B8800800_30C800800_100800800_5185A4F00_EB0800800_2C4AB093C_D20100924_290F006DC_3A09C0618_A98A5C100_22CD40724_41063CD40_53CB7CC64_70848439C_8349C42C0_A182C08DC_B44800800_678800800;
    localparam [755:0] SM_PAL_601_LIM_12  = 756'h100800800_18C800800_146800800_0BA800800_30E800800_100800800_5185A3F00_EB0800800_2C6AB293D_D21100923_28FF006DD_39E9C0617_A98A5D100_22CD40725_41263AD40_53DB7AC65_70748639B_8329C62C0_A182C08DB_B44800800_67A800800;
    localparam [755:0] SM_PAL_709_FULL_8  = 756'h000800800_0A0800800_050800800_000800800_260800800_000800800_360630FF0_FF0800800_160B509B0_ED00108C0_120FF0740_3409C05F0_C909D0010_0E0E00770_2906A0E00_360CA0D70_890360290_970960200_B10200890_BF0800800_660800800;
    localparam [755:0] SM_PAL_709_FULL_10 = 756'h000800800_0A4800800_050800800_000800800_264800800_000800800_36462CFFC_FFC800800_168B4C9B0_ED40048BC_128FFC744_3489C85E8_C989D4004_0DCE00774_28C6A0E00_36CCA0D70_894360290_970960200_B2020088C_BFC800800_664800800;
    localparam [755:0] SM_PAL_709_FULL_12 = 756'h000800800_0A4800800_052800800_000800800_266800800_000800800_36762BFFF_FFF800800_168B4C9AF_ED70018BC_128FFF744_3499C95E9_C989D5001_0DEE00773_28D6A0E00_36BCA0D73_89536028D_972960200_B2220088D_BFF800800_666800800;
    localparam [755:0] SM_PAL_709_LIM_8   = 756'h100800800_190800800_140800800_0C0800800_310800800_100800800_3F0660F00_EB0800800_230AE0980_DB01008A0_200F00760_3D0990630_BC09A0100_1C0D40780_3306D0D40_3F0C10CC0_8503F0340_9109302C0_A802C0880_B40800800_680800800;
    localparam [755:0] SM_PAL_709_LIM_10  = 756'h100800800_18C800800_148800800_0B8800800_30C800800_100800800_3E8664F00_EB0800800_234AE4978_DB41008A4_1FCF0075C_3D099062C_BC899C100_1BCD40784_3306CCD40_3ECC0CCC4_8583F433C_9149342C0_A882C087C_B44800800_678800800;
    localparam [755:0] SM_PAL_709_LIM_12  = 756'h100800800_18C800800_146800800_0BA800800_30E800800_100800800_3E9665F00_EB0800800_234AE3979_DB31008A4_1FDF0075C_3D099062C_BC799B100_1BED40785_32F6CCD40_3ECC0CCC5_8583F433B_9159342C0_A862C087B_B44800800_67A800800;
    localparam [755:0] SM_PAL =
        (!PAL_YUV && PAL_BITS == 8) ? SM_PAL_RGB_8 :
        (!PAL_YUV && PAL_BITS == 10) ? SM_PAL_RGB_10 :
        (!PAL_YUV && PAL_BITS == 12) ? SM_PAL_RGB_12 :
        (PAL_YUV && !PAL_709 && !PAL_LIM && PAL_BITS == 8) ? SM_PAL_601_FULL_8 :
        (PAL_YUV && !PAL_709 && !PAL_LIM && PAL_BITS == 10) ? SM_PAL_601_FULL_10 :
        (PAL_YUV && !PAL_709 && !PAL_LIM && PAL_BITS == 12) ? SM_PAL_601_FULL_12 :
        (PAL_YUV && !PAL_709 && PAL_LIM && PAL_BITS == 8) ? SM_PAL_601_LIM_8 :
        (PAL_YUV && !PAL_709 && PAL_LIM && PAL_BITS == 10) ? SM_PAL_601_LIM_10 :
        (PAL_YUV && !PAL_709 && PAL_LIM && PAL_BITS == 12) ? SM_PAL_601_LIM_12 :
        (PAL_YUV && PAL_709 && !PAL_LIM && PAL_BITS == 8) ? SM_PAL_709_FULL_8 :
        (PAL_YUV && PAL_709 && !PAL_LIM && PAL_BITS == 10) ? SM_PAL_709_FULL_10 :
        (PAL_YUV && PAL_709 && !PAL_LIM && PAL_BITS == 12) ? SM_PAL_709_FULL_12 :
        (PAL_YUV && PAL_709 && PAL_LIM && PAL_BITS == 8) ? SM_PAL_709_LIM_8 :
        (PAL_YUV && PAL_709 && PAL_LIM && PAL_BITS == 10) ? SM_PAL_709_LIM_10 :
        SM_PAL_709_LIM_12;  // PAL_YUV && PAL_709 && PAL_LIM && PAL_BITS == 12
    localparam [319:0] SM_MAP = 320'h7BDEF7C1F37C9F17B5F07BDEF7BDEE6D294A518B7BDEF7BDEA08421085287BDEF7BDE0398A418820;
    localparam [4:0] SM_RAMP = 5'd20;
    // END GENERATED SMPTE RP 219 TABLES

    // m * v for a small elaboration-constant m (0..15), as at most four
    // shifted terms -- no multiply operator, so never a DSP. Used for the
    // per-lane multiples of the quasi-static config values below.
    // coverage_off: called only at NPPC>1, which the coverage sim (PPC=1)
    // does not build; PPC>1 is verified by the cocotb data-path suite and
    // the iverilog beat-exact gate.
    // verilator coverage_off
    function [19:0] mul_small;
        input [15:0] v;
        input [3:0]  m;
        mul_small = (m[0] ? {4'h0, v}       : 20'h0) +
                    (m[1] ? {3'h0, v, 1'b0} : 20'h0) +
                    (m[2] ? {2'h0, v, 2'b0} : 20'h0) +
                    (m[3] ? {1'h0, v, 3'b0} : 20'h0);
    endfunction

    // The same for a Q12.16 gradient step (HG_STEP): 31 bits hold
    // 8 * (2^28 - 1).
    function [30:0] mul_step;
        input [27:0] v;
        input [3:0]  m;
        mul_step = (m[0] ? {3'h0, v}       : 31'h0) +
                   (m[1] ? {2'h0, v, 1'b0} : 31'h0) +
                   (m[2] ? {1'h0, v, 2'b0} : 31'h0) +
                   (m[3] ? {v, 3'b0}       : 31'h0);
    endfunction

    // min(v, 16) in 6 bits. Every threshold the wrap-counters below test is
    // <= NPPC <= 8, so a sum of two operands clamped to 16 answers each test
    // exactly as the full-width sum does: below 16 both are exact, and if
    // either operand is >= 16 both sums are >= 16 and fail every test.
    function [5:0] clamp16;
        input [19:0] v;
        clamp16 = (|v[19:4]) ? 6'd16 : {2'b0, v[3:0]};
    endfunction
    // verilator coverage_on

    // At NPPC>1 the per-lane multiples m*cfg (m = 1..NPPC) of the bar width,
    // checker size, grid spacing and gradient step are REGISTERED, so the
    // pixel path starts at a register one adder from each lane instead of
    // at the AXI-Lite register through a chain of NPPC adders -- that chain
    // set the fmax of multi-pixel builds. The config values are quasi-static
    // (written between frames), so the one-clock lag after a write is not
    // visible in the stream. At NPPC==1 the single multiple is the config
    // value itself and the build is unchanged.
    //
    // The wrap-counters (colorbar, checker, grid) go one step further at
    // NPPC>1. Their thresholds count+m*size are only ever compared against
    // values <= NPPC, so they are formed from the counter and the multiple
    // each clamped to 16 (clamp16): a 5-bit add instead of a 20-bit one in
    // front of the compares. The counter update count + m*size - NPPC uses
    // the registered value m*size - NPPC. Both sit inside the counter's own
    // feedback loop, which is what limits multi-pixel builds.
    //
    // CNT_ADD_FIRST picks where that add goes. At 1, count + (m*size -
    // NPPC) is formed for every m in parallel and the wrap count selects
    // one, so no add follows the select. At 0, the wrap count selects the
    // step and one add follows. The values are the same. Only NPPC==4 adds
    // first (about 90 LUT): there the add after the select was the worst
    // path of a 130 MHz Artix-7 -1 build. NPPC==2 meets 130 MHz without it,
    // where it would cost about 115 LUT, and at NPPC==8 it cost about 470
    // LUT and gained no slack in the 250 MHz KV260 8K bench.
    localparam CNT_ADD_FIRST = (NPPC == 4);

    generate if (EN_COLORBAR) begin : g_colorbar
        // Down-counter + parallel-threshold recurrence. bar_left is the count
        // of pixels remaining in the current bar including lane 0's pixel
        // (range [1, bar_width_eff]). Lane k sits q_k bars ahead of bar_idx,
        // where q_k counts the thresholds bar_left + m*bar_width_eff that are
        // <= k -- all NPPC compares evaluate in parallel one adder from the
        // state register, replacing the per-lane chained 16-bit recurrence
        // whose depth grew with NPPC and set the fmax of multi-pixel builds.
        // Exact for any bar width >= 1, including multiple bars per beat.
        reg  [15:0] bar_left;
        reg  [2:0]  bar_idx;

        // Quasi-static multiples of the bar width (m = 0..NPPC).
        wire [19:0] wmul [0:NPPC] /* verilator split_var */;
        assign wmul[0] = 20'h0;
        genvar cbm;
        for (cbm = 1; cbm <= NPPC; cbm = cbm + 1) begin : g_cb_wmul
            if (NPPC > 1) begin : g_q
                reg [19:0] q;
                always @(posedge aclk) q <= mul_small(bar_width_eff, cbm);
                assign wmul[cbm] = q;
            end else begin : g_c
                assign wmul[cbm] = wmul[cbm-1] + {4'h0, bar_width_eff};
            end
        end

        // Thresholds: one adder each from the registered state.
        wire [19:0] thr [0:NPPC-1] /* verilator split_var */;
        wire [3:0]  wsel;
        // NPPC>1: clamped thresholds and the next count for each wrap count
        // (see clamp16 / mul_small). NPPC==1 keeps the full-width form.
        // coverage_off: constant 0 at NPPC==1, the coverage build.
        // verilator coverage_off
        wire [15:0] cb_next;
        // verilator coverage_on
        if (NPPC > 1) begin : g_cb_fast
            wire [5:0] st_sat = clamp16({4'h0, bar_left});
            genvar fm;
            for (fm = 0; fm < NPPC; fm = fm + 1) begin : g_thr
                reg [5:0] mw;
                always @(posedge aclk) mw <= clamp16(mul_small(bar_width_eff, fm));
                assign thr[fm] = {14'h0, st_sat + mw};
            end
            // Candidate for each wrap count m: m*width - NPPC, plus
            // bar_left when CNT_ADD_FIRST (see above).
            wire [16*(NPPC+1)-1:0] nxt_flat;
            for (fm = 0; fm <= NPPC; fm = fm + 1) begin : g_adj
                reg [15:0] adj;
                always @(posedge aclk)
                    adj <= mul_small(bar_width_eff, fm) - NPPC[15:0];
                if (CNT_ADD_FIRST) begin : g_first
                    assign nxt_flat[16*fm +: 16] = bar_left + adj;
                end else begin : g_last
                    assign nxt_flat[16*fm +: 16] = adj;
                end
            end
            if (CNT_ADD_FIRST) begin : g_first
                assign cb_next = nxt_flat[16*wsel +: 16];
            end else begin : g_last
                assign cb_next = bar_left + nxt_flat[16*wsel +: 16];
            end
        end else begin : g_cb_full
            genvar cbt;
            for (cbt = 0; cbt < NPPC; cbt = cbt + 1) begin : g_cb_thr
                assign thr[cbt] = {4'h0, bar_left} + wmul[cbt];
            end
            assign cb_next = 16'h0;   // unused at NPPC==1
        end

        // Beat-level wrap count: thresholds <= NPPC (NPPC <= 8, 4 bits).
        wire [NPPC-1:0] wr_hit;
        genvar cbw;
        for (cbw = 0; cbw < NPPC; cbw = cbw + 1) begin : g_cb_wrap
            assign wr_hit[cbw] =
                (thr[cbw][19:4] == 16'h0) && (thr[cbw][3:0] <= NPPC[3:0]);
        end
        integer cw;
        reg [3:0] wraps;
        always @* begin
            wraps = 4'h0;
            for (cw = 0; cw < NPPC; cw = cw + 1)
                wraps = wraps + {3'h0, wr_hit[cw]};
        end

        genvar cbl;
        for (cbl = 0; cbl < NPPC; cbl = cbl + 1) begin : g_cb_chain
            // q_k: thresholds <= k (k <= 7, 3 bits).
            wire [NPPC-1:0] q_hit;
            genvar cbq;
            for (cbq = 0; cbq < NPPC; cbq = cbq + 1) begin : g_cb_q
                // At NPPC==8 the top lane's cbl[2:0]==7 makes thr[2:0]<=7 a
                // tautology (CMPCONST); that is the intended "lane 7 may be up
                // to 7 bars ahead" case, so silence the constant-compare note.
                /* verilator lint_off CMPCONST */
                assign q_hit[cbq] =
                    (thr[cbq][19:3] == 17'h0) && (thr[cbq][2:0] <= cbl[2:0]);
                /* verilator lint_on CMPCONST */
            end
            integer cq;
            reg [2:0] q_k;
            always @* begin
                q_k = 3'h0;
                for (cq = 0; cq < NPPC; cq = cq + 1)
                    q_k = q_k + {2'h0, q_hit[cq]};
            end
            wire [35:0] pal_l = bar_palette(bar_idx + q_k);
            assign cb_r_bus[12*cbl +: 12] = pal_l[35:24];
            assign cb_g_bus[12*cbl +: 12] = pal_l[23:12];
            assign cb_b_bus[12*cbl +: 12] = pal_l[11:0];
        end

        // Flat packed mirror of wmul for the dynamically-indexed read below
        // (split_var arrays may only be indexed by elaboration constants).
        wire [20*(NPPC+1)-1:0] wmul_flat;
        genvar cbf;
        for (cbf = 0; cbf <= NPPC; cbf = cbf + 1) begin : g_cb_flat
            assign wmul_flat[20*cbf +: 20] = wmul[cbf];
        end
        assign wsel = (wraps > NPPC[3:0]) ? NPPC[3:0] : wraps;
        wire [19:0] wrap_add = wmul_flat[20*wsel +: 20];
        always @(posedge aclk) begin
            if (!aresetn || frame_init) begin
                bar_left <= bar_width_eff;
                bar_idx  <= 3'h0;
            end else if (source_advance) begin
                // Force the bar walk back to bar 0 at the END of each line so
                // the next line's pixel 0 reads bar 0 combinationally (do not
                // also reset on pix_sof -- frame_init already clears the first
                // active pixel; resetting at x=0 would shift every transition
                // one pixel late). Otherwise advance the base by NPPC pixels.
                if (last_x) begin
                    bar_left <= bar_width_eff;
                    bar_idx  <= 3'h0;
                end else begin
                    bar_left <= (NPPC > 1) ? cb_next
                                           : bar_left + wrap_add[15:0] - NPPC[15:0];
                    bar_idx  <= bar_idx + wraps[2:0];
                end
            end
        end
        assign cb_r = cb_r_bus[11:0];
        assign cb_g = cb_g_bus[11:0];
        assign cb_b = cb_b_bus[11:0];
    end else begin : g_colorbar_off
        // Stripped: the slot still exists and must read as black.
        assign cb_r = BLACK_C0;
        assign cb_g = BLACK_C12;
        assign cb_b = BLACK_C12;
        assign cb_r_bus = {NPPC{BLACK_C0}};
        assign cb_g_bus = {NPPC{BLACK_C12}};
        assign cb_b_bus = {NPPC{BLACK_C12}};
    end endgenerate

    // ---- SMPTE RP 219 HD colour bars ----
    // Four row bands, 7/12, 1/12, 1/12 and 3/12 of the height, each a run of
    // horizontal segments. Rows 0-2 share layout A: side panel d, seven bars
    // c, then side panel to the end of the line. Row 3 has layout B: d, 3c/2,
    // 2c, 5c/6, five PLUGE steps p, c, side panel. The host writes d, c, p,
    // the row unit h and the ramp step (SMPTE_GEOM0/1, SMPTE_RAMP_STEP); 3c/2
    // and 2c are derived here and 5c/6 is the remainder 7c - 3c/2 - 2c - 5p
    // - c, so both layouts end at d + 7c by construction.
    //
    // Segment walker: sm_s is lane 0's segment and sm_r the pixels left in it
    // counting lane 0. Every width is clamped to >= NPPC, so at most one
    // boundary falls inside a beat: lanes l >= sm_r are in segment sm_s+1, the
    // rest in sm_s. A row walker (sm_row / sm_rl) does the same once per line.
    // A lane's colour is SM_PAL[SM_MAP[{row, seg}]], two constant tables (the
    // generated block above). See g_smpte for how that is kept off the path
    // into the pattern mux.
    //
    // Row 2's Y ramp is (x - (d + c)) * step in 1/256-code units, with a
    // 24-bit wrap. It is accumulated like HGRAD from -K at the start of each
    // line, where K = (d + c) * step comes from a serial shift-add multiplier:
    // the geometry is quasi-static, so K settles within ~40 clocks of a
    // register write and no multiply (and no DSP) is needed. In a YUV LIMITED
    // build the step is scaled once by 3505/4096, the y_to_limited slope, and
    // the ramp sits on limited black, so it runs 64..940 at 10 bits with no
    // per-pixel luma map. That is why PAT_SMPTE is NOT in limit_luma_now: an
    // SMPTE beat mixes palette codes, already in range, with ramp pixels.
    generate if (EN_SMPTE) begin : g_smpte
        // Clamp a width to [NPPC, 0xFFFF]. The input is signed (21 bits): the
        // 5c/6 remainder goes negative when p is too large for c.
        function [15:0] sm_clamp;
            input [20:0] v;
            sm_clamp = v[20]                  ? NPPC[15:0] :
                       (|v[19:16])            ? 16'hFFFF   :
                       (v[15:0] < NPPC[15:0]) ? NPPC[15:0] : v[15:0];
        endfunction
        // ceil(step * 3505 / 4096) as shifts and adds (see y_to_limited).
        // Rounded up, like the host's step, so the limited ramp reaches
        // white; the SM_VMAX clip absorbs the overshoot.
        function [15:0] sm_lim_step;
            input [15:0] st;
            reg [27:0] t, prod;
            begin
                t    = {12'h0, st};
                prod = (t << 11) + (t << 10) + (t << 8) + (t << 7) +
                       (t << 5)  + (t << 4)  + t + 28'hFFF;
                sm_lim_step = prod[27:12];
            end
        endfunction

        // Quasi-static geometry, registered. The derived widths settle a few
        // clocks after w_c / w_p (5c/6 is staged: it is the longest), K a
        // few dozen after that. The row heights take one clock, like
        // img_height_eff, since a frame can load them as soon as it starts.
        reg [15:0] w_d, w_c, w_p, w_e, w_f, w_g;   // segment widths
        reg [17:0] g_c3h;                           // 3c - c/2
        reg [18:0] g_p5;                            // 5p
        reg [20:0] g_raw;                           // 3c - c/2 - 5p, signed
        reg [15:0] a_c, a_e, a_f, a_g, a_p;        // the same, minus NPPC
        reg [15:0] h_1, h_23;                       // row heights, lines
        reg [15:0] rs;                              // ramp step, build scale
        reg [16:0] b2;                              // ramp start x = d + c
        wire [15:0] rs_lim = sm_lim_step(cfg_smpte_ramp_step);
        wire [15:0] h_in = (cfg_smpte_row_h == 16'h0) ? 16'h1 : cfg_smpte_row_h;
        wire [18:0] h_7  = {h_in, 3'b0} - {3'h0, h_in};   // 7h, no DSP
        always @(posedge aclk) begin
            if (!aresetn) begin
                w_d <= NPPC[15:0]; w_c <= NPPC[15:0]; w_p <= NPPC[15:0];
                w_e <= NPPC[15:0]; w_f <= NPPC[15:0]; w_g <= NPPC[15:0];
                a_c <= 16'h0; a_e <= 16'h0; a_f <= 16'h0;
                a_g <= 16'h0; a_p <= 16'h0;
                h_1 <= 16'd7; h_23 <= 16'd1;
                rs  <= 16'h0; b2  <= 17'h0;
                g_c3h <= 18'h0; g_p5 <= 19'h0; g_raw <= 21'h0;
            end else begin
                w_d  <= sm_clamp({5'h0, cfg_smpte_side_d});
                w_c  <= sm_clamp({5'h0, cfg_smpte_bar_c});
                w_p  <= sm_clamp({5'h0, cfg_smpte_pluge_p});
                w_e  <= sm_clamp({5'h0, w_c} + {6'h0, w_c[15:1]});
                w_f  <= sm_clamp({4'h0, w_c, 1'b0});
                g_c3h <= {1'b0, w_c, 1'b0} + {2'h0, w_c} - {3'h0, w_c[15:1]};
                g_p5  <= {1'b0, w_p, 2'b0} + {3'h0, w_p};
                g_raw <= {3'h0, g_c3h} - {2'h0, g_p5};
                w_g   <= sm_clamp(g_raw);
                a_c  <= w_c - NPPC[15:0];
                a_e  <= w_e - NPPC[15:0];
                a_f  <= w_f - NPPC[15:0];
                a_g  <= w_g - NPPC[15:0];
                a_p  <= w_p - NPPC[15:0];
                h_23 <= h_in;
                h_1  <= (|h_7[18:16]) ? 16'hFFFF : h_7[15:0];
                rs   <= YUV_LIMITED_BUILD ? rs_lim : cfg_smpte_ramp_step;
                b2   <= {1'b0, w_d} + {1'b0, w_c};
            end
        end
        localparam [15:0] A_INF = 16'hFFFF - NPPC[15:0];  // last segment

        // K = b2 * rs mod 2^24, one bit of b2 per clock, restarting forever.
        reg [4:0]  mk_n;
        reg [16:0] mk_b;
        reg [23:0] mk_a, mk_acc, sm_k;
        wire [23:0] mk_sum = mk_acc + (mk_b[0] ? mk_a : 24'h0);
        always @(posedge aclk) begin
            if (!aresetn) begin
                mk_n <= 5'd0; mk_b <= 17'h0; mk_a <= 24'h0;
                mk_acc <= 24'h0; sm_k <= 24'h0;
            end else if (mk_n == 5'd0) begin
                mk_b   <= b2;
                mk_a   <= {8'h0, rs};
                mk_acc <= 24'h0;
                mk_n   <= 5'd1;
            end else begin
                mk_b <= mk_b >> 1;
                mk_a <= mk_a << 1;
                if (mk_n == 5'd17) begin
                    sm_k <= mk_sum;
                    mk_n <= 5'd0;
                end else begin
                    mk_acc <= mk_sum;
                    mk_n   <= mk_n + 5'd1;
                end
            end
        end

        // ---- row and segment walkers ----
        // sm_s is lane 0's segment and sm_r the pixels left in it, counting
        // lane 0; sm_row / sm_rl do the same once per line.
        //
        // Timing: the per-lane colour feeds the pattern mux, so nothing on
        // the output side is computed from the walker. Everything a lane
        // needs is registered: its "in segment sm_s + 1" flag (nx), the
        // colours of segments sm_s and sm_s + 1 (shared by all lanes) and its
        // ramp value. The flags' next state uses only small compares, on
        // sm_r and on 4-bit saturated copies of the widths, never the 16-bit
        // sum the walker computes: only lanes 0..NPPC-1 (< 8) are compared,
        // so any count of 16 or more can saturate.
        reg [1:0]  sm_row;
        reg [15:0] sm_rl;       // lines left in this row, counting this one
        reg [3:0]  sm_s;
        reg [15:0] sm_r;        // pixels left in segment sm_s, counting lane 0
        wire [3:0] s_inc = sm_s + 4'd1;
        reg [3:0]  as_c, as_e, as_f, as_g, as_p;    // min(a_*, 15)
        always @(posedge aclk) begin
            as_c <= (|a_c[15:4]) ? 4'hF : a_c[3:0];
            as_e <= (|a_e[15:4]) ? 4'hF : a_e[3:0];
            as_f <= (|a_f[15:4]) ? 4'hF : a_f[3:0];
            as_g <= (|a_g[15:4]) ? 4'hF : a_g[3:0];
            as_p <= (|a_p[15:4]) ? 4'hF : a_p[3:0];
        end
        reg [15:0] a_next;      // width of segment s_inc, minus NPPC
        reg [3:0]  as_next;     // the same, saturated at 15
        always @* begin
            if (sm_row == 2'd3) begin
                case (s_inc)
                    4'd1:                         begin a_next = a_e;   as_next = as_e; end
                    4'd2:                         begin a_next = a_f;   as_next = as_f; end
                    4'd3:                         begin a_next = a_g;   as_next = as_g; end
                    4'd4, 4'd5, 4'd6, 4'd7, 4'd8: begin a_next = a_p;   as_next = as_p; end
                    4'd9:                         begin a_next = a_c;   as_next = as_c; end
                    default:                      begin a_next = A_INF; as_next = 4'hF; end
                endcase
            end else if (s_inc <= 4'd7) begin
                a_next = a_c;   as_next = as_c;
            end else begin
                a_next = A_INF; as_next = 4'hF;
            end
        end

        // The next segment starts inside this beat (or at the next one) when
        // sm_r <= NPPC; the new count is then sm_r + width - NPPC >= 1.
        wire line_start = !aresetn || frame_init || (source_advance && last_x);
        wire r_big      = (sm_r > NPPC[15:0]);
        reg  [1:0] row_n;
        reg  [3:0] s_n;
        always @* begin
            row_n = sm_row;
            if (!aresetn || frame_init)
                row_n = 2'd0;
            else if (source_advance && last_x) begin
                if (last_y)
                    row_n = 2'd0;
                else if (sm_row != 2'd3 && sm_rl == 16'h1)
                    row_n = sm_row + 2'd1;
            end
            s_n = sm_s;
            if (line_start)
                s_n = 4'h0;
            else if (source_advance && !r_big)
                s_n = s_inc;
        end
        always @(posedge aclk) begin
            sm_row <= row_n;
            sm_s   <= s_n;
            if (!aresetn || frame_init)
                sm_rl <= h_1;
            else if (source_advance && last_x) begin
                if (last_y)
                    sm_rl <= h_1;
                else if (sm_row != 2'd3)
                    sm_rl <= (sm_rl == 16'h1) ? h_23 : sm_rl - 16'h1;
            end
            if (line_start)
                sm_r <= w_d;
            else if (source_advance)
                sm_r <= r_big ? sm_r - NPPC[15:0] : sm_r + a_next;
        end

        // Colours of segments sm_s and sm_s + 1 in row sm_row, as
        // {is_ramp, palette entry}. Every value they can take next is a
        // lookup of the current registers, so last_x and friends (deep
        // compares in the timing engine) only drive the final select.
        function [36:0] sm_color;
            input [1:0] row;
            input [3:0] seg;
            reg   [4:0] ci;
            begin
                ci       = SM_MAP[5*{row, seg} +: 5];
                sm_color = {ci == SM_RAMP, SM_PAL[36*ci +: 36]};
            end
        endfunction
        wire [1:0]  row_p1 = sm_row + 2'd1;
        wire [3:0]  s_inc2 = sm_s + 4'd2;
        wire [36:0] k_c0 = sm_color(2'd0,   4'd0);   // first row, line start
        wire [36:0] k_x0 = sm_color(2'd0,   4'd1);
        wire [36:0] k_cs = sm_color(sm_row, 4'd0);   // same row, line start
        wire [36:0] k_xs = sm_color(sm_row, 4'd1);
        wire [36:0] k_cr = sm_color(row_p1, 4'd0);   // next row, line start
        wire [36:0] k_xr = sm_color(row_p1, 4'd1);
        wire [36:0] k_x2 = sm_color(sm_row, s_inc2); // segment sm_s + 2
        reg  [36:0] col_c, col_x;
        always @(posedge aclk) begin
            if (!aresetn || frame_init) begin
                col_c <= k_c0;
                col_x <= k_x0;
            end else if (source_advance && last_x) begin
                if (last_y) begin
                    col_c <= k_c0;
                    col_x <= k_x0;
                end else if (sm_row != 2'd3 && sm_rl == 16'h1) begin
                    col_c <= k_cr;
                    col_x <= k_xr;
                end else begin
                    col_c <= k_cs;
                    col_x <= k_xs;
                end
            end else if (source_advance && !r_big) begin
                col_c <= col_x;
                col_x <= k_x2;
            end
        end
        wire        rmp_c = col_c[36];
        wire        rmp_x = col_x[36];
        wire [35:0] pal_c = col_c[35:0];
        wire [35:0] pal_x = col_x[35:0];

        // ramp step per lane offset: rmul[m] = m * rs
        wire [23:0] rmul [0:NPPC] /* verilator split_var */;
        assign rmul[0] = 24'h0;
        genvar sm_m;
        for (sm_m = 1; sm_m <= NPPC; sm_m = sm_m + 1) begin : g_sm_rmul
            if (NPPC > 1) begin : g_q
                reg [19:0] q;
                always @(posedge aclk) q <= mul_small(rs, sm_m);
                assign rmul[sm_m] = {4'h0, q};
            end else begin : g_c
                assign rmul[sm_m] = {8'h0, rs};
            end
        end
        localparam [11:0] SM_VMAX = YUV_LIMITED_BUILD ? 12'd3504 : 12'hFFF;
        // A ramp accumulator value as the output code: clip at the range's
        // white, then put it on the range's black.
        function [11:0] sm_ramp_val;
            input [23:0] q;
            reg   [11:0] v;
            begin
                v = (|q[23:20]) ? 12'hFFF : q[19:8];
                // Constant false outside a LIMITED build (SM_VMAX = 0xFFF).
                /* verilator lint_off CMPCONST */
                sm_ramp_val = Y_BLACK_LIM + ((v > SM_VMAX) ? SM_VMAX : v);
                /* verilator lint_on CMPCONST */
            end
        endfunction

        // ---- per lane ----
        genvar sl;
        for (sl = 0; sl < NPPC; sl = sl + 1) begin : g_sm_lane
            // nx: sm_r <= sl, i.e. this lane is past the end of segment sm_s.
            reg         wd_le;  // w_d <= sl: the flag at the start of a line
            reg         nx;
            wire [4:0]  bsum   = {1'b0, sm_r[3:0]} + {1'b0, as_next};
            wire        fl_big = (sm_r <= sl + NPPC);   // sm_r - NPPC <= sl
            wire        fl_bnd = (bsum <= sl);          // sm_r + a_next <= sl
            wire        nx_n   = line_start      ? wd_le :
                                 !source_advance ? nx    :
                                 r_big           ? fl_big : fl_bnd;
            // Ramp, (x - (d + c)) * step for this lane's pixel, accumulated
            // like HGRAD. The output value is registered, from candidates
            // for a line start (quasi-static, so registered too) and for an
            // advance, so the line-start select comes last.
            reg  [23:0] ql;
            reg  [11:0] rv, rv_st;
            wire [23:0] ql_st = rmul[sl] - sm_k;
            wire [23:0] ql_ad = ql + rmul[NPPC];
            wire [11:0] rv_ad = sm_ramp_val(ql_ad);
            wire [11:0] rv_s  = sm_ramp_val(ql_st);
            always @(posedge aclk) begin
                wd_le <= (w_d <= sl);
                nx    <= nx_n;
                rv_st <= rv_s;
                if (line_start) begin
                    ql <= ql_st;
                    rv <= rv_st;
                end else if (source_advance) begin
                    ql <= ql_ad;
                    rv <= rv_ad;
                end
            end
            wire [11:0] rvc = (OUTPUT_MODE == `VTPGZ_MODE_YUV) ? 12'h800 : rv;
            assign sm_c0_bus[12*sl +: 12] = nx ? (rmp_x ? rv  : pal_x[35:24])
                                               : (rmp_c ? rv  : pal_c[35:24]);
            assign sm_c1_bus[12*sl +: 12] = nx ? (rmp_x ? rvc : pal_x[23:12])
                                               : (rmp_c ? rvc : pal_c[23:12]);
            assign sm_c2_bus[12*sl +: 12] = nx ? (rmp_x ? rvc : pal_x[11:0])
                                               : (rmp_c ? rvc : pal_c[11:0]);
        end
    end else begin : g_smpte_off
        // Stripped: the slot still exists and must read as black.
        assign sm_c0_bus = {NPPC{BLACK_C0}};
        assign sm_c1_bus = {NPPC{BLACK_C12}};
        assign sm_c2_bus = {NPPC{BLACK_C12}};
    end endgenerate
    assign sm_c0 = sm_c0_bus[11:0];   // lane 0
    assign sm_c1 = sm_c1_bus[11:0];
    assign sm_c2 = sm_c2_bus[11:0];


    // ---- Horizontal gradient ----
    // Q16.16 accumulator: increments by cfg_hg_step (Q12.16 codes) per
    // pixel, resets at start of line; the output is the integer part,
    // saturated to 12 bits. Host computes step = ceil((0xFFF << 16) /
    // (width - 1)), written once per resolution change: the 16 fraction
    // bits keep every pixel within one code of the ideal ramp at any
    // 16-bit width, and rounding up makes the last pixel land on 0xFFF.
    generate if (EN_HGRAD) begin : g_hgrad
        reg [31:0] hg_acc;  // 16 int (12 out + 4 guard) + 16 frac
        // Once the base passes 0xFFF it holds, so a large step saturates
        // the rest of the line instead of wrapping the accumulator back to
        // black. Below 2^28, base + NPPC*step (step < 2^28, NPPC <= 8)
        // cannot overflow 32 bits.
        wire hg_sat = |hg_acc[31:28];
        // Per-lane accumulator chain: lane gl sees hg_acc + gl*step. The base
        // advances by NPPC*step per beat; at NPPC==1 this is one +step and is
        // identical to the original.
        wire [31:0] hga_l [0:NPPC] /* verilator split_var */;
        assign hga_l[0] = hg_acc;
        genvar hgl;
        for (hgl = 0; hgl < NPPC; hgl = hgl + 1) begin : g_hg_chain
            if (NPPC > 1) begin : g_q
                // Lane hgl+1 = hg_acc + (hgl+1)*step, one adder from hg_acc.
                reg [30:0] smul;
                always @(posedge aclk) smul <= mul_step(cfg_hg_step, hgl + 1);
                assign hga_l[hgl+1] = hg_acc + {1'b0, smul};
            end else begin : g_c
                assign hga_l[hgl+1] = hga_l[hgl] + {4'h0, cfg_hg_step};
            end
            // Saturate each lane to 12 bits. A lane past a saturated base
            // reads white too: the base stops there (below), so its own
            // sum could exceed 32 bits.
            assign hg_bus[12*hgl +: 12] =
                (hg_sat | (|hga_l[hgl][31:28])) ? 12'hFFF : hga_l[hgl][27:16];
        end
        always @(posedge aclk) begin
            if (!aresetn || frame_init) hg_acc <= 32'h0;
            else if (source_advance) begin
                // Clear at last_x of the prior line (not x==0 of this one)
                // so the next line's pixel 0 reads acc=0 combinationally.
                // x==0 fires too late: the value latched at x=0's NBA only
                // takes effect at x=1, leaving hg_acc carrying ~1279*step
                // from the previous line and producing a bright artifact
                // at col 0 of every row.
                if (last_x)       hg_acc <= 32'h0;
                else if (!hg_sat) hg_acc <= hga_l[NPPC];
            end
        end
        // Saturate to 12 bits (lane 0)
        assign hg_val = hg_bus[11:0];
    end else begin : g_hgrad_off
        assign hg_val = 12'h000;
        assign hg_bus = {(12*NPPC){1'b0}};
    end endgenerate

    // ---- Vertical gradient ----
    // Increments by cfg_vg_step (Q12.16, as hgrad) per line.
    generate if (EN_VGRAD) begin : g_vgrad
        reg [31:0] vg_acc;
        always @(posedge aclk) begin
            if (!aresetn || frame_init) vg_acc <= 32'h0;
            else if (source_advance) begin
                // Reset on the frame's last beat, not on pix_sof (see the
                // image pattern's acc_y): the next frame's first beat then
                // reads line 0's value, and a one-beat line still advances.
                if (end_of_frame)         vg_acc <= 32'h0;
                // Holds once past 0xFFF (see g_hgrad), so it never wraps.
                else if (last_x && !(|vg_acc[31:28]))
                                          vg_acc <= vg_acc + {4'h0, cfg_vg_step};
            end
        end
        // vg_acc only changes per LINE, so every lane in a beat shares the
        // same value -- replicate it across the bus.
        assign vg_val = (|vg_acc[31:28]) ? 12'hFFF : vg_acc[27:16];
        genvar vgl;
        for (vgl = 0; vgl < NPPC; vgl = vgl + 1) begin : g_vg_lane
            assign vg_bus[12*vgl +: 12] = vg_val;
        end
    end else begin : g_vgrad_off
        assign vg_val = 12'h000;
        assign vg_bus = {(12*NPPC){1'b0}};
    end endgenerate

    // ---- Checkerboard ----
    // Two wrap-counters (one X per pixel, one Y per line) toggle a sel bit
    // each time they reach cfg_checker_size. No divider, no modulo.
    generate if (EN_CHECKER) begin : g_checker
        wire [15:0] chk_size_eff = (cfg_checker_size == 16'h0) ? 16'h1 : cfg_checker_size;
        // Down-counter + parallel thresholds (see g_colorbar): chk_left is
        // the count of pixels left in the current cell including lane 0's
        // pixel; lane l's select is the base select XORed with the parity of
        // thresholds chk_left + m*size <= l. One adder from the state
        // register per threshold, no per-lane chain.
        reg  [15:0] chk_left;
        reg         chk_sel_x, chk_sel_y;
        reg  [15:0] chk_y_cnt;

        wire [19:0] cwmul [0:NPPC] /* verilator split_var */;
        assign cwmul[0] = 20'h0;
        genvar km;
        for (km = 1; km <= NPPC; km = km + 1) begin : g_chk_wmul
            if (NPPC > 1) begin : g_q
                reg [19:0] q;
                always @(posedge aclk) q <= mul_small(chk_size_eff, km);
                assign cwmul[km] = q;
            end else begin : g_c
                assign cwmul[km] = cwmul[km-1] + {4'h0, chk_size_eff};
            end
        end
        wire [19:0] cthr [0:NPPC-1] /* verilator split_var */;
        wire [3:0]  csel;
        // NPPC>1: clamped thresholds and the next count for each wrap count
        // (see clamp16 / mul_small). NPPC==1 keeps the full-width form.
        // coverage_off: constant 0 at NPPC==1, the coverage build.
        // verilator coverage_off
        wire [15:0] chk_next;
        // verilator coverage_on
        if (NPPC > 1) begin : g_chk_fast
            wire [5:0] st_sat = clamp16({4'h0, chk_left});
            genvar fm;
            for (fm = 0; fm < NPPC; fm = fm + 1) begin : g_thr
                reg [5:0] mw;
                always @(posedge aclk) mw <= clamp16(mul_small(chk_size_eff, fm));
                assign cthr[fm] = {14'h0, st_sat + mw};
            end
            // Candidate for each wrap count m: m*size - NPPC, plus
            // chk_left when CNT_ADD_FIRST (see g_colorbar).
            wire [16*(NPPC+1)-1:0] nxt_flat;
            for (fm = 0; fm <= NPPC; fm = fm + 1) begin : g_adj
                reg [15:0] adj;
                always @(posedge aclk)
                    adj <= mul_small(chk_size_eff, fm) - NPPC[15:0];
                if (CNT_ADD_FIRST) begin : g_first
                    assign nxt_flat[16*fm +: 16] = chk_left + adj;
                end else begin : g_last
                    assign nxt_flat[16*fm +: 16] = adj;
                end
            end
            if (CNT_ADD_FIRST) begin : g_first
                assign chk_next = nxt_flat[16*csel +: 16];
            end else begin : g_last
                assign chk_next = chk_left + nxt_flat[16*csel +: 16];
            end
        end else begin : g_chk_full
            genvar kt;
            for (kt = 0; kt < NPPC; kt = kt + 1) begin : g_chk_thr
                assign cthr[kt] = {4'h0, chk_left} + cwmul[kt];
            end
            assign chk_next = 16'h0;  // unused at NPPC==1
        end
        wire [NPPC-1:0] cwr_hit;
        genvar kw;
        for (kw = 0; kw < NPPC; kw = kw + 1) begin : g_chk_wrap
            assign cwr_hit[kw] =
                (cthr[kw][19:4] == 16'h0) && (cthr[kw][3:0] <= NPPC[3:0]);
        end
        integer kc;
        reg [3:0] cwraps;
        always @* begin
            cwraps = 4'h0;
            for (kc = 0; kc < NPPC; kc = kc + 1)
                cwraps = cwraps + {3'h0, cwr_hit[kc]};
        end

        genvar gl;
        for (gl = 0; gl < NPPC; gl = gl + 1) begin : g_chk_chain
            wire [NPPC-1:0] q_hit;
            genvar kq;
            for (kq = 0; kq < NPPC; kq = kq + 1) begin : g_chk_q
                // At NPPC==8 the top lane's gl[2:0]==7 makes cthr[2:0]<=7 a
                // tautology (CMPCONST); intended (lane 7 may be 7 cells ahead).
                /* verilator lint_off CMPCONST */
                assign q_hit[kq] =
                    (cthr[kq][19:3] == 17'h0) && (cthr[kq][2:0] <= gl[2:0]);
                /* verilator lint_on CMPCONST */
            end
            wire sel_l = chk_sel_x ^ (^q_hit);
            assign chk_v_bus[12*gl +: 12] =
                (sel_l ^ chk_sel_y) ? 12'hFFF : 12'h000;
        end

        // Flat packed mirror of cwmul for the dynamically-indexed read below
        // (split_var arrays may only be indexed by elaboration constants).
        wire [20*(NPPC+1)-1:0] cwmul_flat;
        genvar kf;
        for (kf = 0; kf <= NPPC; kf = kf + 1) begin : g_chk_flat
            assign cwmul_flat[20*kf +: 20] = cwmul[kf];
        end
        assign csel = (cwraps > NPPC[3:0]) ? NPPC[3:0] : cwraps;
        wire [19:0] cwrap_add = cwmul_flat[20*csel +: 20];
        always @(posedge aclk) begin
            if (!aresetn || frame_init) begin
                chk_left  <= chk_size_eff;
                chk_y_cnt <= 16'h0;
                chk_sel_x <= 1'b0;
                chk_sel_y <= 1'b0;
            end else if (source_advance) begin
                // X axis -- anchor reset on last_x of the previous line
                // (same reasoning as colorbar / hgrad).
                if (last_x) begin
                    chk_left  <= chk_size_eff;
                    chk_sel_x <= 1'b0;
                end else begin
                    chk_left  <= (NPPC > 1) ? chk_next
                                            : chk_left + cwrap_add[15:0] - NPPC[15:0];
                    chk_sel_x <= chk_sel_x ^ (^cwr_hit);
                end
                // Y axis (per-line) -- unchanged by NPPC. Reset on the
                // frame's last beat, as vgrad.
                if (end_of_frame) begin
                    chk_y_cnt <= 16'h0;
                    chk_sel_y <= 1'b0;
                end else if (last_x) begin
                    if (chk_y_cnt + 16'h1 >= chk_size_eff) begin
                        chk_y_cnt <= 16'h0;
                        chk_sel_y <= ~chk_sel_y;
                    end else begin
                        chk_y_cnt <= chk_y_cnt + 16'h1;
                    end
                end
            end
        end
        assign chk_v = chk_v_bus[11:0];   // lane 0
    end else begin : g_checker_off
        assign chk_v     = 12'h000;
        assign chk_v_bus = {(12*NPPC){1'b0}};
    end endgenerate

    // ---- Solid color from register ----
    generate if (EN_SOLID) begin : g_solid
        assign solid_r = {cfg_solid_color[23:16], 4'h0};
        assign solid_g = {cfg_solid_color[15:8],  4'h0};
        assign solid_b = {cfg_solid_color[7:0],   4'h0};
    end else begin : g_solid_off
        assign solid_r = BLACK_C0;
        assign solid_g = BLACK_C12;
        assign solid_b = BLACK_C12;
    end endgenerate

    // ---- Moving box (bouncing overlay) ----
    // The box is a POST-MUX overlay, not a standalone pattern. When
    // EN_MOVING_BOX=1, the box_in region is drawn with cfg_box_color on
    // top of whatever pattern is active (colorbar, gradient, checker...).
    // To get "box on a solid background", just select PAT_SOLID.
    //
    // The box state is reset on frame_init so each fresh enable starts
    // with the box at (0,0). This matches the Python model which
    // constructs a fresh VtpgzRegs per render_frame call.
    wire box_in;                       // lane 0 (== box_in_bus[0])
    wire [NPPC-1:0] box_in_bus;        // per-lane box-region membership
    generate if (EN_MOVING_BOX) begin : g_box
        reg [15:0] box_x;
        reg [15:0] box_y;
        reg        box_dir_x;
        reg        box_dir_y;
        // Pre-compute the wrap / reflect thresholds from the slow cfg_*
        // registers so the end-of-frame update collapses to
        //    box_x >= box_x_wrap_thr
        // instead of chaining two 16-bit adders (box_x+box_width+box_dx)
        // into a compare against cfg_img_width, which was the critical
        // path. cfg_* are written by the host before cfg_enable and are
        // stable across a frame, so a 1-cycle registration delay is
        // harmless. Reset values are conservative; the registered thresholds
        // are refreshed before any normal end-of-frame box update.
        reg [15:0] box_x_wrap_thr;
        reg [15:0] box_y_wrap_thr;
        reg [15:0] box_x_reflect;
        reg [15:0] box_y_reflect;
        always @(posedge aclk) begin
            if (!aresetn) begin
                box_x_wrap_thr <= 16'h0;
                box_y_wrap_thr <= 16'h0;
                box_x_reflect  <= 16'h0;
                box_y_reflect  <= 16'h0;
            end else begin
                box_x_wrap_thr <= (box_max_x > cfg_box_dx) ? (box_max_x - cfg_box_dx) : 16'h0;
                box_y_wrap_thr <= (box_max_y > cfg_box_dy) ? (box_max_y - cfg_box_dy) : 16'h0;
                box_x_reflect  <= (box_max_x == 16'h0) ? 16'h0 : (box_max_x - 16'h1);
                box_y_reflect  <= (box_max_y == 16'h0) ? 16'h0 : (box_max_y - 16'h1);
            end
        end
        always @(posedge aclk) begin
            if (!aresetn || frame_init) begin
                box_x     <= 16'h0;
                box_y     <= 16'h0;
                box_dir_x <= 1'b0;
                box_dir_y <= 1'b0;
            end else if (cfg_enable && active && source_advance && end_of_frame) begin
                if (box_dir_x == 1'b0) begin
                    if (box_x >= box_x_wrap_thr) begin
                        box_dir_x <= 1'b1;
                        box_x     <= box_x_reflect;
                    end else begin
                        box_x <= box_x + cfg_box_dx;
                    end
                end else begin
                    if (box_x < cfg_box_dx) begin
                        box_dir_x <= 1'b0;
                        box_x     <= 16'h0;
                    end else begin
                        box_x <= box_x - cfg_box_dx;
                    end
                end
                if (box_dir_y == 1'b0) begin
                    if (box_y >= box_y_wrap_thr) begin
                        box_dir_y <= 1'b1;
                        box_y     <= box_y_reflect;
                    end else begin
                        box_y <= box_y + cfg_box_dy;
                    end
                end else begin
                    if (box_y < cfg_box_dy) begin
                        box_dir_y <= 1'b0;
                        box_y     <= 16'h0;
                    end else begin
                        box_y <= box_y - cfg_box_dy;
                    end
                end
            end
        end
        // Per-lane box membership: lane gl tests column (x+gl). The y test is
        // common to all lanes in a beat. At NPPC==1 lane 0 is exactly the
        // original expression.
        wire box_in_y = (y >= box_y) && (y < box_y + box_height_eff);
        genvar gbl;
        for (gbl = 0; gbl < NPPC; gbl = gbl + 1) begin : g_box_lane
            wire [15:0] xl = x + gbl[15:0];
            assign box_in_bus[gbl] = (xl >= box_x) && (xl < box_x + box_width_eff) &&
                                     box_in_y;
        end
        assign box_in = box_in_bus[0];
    end else begin : g_box_off
        assign box_in     = 1'b0;
        assign box_in_bus = {NPPC{1'b0}};
    end endgenerate

    // ---- Grid / crosshatch ----
    // Wrap-counters per axis, "on grid" when counter is at zero.
    generate if (EN_GRID) begin : g_grid
        wire [15:0] grid_eff = (cfg_grid_spacing == 16'h0) ? 16'h1 : cfg_grid_spacing;
        // g_nc = lanes until the next on-column pixel (0 = lane 0 is on a
        // column). Lane l is on a column iff some threshold g_nc + m*spacing
        // equals l -- parallel equality tests one adder from the state
        // register, replacing the per-lane chained wrap recurrence.
        reg  [15:0] g_nc;
        reg  [15:0] gy_cnt;

        wire [19:0] gwmul [0:NPPC] /* verilator split_var */;
        assign gwmul[0] = 20'h0;
        genvar gm;
        for (gm = 1; gm <= NPPC; gm = gm + 1) begin : g_grid_wmul
            if (NPPC > 1) begin : g_q
                reg [19:0] q;
                always @(posedge aclk) q <= mul_small(grid_eff, gm);
                assign gwmul[gm] = q;
            end else begin : g_c
                assign gwmul[gm] = gwmul[gm-1] + {4'h0, grid_eff};
            end
        end
        wire [19:0] gthr [0:NPPC-1] /* verilator split_var */;
        wire [3:0]  gsel;
        // NPPC>1: clamped thresholds and the next count for each wrap count
        // (see clamp16 / mul_small). NPPC==1 keeps the full-width form.
        // coverage_off: constant 0 at NPPC==1, the coverage build.
        // verilator coverage_off
        wire [15:0] grid_next;
        // verilator coverage_on
        if (NPPC > 1) begin : g_grid_fast
            wire [5:0] st_sat = clamp16({4'h0, g_nc});
            genvar fm;
            for (fm = 0; fm < NPPC; fm = fm + 1) begin : g_thr
                reg [5:0] mw;
                always @(posedge aclk) mw <= clamp16(mul_small(grid_eff, fm));
                assign gthr[fm] = {14'h0, st_sat + mw};
            end
            // Candidate for each wrap count m: m*spacing - NPPC, plus g_nc
            // when CNT_ADD_FIRST (see g_colorbar).
            wire [16*(NPPC+1)-1:0] nxt_flat;
            for (fm = 0; fm <= NPPC; fm = fm + 1) begin : g_adj
                reg [15:0] adj;
                always @(posedge aclk)
                    adj <= mul_small(grid_eff, fm) - NPPC[15:0];
                if (CNT_ADD_FIRST) begin : g_first
                    assign nxt_flat[16*fm +: 16] = g_nc + adj;
                end else begin : g_last
                    assign nxt_flat[16*fm +: 16] = adj;
                end
            end
            if (CNT_ADD_FIRST) begin : g_first
                assign grid_next = nxt_flat[16*gsel +: 16];
            end else begin : g_last
                assign grid_next = g_nc + nxt_flat[16*gsel +: 16];
            end
        end else begin : g_grid_full
            genvar gt;
            for (gt = 0; gt < NPPC; gt = gt + 1) begin : g_grid_thr
                assign gthr[gt] = {4'h0, g_nc} + gwmul[gt];
            end
            assign grid_next = 16'h0; // unused at NPPC==1
        end
        // Columns consumed this beat: thresholds < NPPC.
        wire [NPPC-1:0] gwr_hit;
        genvar gw;
        for (gw = 0; gw < NPPC; gw = gw + 1) begin : g_grid_wrap
            assign gwr_hit[gw] =
                (gthr[gw][19:4] == 16'h0) && (gthr[gw][3:0] < NPPC[3:0]);
        end
        integer gc;
        reg [3:0] gwraps;
        always @* begin
            gwraps = 4'h0;
            for (gc = 0; gc < NPPC; gc = gc + 1)
                gwraps = gwraps + {3'h0, gwr_hit[gc]};
        end
        // Per-lane on-column: some threshold equals the lane index.
        wire [NPPC-1:0] g_on_col;
        genvar gl;
        for (gl = 0; gl < NPPC; gl = gl + 1) begin : g_grid_chain
            wire [NPPC-1:0] eq_hit;
            genvar gq;
            for (gq = 0; gq < NPPC; gq = gq + 1) begin : g_grid_q
                assign eq_hit[gq] =
                    (gthr[gq][19:3] == 17'h0) && (gthr[gq][2:0] == gl[2:0]);
            end
            assign g_on_col[gl] = |eq_hit;
        end

        // Flat packed mirror of gwmul for the dynamically-indexed read below
        // (split_var arrays may only be indexed by elaboration constants).
        wire [20*(NPPC+1)-1:0] gwmul_flat;
        genvar gf;
        for (gf = 0; gf <= NPPC; gf = gf + 1) begin : g_grid_flat
            assign gwmul_flat[20*gf +: 20] = gwmul[gf];
        end
        assign gsel = (gwraps > NPPC[3:0]) ? NPPC[3:0] : gwraps;
        wire [19:0] gwrap_add = gwmul_flat[20*gsel +: 20];
        always @(posedge aclk) begin
            if (!aresetn || frame_init) begin
                g_nc   <= 16'h0;
                gy_cnt <= 16'h0;
            end else if (source_advance) begin
                if (last_x) g_nc <= 16'h0;
                else        g_nc <= (NPPC > 1) ? grid_next
                                               : g_nc + gwrap_add[15:0] - NPPC[15:0];

                if (end_of_frame)                             gy_cnt <= 16'h0;
                else if (last_x) begin
                    if (gy_cnt + 16'h1 >= grid_eff)          gy_cnt <= 16'h0;
                    else                                      gy_cnt <= gy_cnt + 16'h1;
                end
            end
        end
        // Off-grid background must be {Y=0, Cb=neutral, Cr=neutral} in YUV mode,
        // otherwise the receiver's YCbCr->RGB renders {0,0,0} as ~(0,135,0)
        // green. The other gray-style patterns get the same treatment in the
        // _c1/_c2 helpers below.
        wire [11:0] bg_c1 = (OUTPUT_MODE == `VTPGZ_MODE_YUV) ? 12'h800 : 12'h000;
        wire [11:0] bg_c2 = (OUTPUT_MODE == `VTPGZ_MODE_YUV) ? 12'h800 : 12'h000;
        for (gl = 0; gl < NPPC; gl = gl + 1) begin : g_grid_lane
            wire on_grid_l = g_on_col[gl] || (gy_cnt == 16'h0);
            // Background luma is a constant, so LIMITED costs a constant
            // select here rather than a pass through y_to_limited. On-grid
            // pixels carry cfg_grid_color unscaled, by design.
            assign grid_r_bus[12*gl +: 12] = on_grid_l ? {cfg_grid_color[23:16],4'h0} : Y_BLACK_LIM;
            assign grid_g_bus[12*gl +: 12] = on_grid_l ? {cfg_grid_color[15:8], 4'h0} : bg_c1;
            assign grid_b_bus[12*gl +: 12] = on_grid_l ? {cfg_grid_color[7:0],  4'h0} : bg_c2;
        end
        assign grid_r = grid_r_bus[11:0];   // lane 0
        assign grid_g = grid_g_bus[11:0];
        assign grid_b = grid_b_bus[11:0];
    end else begin : g_grid_off
        // The build's black on every lane (see BLACK_C0).
        assign grid_r = BLACK_C0;
        assign grid_g = BLACK_C12;
        assign grid_b = BLACK_C12;
        assign grid_r_bus = {NPPC{BLACK_C0}};
        assign grid_g_bus = {NPPC{BLACK_C12}};
        assign grid_b_bus = {NPPC{BLACK_C12}};
    end endgenerate

    // ---- Ramp ----
    // Same accumulator approach as hgrad. Reuses cfg_hg_step.
    generate if (EN_RAMP) begin : g_ramp
        reg [31:0] ramp_acc;
        wire ramp_sat = |ramp_acc[31:28];   // holds once saturated (g_hgrad)
        // Per-lane accumulator chain (same structure as hgrad).
        wire [31:0] rmp_l [0:NPPC] /* verilator split_var */;
        assign rmp_l[0] = ramp_acc;
        genvar rml;
        for (rml = 0; rml < NPPC; rml = rml + 1) begin : g_ramp_chain
            if (NPPC > 1) begin : g_q
                // Lane rml+1 = ramp_acc + (rml+1)*step (see g_hgrad).
                reg [30:0] smul;
                always @(posedge aclk) smul <= mul_step(cfg_hg_step, rml + 1);
                assign rmp_l[rml+1] = ramp_acc + {1'b0, smul};
            end else begin : g_c
                assign rmp_l[rml+1] = rmp_l[rml] + {4'h0, cfg_hg_step};
            end
            assign ramp_bus[12*rml +: 12] =
                (ramp_sat | (|rmp_l[rml][31:28])) ? 12'hFFF : rmp_l[rml][27:16];
        end
        always @(posedge aclk) begin
            if (!aresetn || frame_init) ramp_acc <= 32'h0;
            else if (source_advance) begin
                if (last_x)         ramp_acc <= 32'h0;
                else if (!ramp_sat) ramp_acc <= rmp_l[NPPC];
            end
        end
        assign ramp_v = ramp_bus[11:0];
    end else begin : g_ramp_off
        assign ramp_v = 12'h000;
        assign ramp_bus = {(12*NPPC){1'b0}};
    end endgenerate

    // ---- Noise (LFSR-16) ----
    // The LFSR advances one step per pixel and runs continuously across a
    // frame (re-seeded only on frame_init, NOT reset per line). For NPPC>1
    // each lane needs the state N consecutive steps apart, so we leap-ahead
    // by unrolling the single-step feedback NPPC times combinationally: lane
    // gl reads lf_l[gl], and the base register jumps to lf_l[NPPC] each beat.
    // At NPPC==1 this is a single step -- identical to the original.
    generate if (EN_NOISE) begin : g_noise
        reg [15:0] lfsr;
        wire [15:0] lf_l [0:NPPC] /* verilator split_var */;
        assign lf_l[0] = lfsr;
        genvar nl;
        for (nl = 0; nl < NPPC; nl = nl + 1) begin : g_noise_chain
            wire fb_l = lf_l[nl][15] ^ lf_l[nl][13] ^ lf_l[nl][12] ^ lf_l[nl][10];
            assign lf_l[nl+1] = {lf_l[nl][14:0], fb_l};
            assign noise_bus[12*nl +: 12] = lf_l[nl][11:0];
        end
        always @(posedge aclk) begin
            if (!aresetn || frame_init) lfsr <= 16'hACE1;
            else if (source_advance)    lfsr <= lf_l[NPPC];
        end
        assign noise_v = noise_bus[11:0];
    end else begin : g_noise_off
        assign noise_v   = 12'h000;
        assign noise_bus = {(12*NPPC){1'b0}};
    end endgenerate

    // ---- IMAGE (BRAM-baked synth-time image, with optional nearest-
    //      neighbour scaling) ----
    // 24-bit packed RGB888 in inferred block RAM, init via $readmemh.
    // The image is drawn ONCE per frame, centred in the active region,
    // with black padding around it. When IMAGE_OUT_W != IMAGE_W (or
    // IMAGE_OUT_H != IMAGE_H), a per-axis Q16 accumulator nearest-
    // neighbour-scales the source to the output window. Step values are
    // computed at elaboration so the run-time cost is just two adders
    // and two registers.
    generate if (EN_IMAGE) begin : g_image
        // verilator coverage_off
        localparam IMG_LOG2W   = $clog2(IMAGE_W);
        localparam IMG_LOG2H   = $clog2(IMAGE_H);
        localparam IMG_DEPTH   = IMAGE_W * IMAGE_H;
        localparam IMG_ADDR_W  = IMG_LOG2W + IMG_LOG2H;
        // Q16 fractional step per output pixel. ACC_W = IMG_LOG2{W,H} + 16
        // so the integer part is exactly the source index width.
        localparam FRAC_BITS   = 16;
        localparam IMG_X_STEP  = (IMAGE_W * (1 << FRAC_BITS)) / IMAGE_OUT_W;
        localparam IMG_Y_STEP  = (IMAGE_H * (1 << FRAC_BITS)) / IMAGE_OUT_H;
        localparam ACC_X_W     = IMG_LOG2W + FRAC_BITS;
        localparam ACC_Y_W     = IMG_LOG2H + FRAC_BITS;

        // Centred window offsets. Clamped to 0 if the output window is
        // wider/taller than the active region (image truncated, no error).
        wire [15:0] img_x_off = (img_width_eff  > IMAGE_OUT_W)
                              ? ((img_width_eff  - IMAGE_OUT_W) >> 1) : 16'h0;
        wire [15:0] img_y_off = (img_height_eff > IMAGE_OUT_H)
                              ? ((img_height_eff - IMAGE_OUT_H) >> 1) : 16'h0;
        wire in_image_y = (y >= img_y_off) && (y < img_y_off + IMAGE_OUT_H);

        // Y accumulator (shared across lanes -- y is common to a beat). Step
        // at end of each line that lies in the image-y window. Anchor the
        // reset on end_of_frame (one cycle BEFORE the next frame's pix_sof)
        // so cycle (x=0, y=0) reads acc_y=0 combinationally.
        reg [ACC_Y_W-1:0] acc_y;
        always @(posedge aclk) begin
            if (!aresetn || frame_init)               acc_y <= {ACC_Y_W{1'b0}};
            else if (source_advance) begin
                if (end_of_frame)                     acc_y <= {ACC_Y_W{1'b0}};
                else if (last_x && in_image_y)        acc_y <= acc_y + IMG_Y_STEP[ACC_Y_W-1:0];
            end
        end
        wire [IMG_LOG2H-1:0] src_y = acc_y[ACC_Y_W-1 -: IMG_LOG2H];

        if (NPPC == 1) begin : g_img_ppc1
            // ---- NPPC==1: original single-BRAM registered-read path ----
            // Synchronous read maps into the BRAM DOUT register for timing;
            // costs a uniform 1-px horizontal shift (unchanged from before).
            (* ram_style = "block" *)
            reg [23:0] image_mem [0:IMG_DEPTH-1];
            initial begin
                $readmemh(IMAGE_HEX_FILE, image_mem);
            end
            wire in_image = in_image_y &&
                            (x >= img_x_off) && (x < img_x_off + IMAGE_OUT_W);
            reg [ACC_X_W-1:0] acc_x;
            always @(posedge aclk) begin
                if (!aresetn || frame_init)        acc_x <= {ACC_X_W{1'b0}};
                else if (source_advance) begin
                    if (last_x)                    acc_x <= {ACC_X_W{1'b0}};
                    else if (in_image)             acc_x <= acc_x + IMG_X_STEP[ACC_X_W-1:0];
                end
            end
            wire [IMG_LOG2W-1:0] src_x = acc_x[ACC_X_W-1 -: IMG_LOG2W];
            wire [IMG_ADDR_W-1:0] image_addr = {src_y, src_x};
            reg  [23:0] image_word_q;
            reg         in_image_q;
            always @(posedge aclk) begin
                image_word_q <= image_mem[image_addr];
                in_image_q   <= in_image;
            end
            wire [7:0] img_r8 = image_word_q[23:16];
            wire [7:0] img_g8 = image_word_q[15:8];
            wire [7:0] img_b8 = image_word_q[7:0];
            // Outside the image window: the build's black (see BLACK_C0).
            assign image_r = in_image_q ? img_expand(img_r8) : BLACK_C0;
            assign image_g = in_image_q ? img_expand(img_g8) : BLACK_C12;
            assign image_b = in_image_q ? img_expand(img_b8) : BLACK_C12;
            assign image_r_bus = image_r;   // NPPC==1: bus == lane 0
            assign image_g_bus = image_g;
            assign image_b_bus = image_b;
        end else begin : g_img_ppcN
            // ---- NPPC>1: N replicated memories, registered addresses ----
            // Each lane reads its own copy at column (x+lane), so the image
            // is shift-free and matches the reference model exactly (the
            // NPPC==1 registered read's 1-px shift does not apply). Cost is
            // N image copies -- keep IMAGE_W/H modest for high PPC.
            //
            // The lanes' window flags and addresses are worked out a beat
            // ahead, for the position the source steps to next (x/y as the
            // counter above moves them; (0,0) while idle), and registered,
            // so a beat's cycle holds only the memory read and the pattern
            // mux. The window compares use thresholds registered from the
            // offsets (cfg_img_* is set before the frame starts).
            // IMAGE_OUT_W/H have no declared width and may be passed sized
            // (16'd8), so take them as integers before selecting 17 bits.
            localparam integer       OUT_W_I = IMAGE_OUT_W;
            localparam integer       OUT_H_I = IMAGE_OUT_H;
            localparam signed [16:0] OUT_W_S = OUT_W_I[16:0];
            localparam signed [16:0] OUT_H_S = OUT_H_I[16:0];
            wire signed [16:0] x_s = {1'b0, x};
            wire signed [16:0] y_s = {1'b0, y};
            reg  signed [16:0] y_lo1, y_hi1;   // the lines before the window's first row and after its last
            reg                iy_first;       // row 0 in the window
            reg                iy_q;           // the current beat's row in the window
            always @(posedge aclk) begin
                y_lo1    <= $signed({1'b0, img_y_off}) - 17'sd1;
                y_hi1    <= $signed({1'b0, img_y_off}) + OUT_H_S - 17'sd1;
                iy_first <= (img_y_off == 16'h0);
            end

            // The beat's end-of-line flag, kept here a beat ahead (equal to
            // last_x) so the width compare stays out of the lookahead:
            // the next beat is last if the line is one beat wide (it starts
            // a line) or if x is two beats from the end (it does not).
            reg  [15:0] w_last2;                // img_width_eff - 2*NPPC
            reg         w_one;                  // img_width_eff == NPPC
            reg         lx_q;                   // the current beat is last
            always @(posedge aclk) begin
                w_last2 <= img_width_eff - {NPPC[14:0], 1'b0};
                w_one   <= (img_width_eff == NPPC[15:0]);
            end

            // the next beat
            wire nx_zero = !active || lx_q;            // it starts a line
            wire lx_nx   = nx_zero ? w_one : (x == w_last2);
            // y steps a line at a time from the frame's first, so the rows
            // enter the window at one y and leave at another; equality
            // matches keep the carry chains off the path (leaving first).
            wire in_y_nx = !active          ? iy_first
                         : !lx_q            ? iy_q
                         : (y_s == y_hi1)   ? 1'b0
                         : (y_s == y_lo1)   ? 1'b1
                         :                    iy_q;
            /* verilator lint_off UNUSEDSIGNAL */   // the fraction bits
            wire [ACC_Y_W-1:0] acc_y_nx = !active ? {ACC_Y_W{1'b0}}
                                        : (lx_q && iy_q) ? acc_y + IMG_Y_STEP[ACC_Y_W-1:0]
                                        : acc_y;
            /* verilator lint_on UNUSEDSIGNAL */
            wire [IMG_LOG2H-1:0] src_y_nx = acc_y_nx[ACC_Y_W-1 -: IMG_LOG2H];

            reg [ACC_X_W-1:0]  acc_x;   // lane 0's accumulator at the current beat
            reg [NPPC-1:0]     in_q;    // the lanes' window flags, current beat
            wire [NPPC-1:0]    in_nx;
            wire [ACC_X_W-1:0] axc [0:NPPC] /* verilator split_var */;   // current beat
            wire [ACC_X_W-1:0] axn [0:NPPC] /* verilator split_var */;   // next beat
            assign axc[0] = acc_x;
            assign axn[0] = nx_zero ? {ACC_X_W{1'b0}} : axc[NPPC];
            wire upd = !active || source_advance;

            genvar il;
            for (il = 0; il < NPPC; il = il + 1) begin : g_img_lane
                // The next beat's column x+NPPC+il against the window. x
                // steps a beat at a time, so the lane enters the window at
                // one x and leaves at another: the first beat-aligned x
                // whose next column reaches off (x_in) and off+W (x_out),
                // negative (never matched) when that is before the line.
                // Equality matches keep the carry chains off the path. At a
                // line start the column is il.
                localparam integer       AH    = NPPC + il;   // next beat's column - x
                localparam integer       LI    = il;
                localparam integer       AL    = NPPC - 1;
                localparam signed [16:0] AHEAD = AH[16:0];
                localparam signed [16:0] LANE  = LI[16:0];
                localparam signed [16:0] ALN   = AL[16:0];    // round up to a beat
                // The matches against the current x are kept as flags,
                // worked out a beat ahead (x then steps by NPPC, or starts
                // a line at 0), so only a LUT is ahead of the accumulator.
                localparam signed [16:0] STEP  = NPPC[16:0];
                reg signed [16:0] x_in, x_out, x_in_m, x_out_m;
                reg               x_first, in_0, out_0;
                reg               ix_q;                       // in the window's columns
                reg               at_in_q, at_out_q;          // x == x_in, x == x_out
                always @(posedge aclk) begin
                    x_in    <= ($signed({1'b0, img_x_off}) - AHEAD + ALN) & ~ALN;
                    x_out   <= ($signed({1'b0, img_x_off}) + OUT_W_S - AHEAD + ALN) & ~ALN;
                    x_in_m  <= x_in - STEP;
                    x_out_m <= x_out - STEP;
                    in_0    <= (x_in == 17'sd0);
                    out_0   <= (x_out == 17'sd0);
                    x_first <= (LANE >= $signed({1'b0, img_x_off})) &&
                               (LANE <  $signed({1'b0, img_x_off}) + OUT_W_S);
                end
                wire ix_nx = nx_zero  ? x_first
                           : at_out_q ? 1'b0
                           : at_in_q  ? 1'b1
                           :            ix_q;
                always @(posedge aclk) begin
                    if (!aresetn) begin
                        ix_q     <= 1'b0;
                        at_in_q  <= 1'b0;
                        at_out_q <= 1'b0;
                    end else if (upd) begin
                        ix_q     <= ix_nx;
                        at_in_q  <= nx_zero ? in_0  : (x_s == x_in_m);
                        at_out_q <= nx_zero ? out_0 : (x_s == x_out_m);
                    end
                end
                assign in_nx[il] = in_y_nx && ix_nx;
                // Advance the accumulator only across in-window columns, so
                // lane il sees acc = (col - off)*step, i.e. src = model's
                // ((X-off)*step>>16) & (IMAGE_W-1). The column window alone
                // gates it, keeping the row compare off the address path:
                // it starts again each line, and outside the window's rows
                // the lane is black whatever it reads.
                assign axc[il+1] = ix_q  ? (axc[il] + IMG_X_STEP[ACC_X_W-1:0]) : axc[il];
                assign axn[il+1] = ix_nx ? (axn[il] + IMG_X_STEP[ACC_X_W-1:0]) : axn[il];
                // No reset: the BRAM's own address register has none, and
                // the lane shows the image only while in_q (reset) is set.
                reg [IMG_ADDR_W-1:0] addr_q;
                always @(posedge aclk) begin
                    if (upd) addr_q <= {src_y_nx, axn[il][ACC_X_W-1 -: IMG_LOG2W]};
                end
                (* ram_style = "block" *)
                reg [23:0] mem_l [0:IMG_DEPTH-1];
                initial begin
                    $readmemh(IMAGE_HEX_FILE, mem_l);
                end
                reg [23:0] word_l;
                always @* word_l = mem_l[addr_q];
                wire [7:0] r8 = word_l[23:16];
                wire [7:0] g8 = word_l[15:8];
                wire [7:0] b8 = word_l[7:0];
                assign image_r_bus[12*il +: 12] = in_q[il] ? img_expand(r8) : BLACK_C0;
                assign image_g_bus[12*il +: 12] = in_q[il] ? img_expand(g8) : BLACK_C12;
                assign image_b_bus[12*il +: 12] = in_q[il] ? img_expand(b8) : BLACK_C12;
            end
            always @(posedge aclk) begin
                if (!aresetn) begin
                    acc_x <= {ACC_X_W{1'b0}};
                    in_q  <= {NPPC{1'b0}};
                    iy_q  <= 1'b0;
                    lx_q  <= 1'b0;
                end else if (upd) begin
                    acc_x <= axn[0];
                    in_q  <= in_nx;
                    iy_q  <= in_y_nx;
                    lx_q  <= lx_nx;
                end
            end
            assign image_r = image_r_bus[11:0];
            assign image_g = image_g_bus[11:0];
            assign image_b = image_b_bus[11:0];
        end
        // verilator coverage_on
    end else begin : g_image_off
        assign image_r = BLACK_C0;
        assign image_g = BLACK_C12;
        assign image_b = BLACK_C12;
        assign image_r_bus = {NPPC{BLACK_C0}};
        assign image_g_bus = {NPPC{BLACK_C12}};
        assign image_b_bus = {NPPC{BLACK_C12}};
    end endgenerate

    // ---- BOX-image overlay ----
    // Same Q16 scaler as the IMAGE pattern, but the source rectangle is
    // the bouncing box. Source-pixel index runs from 0..BOX_IMAGE_{W,H}-1
    // across the box's current width/height (which are runtime cfg_*
    // values, so the per-pixel step is a runtime register -- host computes
    // cfg_box_img_x_step = (BOX_IMAGE_W << 16) / cfg_box_width whenever
    // the box geometry changes, mirroring how HG_STEP / VG_STEP work).
    // Output is muxed into the pixel mux below at the same point as
    // cfg_box_color; the border (when border_width > 0) still draws on top
    // and remains the solid cfg_box_border_color.
    generate if (EN_BOX_IMAGE && EN_MOVING_BOX) begin : g_box_image
        // verilator coverage_off
        localparam BIMG_LOG2W  = $clog2(BOX_IMAGE_W);
        localparam BIMG_LOG2H  = $clog2(BOX_IMAGE_H);
        localparam BIMG_DEPTH  = BOX_IMAGE_W * BOX_IMAGE_H;
        localparam BIMG_ADDR_W = BIMG_LOG2W + BIMG_LOG2H;
        localparam BIMG_FRAC   = 16;
        localparam BIMG_ACC_X_W = BIMG_LOG2W + BIMG_FRAC;
        localparam BIMG_ACC_Y_W = BIMG_LOG2H + BIMG_FRAC;

        // Y accumulator (shared across lanes). Zero on end_of_frame, step at
        // last_x of each line inside box-y.
        wire bimg_in_y = (y >= g_box.box_y) &&
                         (y <  g_box.box_y + box_height_eff);
        reg [BIMG_ACC_Y_W-1:0] bimg_acc_y;
        always @(posedge aclk) begin
            if (!aresetn || frame_init) bimg_acc_y <= {BIMG_ACC_Y_W{1'b0}};
            else if (source_advance) begin
                if (end_of_frame)                 bimg_acc_y <= {BIMG_ACC_Y_W{1'b0}};
                else if (last_x && bimg_in_y)     bimg_acc_y <= bimg_acc_y +
                                                                cfg_box_img_y_step[BIMG_ACC_Y_W-1:0];
            end
        end
        wire [BIMG_LOG2H-1:0] bimg_src_y = bimg_acc_y[BIMG_ACC_Y_W-1 -: BIMG_LOG2H];

        if (NPPC == 1) begin : g_bimg_ppc1
            // ---- NPPC==1: original single-BRAM registered-read path ----
            (* ram_style = "block" *)
            reg [23:0] box_image_mem [0:BIMG_DEPTH-1];
            initial begin
                $readmemh(BOX_IMAGE_HEX_FILE, box_image_mem);
            end
            wire bimg_in_x = (x >= g_box.box_x) &&
                             (x <  g_box.box_x + box_width_eff);
            reg [BIMG_ACC_X_W-1:0] bimg_acc_x;
            always @(posedge aclk) begin
                if (!aresetn || frame_init) bimg_acc_x <= {BIMG_ACC_X_W{1'b0}};
                else if (source_advance) begin
                    if (last_x)                bimg_acc_x <= {BIMG_ACC_X_W{1'b0}};
                    else if (bimg_in_x)        bimg_acc_x <= bimg_acc_x +
                                                              cfg_box_img_x_step[BIMG_ACC_X_W-1:0];
                end
            end
            wire [BIMG_LOG2W-1:0] bimg_src_x = bimg_acc_x[BIMG_ACC_X_W-1 -: BIMG_LOG2W];
            wire [BIMG_ADDR_W-1:0] bimg_addr = {bimg_src_y, bimg_src_x};
            // Synchronous read (BRAM DOUT reg) -- costs the same uniform 1-px
            // shift as the IMAGE pattern (kept identical to prior releases).
            reg [23:0] bimg_word_q;
            always @(posedge aclk) begin
                bimg_word_q <= box_image_mem[bimg_addr];
            end
            wire [7:0] bimg_r8 = bimg_word_q[23:16];
            wire [7:0] bimg_g8 = bimg_word_q[15:8];
            wire [7:0] bimg_b8 = bimg_word_q[7:0];
            assign box_img_r = img_expand(bimg_r8);
            assign box_img_g = img_expand(bimg_g8);
            assign box_img_b = img_expand(bimg_b8);
            assign box_img_r_bus = box_img_r;
            assign box_img_g_bus = box_img_g;
            assign box_img_b_bus = box_img_b;
        end else begin : g_bimg_ppcN
            // ---- NPPC>1: N replicated memories, combinational shift-free ----
            reg [BIMG_ACC_X_W-1:0] bimg_acc_x;   // base = lane 0 acc at pixel x
            wire [BIMG_ACC_X_W-1:0] bxc [0:NPPC] /* verilator split_var */;
            assign bxc[0] = bimg_acc_x;
            genvar bil;
            for (bil = 0; bil < NPPC; bil = bil + 1) begin : g_bimg_lane
                wire [15:0] xl = x + bil[15:0];
                wire bin_x_l = (xl >= g_box.box_x) &&
                               (xl <  g_box.box_x + box_width_eff);
                assign bxc[bil+1] = bin_x_l ? (bxc[bil] +
                                               cfg_box_img_x_step[BIMG_ACC_X_W-1:0])
                                            : bxc[bil];
                wire [BIMG_LOG2W-1:0] sx_l = bxc[bil][BIMG_ACC_X_W-1 -: BIMG_LOG2W];
                wire [BIMG_ADDR_W-1:0] addr_l = {bimg_src_y, sx_l};
                (* ram_style = "block" *)
                reg [23:0] mem_l [0:BIMG_DEPTH-1];
                initial begin
                    $readmemh(BOX_IMAGE_HEX_FILE, mem_l);
                end
                reg [23:0] word_l;
                always @* word_l = mem_l[addr_l];
                wire [7:0] r8 = word_l[23:16];
                wire [7:0] g8 = word_l[15:8];
                wire [7:0] b8 = word_l[7:0];
                assign box_img_r_bus[12*bil +: 12] = img_expand(r8);
                assign box_img_g_bus[12*bil +: 12] = img_expand(g8);
                assign box_img_b_bus[12*bil +: 12] = img_expand(b8);
            end
            always @(posedge aclk) begin
                if (!aresetn || frame_init) bimg_acc_x <= {BIMG_ACC_X_W{1'b0}};
                else if (source_advance) begin
                    if (last_x) bimg_acc_x <= {BIMG_ACC_X_W{1'b0}};
                    else        bimg_acc_x <= bxc[NPPC];
                end
            end
            assign box_img_r = box_img_r_bus[11:0];
            assign box_img_g = box_img_g_bus[11:0];
            assign box_img_b = box_img_b_bus[11:0];
        end
        // verilator coverage_on
    end else begin : g_box_image_off
        assign box_img_r = 12'h000;
        assign box_img_g = 12'h000;
        assign box_img_b = 12'h000;
        assign box_img_r_bus = {(12*NPPC){1'b0}};
        assign box_img_g_bus = {(12*NPPC){1'b0}};
        assign box_img_b_bus = {(12*NPPC){1'b0}};
    end endgenerate

    // ---------------- pattern mux ----------------
    // Output triple {pix_c0, pix_c1, pix_c2} is in the build-time color
    // space: RGB/RAW modes -> {R,G,B}, YUV mode -> {Y,Cb,Cr}.
    // Grayscale-style patterns map their value to the luma channel and
    // leave chroma at neutral (12'h800 = 0.5 in Q12). Solid/box/grid colors
    // are host-programmed triples and pass through component-by-component
    // regardless of build mode -- the host fills them in the build's space.
    localparam [11:0] CHROMA_NEUTRAL = 12'h800;
    // verilator coverage_off
    wire is_yuv_build = (OUTPUT_MODE == `VTPGZ_MODE_YUV);
    // verilator coverage_on
    // Helpers: gray-to-triple expansion for the build's color space.
    wire [11:0] hg_c1   = is_yuv_build ? CHROMA_NEUTRAL : hg_val;
    wire [11:0] hg_c2   = is_yuv_build ? CHROMA_NEUTRAL : hg_val;
    wire [11:0] vg_c1   = is_yuv_build ? CHROMA_NEUTRAL : vg_val;
    wire [11:0] vg_c2   = is_yuv_build ? CHROMA_NEUTRAL : vg_val;
    wire [11:0] chk_c1  = is_yuv_build ? CHROMA_NEUTRAL : chk_v;
    wire [11:0] chk_c2  = is_yuv_build ? CHROMA_NEUTRAL : chk_v;
    wire [11:0] ramp_c1 = is_yuv_build ? CHROMA_NEUTRAL : ramp_v;
    wire [11:0] ramp_c2 = is_yuv_build ? CHROMA_NEUTRAL : ramp_v;
    wire [11:0] nz_c1   = is_yuv_build ? CHROMA_NEUTRAL : noise_v;
    wire [11:0] nz_c2   = is_yuv_build ? CHROMA_NEUTRAL : noise_v;

    // ---- LIMITED-range luma compression (YUV_RANGE=1 only) ----
    // Maps a full-scale 12-bit luma onto the limited range:
    //
    //     Y_lim = 256 + ((Y * 3505) >> 12)      0 -> 256, 4095 -> 3760
    //
    // Exact at both ends at every BPC, because the pack stage truncates:
    // 256>>2 = 64 and 3760>>2 = 940 at 10 bits, 256>>4 = 16 and 3760>>4 = 235
    // at 8.
    //
    // The scale factor is written out as shifts and adds rather than as a
    // multiply. Vivado 2025.2 infers a DSP48E1 for `yf * 3505` even though
    // one operand is constant, which would make a LIMITED build the only
    // mode in this core that costs a DSP -- measured, not assumed. 3505 is
    // 0xDB1 = bits 11,10,8,7,5,4,0, so the sum below is exactly equal to
    // the multiply for every 12-bit input, and is plain LUT logic in any
    // tool rather than relying on a synthesis attribute being honoured.
    //
    // Applied ONLY to the patterns whose luma is a runtime value -- HGRAD,
    // VGRAD, CHECKER, RAMP and NOISE. The map sits AFTER the stage-1
    // register (see pix_c0_bus): stage 1 latches the raw pattern value and
    // a flag saying whether this beat is one of those five patterns, and the
    // map runs from that register into stage 2, one per lane. Mapping before
    // stage 1 put the pattern generators, their compares and the pattern
    // select in front of the map's adders; after stage 1 the adders start at
    // a register and share the stage with only the box-overlay mux. The
    // pipeline depth is unchanged. In a build that is not YUV+LIMITED the
    // flag is the constant 0 and y_to_limited() is the identity, so none of
    // it exists. It must not touch:
    //   * COLORBAR -- the palette constants are already in range;
    //   * SOLID / GRID line colour / BOX -- raw code values the host writes,
    //     documented as the host's responsibility in a LIMITED build;
    //   * IMAGE / BOX_IMAGE -- in YUV the memories already hold codes in the
    //     build's range, converted at build time by image_to_hex.py --yuv;
    //   * the GRID background, whose luma is the constant 12'h000 and is
    //     handled by a constant select in g_grid rather than this multiply.
    // Chroma is untouched: these patterns emit neutral 0x800, already legal
    // in both ranges.
    // YUV_LIMITED_BUILD and Y_BLACK_LIM are declared near the top of the
    // module, with the other build-dependent black constants.

    // coverage_off: in any build that is not YUV+LIMITED, YUV_LIMITED_BUILD
    // is an elaboration constant 0, y_to_limited() folds to the identity and
    // the adder branch is stripped -- it can never toggle. The coverage gate builds
    // OUTPUT_MODE=0 (RGB), so it would always sit at 0%. Functional coverage
    // of the limiter comes from the LIMITED-range bounds tests instead.
    // verilator coverage_off
    function [11:0] y_to_limited;
        input [11:0] yf;
        reg [24:0] prod;
        reg [24:0] y25;
        begin
            if (YUV_LIMITED_BUILD) begin
                y25  = {13'h0, yf};
                prod = (y25 << 11) + (y25 << 10) + (y25 << 8) +
                       (y25 <<  7) + (y25 <<  5) + (y25 <<  4) + y25;
                y_to_limited = 12'd256 + prod[23:12];
            end else begin
                y_to_limited = yf;
            end
        end
    endfunction

    // verilator coverage_on

    // coverage_off: constant 0 unless YUV+LIMITED (see y_to_limited).
    // verilator coverage_off
    wire limit_luma_now = YUV_LIMITED_BUILD &&
                          ((cfg_pattern == `VTPGZ_PAT_HGRAD)   ||
                           (cfg_pattern == `VTPGZ_PAT_VGRAD)   ||
                           (cfg_pattern == `VTPGZ_PAT_CHECKER) ||
                           (cfg_pattern == `VTPGZ_PAT_RAMP)    ||
                           (cfg_pattern == `VTPGZ_PAT_NOISE));
    // verilator coverage_on

    reg [11:0] pat_c0, pat_c1, pat_c2;
    always @* begin
        case (cfg_pattern)
            `VTPGZ_PAT_COLORBAR  : begin pat_c0 = cb_r;    pat_c1 = cb_g;    pat_c2 = cb_b;    end
            `VTPGZ_PAT_HGRAD     : begin pat_c0 = hg_val;  pat_c1 = hg_c1;   pat_c2 = hg_c2;   end
            `VTPGZ_PAT_VGRAD     : begin pat_c0 = vg_val;  pat_c1 = vg_c1;   pat_c2 = vg_c2;   end
            `VTPGZ_PAT_CHECKER   : begin pat_c0 = chk_v;   pat_c1 = chk_c1;  pat_c2 = chk_c2;  end
            `VTPGZ_PAT_SOLID     : begin pat_c0 = solid_r; pat_c1 = solid_g; pat_c2 = solid_b; end
            `VTPGZ_PAT_GRID      : begin pat_c0 = grid_r;  pat_c1 = grid_g;  pat_c2 = grid_b;  end
            `VTPGZ_PAT_RAMP      : begin pat_c0 = ramp_v;  pat_c1 = ramp_c1; pat_c2 = ramp_c2; end
            `VTPGZ_PAT_NOISE     : begin pat_c0 = noise_v; pat_c1 = nz_c1;   pat_c2 = nz_c2;   end
            `VTPGZ_PAT_IMAGE     : begin pat_c0 = image_r; pat_c1 = image_g; pat_c2 = image_b; end
            `VTPGZ_PAT_SMPTE     : begin pat_c0 = sm_c0;   pat_c1 = sm_c1;   pat_c2 = sm_c2;   end
            // verilator coverage_off
            // Unused codes 10..15.
            default              : begin pat_c0 = BLACK_C0; pat_c1 = BLACK_C12; pat_c2 = BLACK_C12; end
            // verilator coverage_on
        endcase
    end

    // ---- Per-lane pattern mux (NPPC>1 only) ----
    // Lanes 1..NPPC-1 select among the patterns' per-lane buses for column
    // (x+l). Lane 0 uses the full pat_c0/c1/c2 mux above, so the NPPC==1
    // datapath is untouched. The black default is for unused pattern codes.
    // Gated on NPPC>1: at NPPC==1 the pipeline latches lane 0 from the scalar
    // pat_c0/c1/c2 above and never reads this bus, so building it would be
    // dead logic. Explicitly stripping it (rather than leaning on synthesis
    // DCE) keeps the 1ppc build provably identical to prior releases. The
    // loop also starts at lane 1 -- lane 0 of the bus is always sourced from
    // the scalar mux -- so no lane's mux is duplicated at any NPPC.
    // verilator coverage_off
    // At NPPC==1 these per-lane pattern buses are tied to 0 (g_pat_lanes_off)
    // and never toggle; they carry real data only at NPPC>1, which the
    // coverage sim (PPC=1) does not build. PPC>1 is verified by the cocotb
    // data-path suite and the iverilog beat-exact gate.
    wire [12*NPPC-1:0] pat_c0_bus, pat_c1_bus, pat_c2_bus;
    // verilator coverage_on
    genvar gpl;
    generate if (NPPC > 1) begin : g_pat_lanes
      assign pat_c0_bus[11:0] = 12'h0;   // lane 0 unused (scalar path drives it)
      assign pat_c1_bus[11:0] = 12'h0;
      assign pat_c2_bus[11:0] = 12'h0;
      for (gpl = 1; gpl < NPPC; gpl = gpl + 1) begin : g_pat_lane
        wire [11:0] chkl  = chk_v_bus[12*gpl +: 12];
        wire [11:0] hgl   = hg_bus  [12*gpl +: 12];
        wire [11:0] vgl   = vg_bus  [12*gpl +: 12];
        wire [11:0] rmpl  = ramp_bus[12*gpl +: 12];
        wire [11:0] nzl   = noise_bus[12*gpl +: 12];
        // Gray-to-triple chroma for the build's color space (see the scalar
        // hg_c1/hg_c2 helpers): luma in c0, neutral chroma in c1/c2 for YUV.
        wire [11:0] chkl_c = is_yuv_build ? CHROMA_NEUTRAL : chkl;
        wire [11:0] hgl_c  = is_yuv_build ? CHROMA_NEUTRAL : hgl;
        wire [11:0] vgl_c  = is_yuv_build ? CHROMA_NEUTRAL : vgl;
        wire [11:0] rmpl_c = is_yuv_build ? CHROMA_NEUTRAL : rmpl;
        wire [11:0] nzl_c  = is_yuv_build ? CHROMA_NEUTRAL : nzl;
        reg [11:0] p0, p1, p2;
        always @* begin
            case (cfg_pattern)
                `VTPGZ_PAT_COLORBAR: begin p0 = cb_r_bus[12*gpl +: 12];
                                           p1 = cb_g_bus[12*gpl +: 12];
                                           p2 = cb_b_bus[12*gpl +: 12]; end
                `VTPGZ_PAT_HGRAD   : begin p0 = hgl;     p1 = hgl_c;   p2 = hgl_c;   end
                `VTPGZ_PAT_VGRAD   : begin p0 = vgl;     p1 = vgl_c;   p2 = vgl_c;   end
                `VTPGZ_PAT_CHECKER : begin p0 = chkl;    p1 = chkl_c;  p2 = chkl_c;  end
                `VTPGZ_PAT_SOLID   : begin p0 = solid_r; p1 = solid_g; p2 = solid_b; end
                `VTPGZ_PAT_GRID    : begin p0 = grid_r_bus[12*gpl +: 12];
                                           p1 = grid_g_bus[12*gpl +: 12];
                                           p2 = grid_b_bus[12*gpl +: 12]; end
                `VTPGZ_PAT_RAMP    : begin p0 = rmpl;    p1 = rmpl_c;  p2 = rmpl_c;  end
                `VTPGZ_PAT_NOISE   : begin p0 = nzl;     p1 = nzl_c;   p2 = nzl_c;   end
                `VTPGZ_PAT_IMAGE   : begin p0 = image_r_bus[12*gpl +: 12];
                                           p1 = image_g_bus[12*gpl +: 12];
                                           p2 = image_b_bus[12*gpl +: 12]; end
                `VTPGZ_PAT_SMPTE   : begin p0 = sm_c0_bus[12*gpl +: 12];
                                           p1 = sm_c1_bus[12*gpl +: 12];
                                           p2 = sm_c2_bus[12*gpl +: 12]; end
                default            : begin p0 = BLACK_C0; p1 = BLACK_C12; p2 = BLACK_C12; end
            endcase
        end
        assign pat_c0_bus[12*gpl +: 12] = p0;
        assign pat_c1_bus[12*gpl +: 12] = p1;
        assign pat_c2_bus[12*gpl +: 12] = p2;
      end
    end else begin : g_pat_lanes_off
      assign pat_c0_bus = 12'h0;
      assign pat_c1_bus = 12'h0;
      assign pat_c2_bus = 12'h0;
    end endgenerate

    // ---- Box overlay (post-mux) ----
    // When EN_MOVING_BOX=1 and the current pixel is inside the box
    // region, the pattern output is replaced with cfg_box_color (fill)
    // or cfg_box_border_color (border ring). The border is drawn inside
    // the box: pixels within border_width of any edge are border, the
    // rest is fill. border_width=0 means no border (all fill).
    // When EN_MOVING_BOX=0, box_in is constant 0 and this mux is
    // stripped at elaboration.
    wire [11:0] box_fill_c0 = {cfg_box_color[23:16], 4'h0};
    wire [11:0] box_fill_c1 = {cfg_box_color[15:8],  4'h0};
    wire [11:0] box_fill_c2 = {cfg_box_color[7:0],   4'h0};
    wire [11:0] box_bdr_c0  = {cfg_box_border_color[23:16], 4'h0};
    wire [11:0] box_bdr_c1  = {cfg_box_border_color[15:8],  4'h0};
    wire [11:0] box_bdr_c2  = {cfg_box_border_color[7:0],   4'h0};

    // Border test: pixel is on the border ring if it's within
    // border_width of any box edge (but still inside box_in).
    // verilator coverage_off
    wire box_on_border;                       // lane 0 (== box_on_border_bus[0])
    // verilator coverage_on
    wire [NPPC-1:0] box_on_border_bus;        // per-lane border-ring membership
    generate if (EN_MOVING_BOX) begin : g_box_border
        // The border width clamped to the box, registered: it follows the
        // configuration only, and its compare and select would otherwise
        // sit in front of the edge adders below.
        wire [15:0] bw_raw = {8'h0, cfg_box_border_width};
        reg  [15:0] bw_x, bw_y;
        always @(posedge aclk) begin
            if (!aresetn) begin
                bw_x <= 16'h0;
                bw_y <= 16'h0;
            end else begin
                bw_x <= (bw_raw > box_width_eff)  ? box_width_eff  : bw_raw;
                bw_y <= (bw_raw > box_height_eff) ? box_height_eff : bw_raw;
            end
        end
        // Right/bottom edge tests are written as `x + bw_x >= box_x + W`
        // rather than `x >= box_x + W - bw_x` so the two adders run in
        // parallel on independent operands.  The chained form let Vivado
        // share LUT cones with the box_y_reflect / box_max_y arithmetic
        // (since both fed by box_height_eff / box_width_eff), pulling
        // cfg_img_* onto this path with fan-outs of 30+ that routed
        // poorly under heavy congestion.  Equivalent for any non-overflowing
        // input (x + bw < 2^16, satisfied by all practical resolutions).
        // Per-lane: lane gl tests column (x+gl); the y-edge terms are common.
        genvar gbb;
        for (gbb = 0; gbb < NPPC; gbb = gbb + 1) begin : g_border_lane
            wire [15:0] xl = x + gbb[15:0];
            assign box_on_border_bus[gbb] = box_in_bus[gbb] && (
                (xl          <  g_box.box_x + bw_x) ||
                (xl + bw_x   >= g_box.box_x + box_width_eff) ||
                (y           <  g_box.box_y + bw_y) ||
                (y + bw_y    >= g_box.box_y + box_height_eff)
            );
        end
        assign box_on_border = box_on_border_bus[0];
    end else begin : g_box_border_off
        assign box_on_border     = 1'b0;
        assign box_on_border_bus = {NPPC{1'b0}};
    end endgenerate

    // ---------------- pipeline stage 1 (pre-mux register) ----------------
    // Break the long combinational fan-out from the box-position registers
    // (g_box.box_x / box_y) through the border-compare OR-tree into the
    // final pix_c0/c1/c2 mux. Registering box_in / box_on_border here
    // caps that path at the adders+compares and leaves only a 3:1 mux
    // feeding pix_cN_q in stage 2.
    // Per-lane at NPPC>1: lane l occupies bit l (flags) / [12*l +: 12] (triples).
    // Lane 0 latches the existing scalar signals so the NPPC==1 path is
    // byte-identical; lanes 1..NPPC-1 latch the per-lane buses.
    reg [NPPC-1:0]     box_in_s1, box_on_border_s1;
    reg [12*NPPC-1:0]  pat_c0_s1, pat_c1_s1, pat_c2_s1;
    // Box-image colours land in their own s1 registers so the mux at this
    // stage gets a value computed from the SAME cycle's x,y as box_in_s1
    // (the combinational box_img_* would otherwise be one cycle ahead).
    // Per-lane like the pattern buses: lane 0 in [11:0], lanes 1..N-1 above.
    reg [12*NPPC-1:0] box_img_r_s1, box_img_g_s1, box_img_b_s1;
    reg        pix_valid_s1, pix_sof_s1, pix_eol_s1, pix_eof_s1;
    reg        pix_x_lsb_s1, pix_y_lsb_s1;
    wire       pipe_advance;
    // Limited-range luma map applies to this beat (one flag for all lanes:
    // cfg_pattern is per beat). A register only in a YUV+LIMITED build;
    // constant 0 otherwise (coverage_off, see y_to_limited).
    // verilator coverage_off
    wire       limit_luma_s1;
    // verilator coverage_on
    generate if (YUV_LIMITED_BUILD) begin : g_limit_s1
        reg q;
        always @(posedge aclk) begin
            if (!aresetn)          q <= 1'b0;
            else if (pipe_advance) q <= limit_luma_now;
        end
        assign limit_luma_s1 = q;
    end else begin : g_limit_s1_off
        assign limit_luma_s1 = 1'b0;
    end endgenerate
    // Single-driver latch: lane 0 from the scalar mux, lanes 1..NPPC-1 from
    // the per-lane buses, all in ONE always block. A separate generate always
    // block per lane (the prior structure) leaves each packed s1 register
    // multi-driven; Vivado then preserves the reset/GND driver for the upper
    // lanes and silently drops the per-lane driver (Synth 8-6858/8-6859),
    // zeroing lanes 1..N-1 in silicon while sim tolerates the slice writes.
    // The loop bound is a constant, so at NPPC==1 it unrolls to nothing and
    // the 1ppc build stays byte-identical to prior releases.
    integer li_s1;
    always @(posedge aclk) begin
        if (!aresetn) begin
            box_in_s1        <= {NPPC{1'b0}};
            box_on_border_s1 <= {NPPC{1'b0}};
            pat_c0_s1        <= {(12*NPPC){1'b0}};
            pat_c1_s1        <= {(12*NPPC){1'b0}};
            pat_c2_s1        <= {(12*NPPC){1'b0}};
            box_img_r_s1     <= {(12*NPPC){1'b0}};
            box_img_g_s1     <= {(12*NPPC){1'b0}};
            box_img_b_s1     <= {(12*NPPC){1'b0}};
            pix_valid_s1     <= 1'b0;
            pix_sof_s1       <= 1'b0;
            pix_eol_s1       <= 1'b0;
            pix_eof_s1       <= 1'b0;
            pix_x_lsb_s1     <= 1'b0;
            pix_y_lsb_s1     <= 1'b0;
        end else if (pipe_advance) begin
            // lane 0 from the existing scalar mux/comparators
            box_in_s1[0]        <= box_in;
            box_on_border_s1[0] <= box_on_border;
            pat_c0_s1[11:0]     <= pat_c0;
            pat_c1_s1[11:0]     <= pat_c1;
            pat_c2_s1[11:0]     <= pat_c2;
            box_img_r_s1[11:0]  <= box_img_r;
            box_img_g_s1[11:0]  <= box_img_g;
            box_img_b_s1[11:0]  <= box_img_b;
            pix_valid_s1     <= pix_valid;
            pix_sof_s1       <= pix_sof;
            pix_eol_s1       <= pix_eol;
            pix_eof_s1       <= pix_eof;
            pix_x_lsb_s1     <= x[0];
            pix_y_lsb_s1     <= y[0];
            // lanes 1..NPPC-1 latch the per-lane buses. This behavioural loop
            // has zero iterations at NPPC==1 (unlike the old generate block it
            // is not elaborated away), so its body is dead in the PPC=1
            // coverage sim -- exclude it, like the PPC>1-only pat_c*_bus logic.
            // PPC>1 is covered by the cocotb data-path suite and iverilog gate.
            // verilator coverage_off
            for (li_s1 = 1; li_s1 < NPPC; li_s1 = li_s1 + 1) begin
                box_in_s1[li_s1]        <= box_in_bus[li_s1];
                box_on_border_s1[li_s1] <= box_on_border_bus[li_s1];
                pat_c0_s1[12*li_s1 +: 12] <= pat_c0_bus[12*li_s1 +: 12];
                pat_c1_s1[12*li_s1 +: 12] <= pat_c1_bus[12*li_s1 +: 12];
                pat_c2_s1[12*li_s1 +: 12] <= pat_c2_bus[12*li_s1 +: 12];
                box_img_r_s1[12*li_s1 +: 12] <= box_img_r_bus[12*li_s1 +: 12];
                box_img_g_s1[12*li_s1 +: 12] <= box_img_g_bus[12*li_s1 +: 12];
                box_img_b_s1[12*li_s1 +: 12] <= box_img_b_bus[12*li_s1 +: 12];
            end
            // verilator coverage_on
        end
    end

    // When EN_BOX_IMAGE=1 the box interior shows the scaled image instead
    // of cfg_box_color -- but only while the host has programmed non-zero
    // step values; cfg_box_img_x_step==0 is the runtime "fall back to
    // solid box" sentinel (any real step is > 0). Border (when
    // border_width > 0) still wins because box_on_border_s1 is checked
    // first.
    wire box_image_active = (EN_BOX_IMAGE != 0) && (cfg_box_img_x_step != 32'h0);
    // Per-lane box interior: the scaled box-image when active, else solid fill.
    // Lane 0 keeps the exact NPPC==1 expression (bus == lane 0 there).
    wire [11:0] box_inside_c0 = box_image_active ? box_img_r_s1[11:0] : box_fill_c0;
    wire [11:0] box_inside_c1 = box_image_active ? box_img_g_s1[11:0] : box_fill_c1;
    wire [11:0] box_inside_c2 = box_image_active ? box_img_b_s1[11:0] : box_fill_c2;

    // Per-lane composited pixel. Lane 0 uses box_inside_c* (with box-image);
    // at NPPC==1 pix_c*_bus[11:0] is exactly the original pix_c*.
    wire [12*NPPC-1:0] pix_c0_bus, pix_c1_bus, pix_c2_bus;
    // Pattern luma per lane, limited-range mapped when limit_luma_s1.
    // verilator coverage_off
    wire [12*NPPC-1:0] pat_y_s1;
    // verilator coverage_on
    generate
        genvar gpy;
        for (gpy = 0; gpy < NPPC; gpy = gpy + 1) begin : g_pat_y
            assign pat_y_s1[12*gpy +: 12] =
                limit_luma_s1 ? y_to_limited(pat_c0_s1[12*gpy +: 12])
                              : pat_c0_s1[12*gpy +: 12];
        end
    endgenerate
    assign pix_c0_bus[11:0] = box_on_border_s1[0] ? box_bdr_c0 :
                              box_in_s1[0]        ? box_inside_c0 : pat_y_s1[11:0];
    assign pix_c1_bus[11:0] = box_on_border_s1[0] ? box_bdr_c1 :
                              box_in_s1[0]        ? box_inside_c1 : pat_c1_s1[11:0];
    assign pix_c2_bus[11:0] = box_on_border_s1[0] ? box_bdr_c2 :
                              box_in_s1[0]        ? box_inside_c2 : pat_c2_s1[11:0];
    generate
        genvar gpc;
        for (gpc = 1; gpc < NPPC; gpc = gpc + 1) begin : g_pix_lane
            wire [11:0] insd_c0 = box_image_active ? box_img_r_s1[12*gpc +: 12] : box_fill_c0;
            wire [11:0] insd_c1 = box_image_active ? box_img_g_s1[12*gpc +: 12] : box_fill_c1;
            wire [11:0] insd_c2 = box_image_active ? box_img_b_s1[12*gpc +: 12] : box_fill_c2;
            assign pix_c0_bus[12*gpc +: 12] = box_on_border_s1[gpc] ? box_bdr_c0 :
                                              box_in_s1[gpc]        ? insd_c0
                                                                    : pat_y_s1[12*gpc +: 12];
            assign pix_c1_bus[12*gpc +: 12] = box_on_border_s1[gpc] ? box_bdr_c1 :
                                              box_in_s1[gpc]        ? insd_c1
                                                                    : pat_c1_s1[12*gpc +: 12];
            assign pix_c2_bus[12*gpc +: 12] = box_on_border_s1[gpc] ? box_bdr_c2 :
                                              box_in_s1[gpc]        ? insd_c2
                                                                    : pat_c2_s1[12*gpc +: 12];
        end
    endgenerate

    // ---------------- pipeline stage 2 (post-mux register) ---------------
    // Two pipeline stages total between pattern/box state and the AXI
    // output: SOF → first pixel on AXI is delayed by 2 cycles vs. a
    // combinational core, but the per-beat value sequence is unchanged.
    (* keep = "true", dont_touch = "true" *) reg [12*NPPC-1:0] pix_c0_q, pix_c1_q, pix_c2_q;
    reg        pix_valid_q, pix_sof_q, pix_eol_q, pix_eof_q;
    reg        pix_x_lsb_q, pix_y_lsb_q;
    assign pipe_advance = axis_can_advance && (active || pix_valid_s1 || pix_valid_q);
    always @(posedge aclk) begin
        if (!aresetn) begin
            pix_c0_q    <= {(12*NPPC){1'b0}};
            pix_c1_q    <= {(12*NPPC){1'b0}};
            pix_c2_q    <= {(12*NPPC){1'b0}};
            pix_valid_q <= 1'b0;
            pix_sof_q   <= 1'b0;
            pix_eol_q   <= 1'b0;
            pix_eof_q   <= 1'b0;
            pix_x_lsb_q <= 1'b0;
            pix_y_lsb_q <= 1'b0;
        end else if (pipe_advance) begin
            pix_c0_q    <= pix_c0_bus;
            pix_c1_q    <= pix_c1_bus;
            pix_c2_q    <= pix_c2_bus;
            pix_valid_q <= pix_valid_s1;
            pix_sof_q   <= pix_sof_s1;
            pix_eol_q   <= pix_eol_s1;
            pix_eof_q   <= pix_eof_s1;
            pix_x_lsb_q <= pix_x_lsb_s1;
            pix_y_lsb_q <= pix_y_lsb_s1;
        end
    end

    // ---------------- pack stage (no DSPs, just bit-shrink + reorder) ------
    // Build-time pixel packing per Xilinx PG044 conventions:
    //   RGB    : { pad, B, G, R }                      (R in LSBs)        Xilinx
    //            { R, G, B, pad }                                          legacy
    //   YUV444 : { pad, Cr, Cb, Y }                    (Y in LSBs)         Xilinx
    //            { Y, Cb, Cr, pad }                                        legacy
    //   YUV422 : { pad, C, Y } where C = Cb (x even) / Cr (x odd)          Xilinx
    //            { Y, C, pad }                                              legacy
    //   RAW    : { pad, P } single component
    //            RAW_BAYER=0 -> P = c1 (G channel monochrome)
    //            RAW_BAYER=1 -> P = RGGB select on (x_lsb,y_lsb) from triple
    //
    // shrink/grow each 12-bit component to BPC bits.
    //   BPC == 12 -> pass-through
    //   BPC <  12 -> take top BPC bits (truncate LSBs)
    //   BPC >  12 -> zero-extend on the right (BPC-12 zero LSBs)
    // No DSPs in any case.
    // pack_pixel: shrink/grow each 12-bit component to BPC and pack ONE pixel
    // into a PIX_TDATA_WIDTH slot per the build-time mode. This is the exact
    // logic that was previously three parallel `generate ... always` blocks,
    // now a reusable function so each of the NPPC lanes packs independently.
    // xlsb/ylsb are the packed pixel's (x[0], y[0]) parity used by the
    // YUV422 chroma phase and the RAW Bayer 2x2 select.
    // verilator coverage_off
    // Only the build's OUTPUT_MODE / RGB_ORDER / RAW_BAYER arm is reachable;
    // the other mode/order/bayer arms are dead code in any single-config
    // build. All 20 mode/bpc configs are verified byte-exact by the
    // all_modes model gate, so packing correctness is covered there.
    function [PIX_TDATA_WIDTH-1:0] pack_pixel;
        input [11:0] c0_12, c1_12, c2_12;
        input        xlsb, ylsb;
        reg [BPC-1:0] c0, c1, c2, cc, raw_sel;
        reg [PIX_TDATA_WIDTH-1:0] p;
        begin
            // Bit-shrink (BPC<=12: truncate LSBs) / grow (BPC>12: zero-extend).
            // Truncation to [BPC-1:0] happens on assignment; SHIFT_DN/SHIFT_UP
            // are non-negative constants so both arms are legal for any BPC.
            c0 = (BPC <= 12) ? (c0_12 >> SHIFT_DN) : (c0_12 << SHIFT_UP);
            c1 = (BPC <= 12) ? (c1_12 >> SHIFT_DN) : (c1_12 << SHIFT_UP);
            c2 = (BPC <= 12) ? (c2_12 >> SHIFT_DN) : (c2_12 << SHIFT_UP);
            // Assign the component concat to the full-width word (auto
            // zero-extends for the Xilinx order = components in the LSBs) or
            // left-shift it by a clamped pad (legacy order = components in the
            // MSBs). This avoids both `{0{1'b0}}` zero-width replications
            // (which crash Verilator 5.020) and out-of-range part selects in
            // the non-native mode's dead branches. Width mismatches in dead
            // branches are truncations only (covered by -Wno-WIDTH).
            if (OUTPUT_MODE == `VTPGZ_MODE_RGB ||
                (OUTPUT_MODE == `VTPGZ_MODE_YUV && YUV_SUBSAMPLE == `VTPGZ_YUV_444)) begin
                if (RGB_ORDER == `VTPGZ_RGB_ORDER_XILINX) begin
                    p = {c2, c1, c0};
                end else begin
                    p = {c0, c1, c2};
                    p = p << PAD3;
                end
            end else if (OUTPUT_MODE == `VTPGZ_MODE_YUV) begin
                // 4:2:2 -- {Y, C}; C = Cb on even-x, Cr on odd-x
                cc = (xlsb == 1'b0) ? c1 : c2;
                if (RGB_ORDER == `VTPGZ_RGB_ORDER_XILINX) begin
                    p = {cc, c0};
                end else begin
                    p = {c0, cc};
                    p = p << PAD2;
                end
            end else begin
                // RAW: single component, RAW_BAYER selects the 2x2 mosaic.
                //   PLAIN : monochrome, take G (c1) every pixel
                //   RGGB  : row0:[R,G] row1:[G,B]      BGGR : row0:[B,G] row1:[G,R]
                //   GRBG  : row0:[G,R] row1:[B,G]      GBRG : row0:[G,B] row1:[R,G]
                case (RAW_BAYER)
                    `VTPGZ_RAW_RGGB: raw_sel = (ylsb==1'b0) ? ((xlsb==1'b0)?c0:c1)
                                                            : ((xlsb==1'b0)?c1:c2);
                    `VTPGZ_RAW_BGGR: raw_sel = (ylsb==1'b0) ? ((xlsb==1'b0)?c2:c1)
                                                            : ((xlsb==1'b0)?c1:c0);
                    `VTPGZ_RAW_GRBG: raw_sel = (ylsb==1'b0) ? ((xlsb==1'b0)?c1:c0)
                                                            : ((xlsb==1'b0)?c2:c1);
                    `VTPGZ_RAW_GBRG: raw_sel = (ylsb==1'b0) ? ((xlsb==1'b0)?c1:c2)
                                                            : ((xlsb==1'b0)?c0:c1);
                    default:         raw_sel = c1; // PLAIN
                endcase
                p = raw_sel;   // single component in LSBs, high bits zero
            end
            pack_pixel = p;
        end
    endfunction
    // verilator coverage_on

    /*verilator coverage_off*/ reg [C_AXIS_TDATA_WIDTH-1:0] tdata_r; /*verilator coverage_on*/
    reg                          tvalid_r;
    reg                          tlast_r;
    reg                          tuser_r;

    // Combinational pack -> next-tdata. Each lane packs into its own
    // PIX_TDATA_WIDTH slot; lane 0 (leftmost pixel) lands in the LSBs. At
    // NPPC==1 this is a single pack_pixel of lane 0 == the original tdata_next.
    /*verilator coverage_off*/ wire [C_AXIS_TDATA_WIDTH-1:0] tdata_next; /*verilator coverage_on*/
    generate
        genvar gpk;
        for (gpk = 0; gpk < NPPC; gpk = gpk + 1) begin : g_pack_lane
            // lane gpk parity: x_base[0] ^ (gpk&1); y is common to the beat.
            assign tdata_next[PIX_TDATA_WIDTH*gpk +: PIX_TDATA_WIDTH] =
                pack_pixel(pix_c0_q[12*gpk +: 12],
                           pix_c1_q[12*gpk +: 12],
                           pix_c2_q[12*gpk +: 12],
                           pix_x_lsb_q ^ (gpk & 1),
                           pix_y_lsb_q);
        end
    endgenerate

    always @(posedge aclk) begin
        if (!aresetn) begin
            axis_gap_cnt <= 32'h0;
        end else begin
            if (axis_gap_start)
                axis_gap_cnt <= LINE_GAP_CYCLES_MIN1 - 32'd1;
            else if (axis_gap_active)
                axis_gap_cnt <= axis_gap_cnt - 32'd1;
        end
    end

    // ---------------- AXI-Stream output register ----------------
    always @(posedge aclk) begin
        if (!aresetn) begin
            tdata_r  <= {C_AXIS_TDATA_WIDTH{1'b0}};
            tvalid_r <= 1'b0;
            tlast_r  <= 1'b0;
            tuser_r  <= 1'b0;
            teof_r    <= 1'b0;
        end else if (axis_gap_start || axis_gap_active) begin
            tvalid_r <= 1'b0;
            tlast_r  <= 1'b0;
            tuser_r  <= 1'b0;
            teof_r    <= 1'b0;
        end else if (pipe_advance) begin
            tdata_r  <= tdata_next;
            tvalid_r <= pix_valid_q;
            tlast_r  <= pix_eol_q;
            tuser_r  <= pix_sof_q;
            teof_r    <= pix_eof_q;
        end else if (m_axis_tvalid && m_axis_tready) begin
            tvalid_r <= 1'b0;
            tlast_r  <= 1'b0;
            tuser_r  <= 1'b0;
            teof_r    <= 1'b0;
        end
    end

    assign m_axis_tdata  = tdata_r;
    assign m_axis_tvalid = tvalid_r;
    assign m_axis_tlast  = tlast_r;
    assign eof           = teof_r;
    assign m_axis_tuser  = tuser_r;

    // Routing sidebands: constant per stream (from cfg_tid/cfg_tdest, held
    // stable across every beat). Stripped to a constant 0 when the width is 0.
    assign m_axis_tid   = (TID_WIDTH   > 0) ? cfg_tid[TID_W-1:0]     : {TID_W{1'b0}};
    assign m_axis_tdest = (TDEST_WIDTH > 0) ? cfg_tdest[TDEST_W-1:0] : {TDEST_W{1'b0}};

    // ---------------- interlaced field ID ----------------
    // Follows the AMD/Xilinx AXI4-Stream video convention (v_tpg PG103,
    // UG934), which keeps the pixel datapath completely untouched:
    //   * a FIELD is what the timing engine already calls a frame. Program
    //     IMG_HEIGHT with the FIELD height, i.e. frame_height/2 (PG103:
    //     "while configuring the interlaced resolution, the active_height
    //     should be configured as half"). Patterns are rendered in FIELD
    //     coordinates, so a feature N lines tall spans ~2N scanlines once
    //     the two fields are woven -- PG103 documents the same effect for
    //     its box ("NxN for progressive video and Nx2N for interlaced").
    //     Program BOX_SIZE with HALF the wanted frame height.
    //   * TUSER (SOF) asserts on the first beat of EVERY field; TLAST stays
    //     end-of-line.
    //   * fid is sampled coincident with SOF and holds for the whole field:
    //     0 = even (top) field, 1 = odd (bottom) field.
    //   * one frame-sync pulse (internal divider or frame_sync_in) starts one
    //     FIELD, so the sync rate is the field rate = 2x the frame rate.
    // With internal sync the core alternates fid itself; with external sync
    // it samples fid_in on the sync edge so it stays locked to the source.
    generate if (EN_INTERLACE) begin : g_interlace
        reg fid_src;
        always @(posedge aclk) begin
            if (!aresetn)
                fid_src <= 1'b0;
            // A field owns its field ID for its whole lifetime. The timing
            // engine deliberately runs an in-flight field to completion after
            // cfg_enable drops (that IS the documented reconfiguration
            // sequence: clear CONTROL, let the field drain, reprogram), so the
            // clear is gated on !active -- otherwise the tail of a draining
            // odd field would emit valid beats carrying fid=0. Clearing
            // cfg_interlace mid-field is handled the same way: it takes effect
            // on the next field, not on the one already streaming.
            else if (!active && (!cfg_enable || !cfg_interlace))
                fid_src <= 1'b0;
            // External sync: the source owns the parity, so load fid_in on
            // the sync edge that starts the field. This takes priority over
            // the end-of-field toggle below (the two can never collide --
            // the load needs !active, the toggle needs active).
            else if (cfg_ext_sync && !active && frame_start)
                fid_src <= fid_in;
            // Alternate at the end of every field, in BOTH sync modes, so
            // fid_src always holds the ID the NEXT field will use. In
            // external mode the next frame_start overwrites it with fid_in,
            // so this is invisible there -- except when software switches
            // ext->internal between fields, where it is exactly what keeps
            // the sequence alternating instead of repeating the last
            // externally-driven parity. Gated on cfg_interlace so a
            // progressive field never disturbs the constant-0 fid.
            else if (cfg_interlace && source_advance && end_of_frame)
                fid_src <= ~fid_src;
        end

        // Carry fid down the same two pipeline stages + output register as
        // the pixel it belongs to, so the value on the bus is the field of
        // the beat being presented -- not of the field the source has
        // already moved on to.
        reg fid_s1, fid_q, fid_r;
        always @(posedge aclk) begin
            if (!aresetn) begin
                fid_s1 <= 1'b0;
                fid_q  <= 1'b0;
                fid_r  <= 1'b0;
            end else if (pipe_advance) begin
                fid_s1 <= fid_src;
                fid_q  <= fid_s1;
                fid_r  <= fid_q;
            end
        end

        assign fid   = fid_r;
        assign sts_field_id = fid_src;
    end else begin : g_interlace_off
        assign fid   = 1'b0;
        assign sts_field_id = 1'b0;
    end endgenerate

endmodule
