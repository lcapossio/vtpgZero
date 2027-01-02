# FPGA resource matrix

Full per-configuration synthesis results. For the headline numbers see the
[FPGA resource usage](../README.md#fpga-resource-usage-and-frequency) section
of the main README.

Standalone `vtpgz_axilite_top` (no demo wrapper, no frame_capture, no JTAG-AXI
bridge, no MMCM), synthesized out-of-context against `xc7a100tcsg324-1`
with Vivado 2025.2's default `synth_design` flow. Reproducible with
`python synth/run_matrix.py`, which passes every top-level parameter
explicitly and records the full parameter set of each row in
`synth/results/matrix.csv`. Parameters a table does not mention are at their
defaults: `EN_SMPTE=0`, `EN_IMAGE=0`, `EN_BOX_IMAGE=0`, `EN_INTERLACE=0`,
`YUV_RANGE=0` (full), `YUV_MATRIX=0` (BT.601), `BAR_LEVEL=100`,
`TID_WIDTH=0`, `TDEST_WIDTH=0`, `PIXELS_PER_CLOCK=1`.

No configuration below uses a BRAM or a DSP.

## All-patterns build, sweep over output mode and BPC

| Config | LUT | FF |
|---|---:|---:|
| `full_rgb_8b`     | 1440 | 1366 |
| `full_rgb_10b`    | 1440 | 1372 |
| `full_rgb_12b`    | 1440 | 1378 |
| `full_rgb_14b`    | 1440 | 1378 |
| `full_rgb_16b`    | 1440 | 1378 |
| `full_raw_8b`     | 1448 | 1354 |
| `full_raw_10b`    | 1450 | 1356 |
| `full_raw_12b`    | 1452 | 1358 |
| `full_raw_14b`    | 1452 | 1358 |
| `full_raw_16b`    | 1452 | 1358 |
| `full_yuv_8b`     | 1376 | 1364 |
| `full_yuv_10b`    | 1376 | 1370 |
| `full_yuv_12b`    | 1376 | 1376 |
| `full_yuv_14b`    | 1376 | 1376 |
| `full_yuv_16b`    | 1376 | 1376 |
| `full_yuv422_16b` | 1436 | 1366 |

The YUV path produces `{Y,Cb,Cr}` directly from the pattern generators (a
per-build colour-bar palette, neutral chroma for the grayscale-style
patterns), so the output stage is just bit-shrink + reorder in every mode.
The internal datapath is 12 bits wide whatever the BPC, which is why BPC
barely moves the numbers.

## Pattern deltas (`OUTPUT_MODE=YUV` baseline)

| Config | LUT | FF |
|---|---:|---:|
| `baseline_solid_yuv`  |  538 |  958 |
| `only_colorbar_yuv`   |  636 |  987 |
| `only_hgrad_yuv`      |  571 |  995 |
| `only_vgrad_yuv`      |  581 |  995 |
| `only_checker_yuv`    |  601 |  994 |
| `only_moving_box_yuv` | 1081 | 1157 |
| `only_grid_yuv`       |  582 |  991 |
| `only_ramp_yuv`       |  571 |  995 |
| `only_noise_yuv`      |  543 |  979 |

Per-feature deltas relative to `baseline_solid_yuv` (539 LUT / 960 FF):

| Feature | ΔLUT | ΔFF |
|---|---:|---:|
| `EN_COLORBAR`   |  +99 | +29 |
| `EN_HGRAD`      |  +36 | +37 |
| `EN_VGRAD`      |  +36 | +37 |
| `EN_CHECKER`    |  +62 | +36 |
| `EN_MOVING_BOX` | **+542** | +197 |
| `EN_GRID`       |  +47 | +33 |
| `EN_RAMP`       |  +36 | +37 |
| `EN_NOISE`      |   +6 | +21 |

`EN_MOVING_BOX` is by far the most expensive feature (the bouncing
position arithmetic and per-pixel range comparators for the overlay).
`EN_NOISE` is the cheapest. There are no multiplies anywhere in the design.

`EN_HGRAD`, `EN_VGRAD` and `EN_RAMP` each cost 12 FF and about 11 LUT more
than before October 2026, when their steps became Q12.16 and their
accumulators 32 bits wide so that a gradient sweeps the full range at any
width up to 65535. At PPC=8 the all-patterns build grew by 67 LUT / 77 FF.

## Tiniest possible build

| Config | LUT | FF |
|---|---:|---:|
| `tiny_raw_8b` (only EN_SOLID, OUTPUT_MODE=RAW, BPC=8) | **547** | 948 |

This is the absolute minimum: 1 pattern, RAW Bayer 8 bpc. ~547 LUTs total.
Useful as an image-sensor-emulator for camera/ISP bring-up where you only
need a controllable raw stream.

## Pixels-per-clock sweep

All-patterns RGB-8b build swept over `PIXELS_PER_CLOCK` (the `ppc1` row is
the same build as `full_rgb_8b` above). Mode/BPC/patterns are held fixed so
the numbers isolate the cost of widening the per-lane datapath from 1 to N
pixels per beat. Reproducible on its own with `python synth/run_matrix.py ppc`.

| Config | LUT | FF | beat width | vs `ppc1` |
|---|---:|---:|---:|---|
| `ppc1_full_rgb_8b` | 1440 | 1366 |  24b | — |
| `ppc2_full_rgb_8b` | 1751 | 1595 |  48b | +22% LUT / +17% FF |
| `ppc4_full_rgb_8b` | 2598 | 1928 |  96b | +80% LUT / +41% FF |
| `ppc8_full_rgb_8b` | 3950 | 2613 | 192b | +174% LUT / +91% FF |

8× the per-clock pixel throughput costs about 2.7× the LUTs. The pattern
generators, colour-bar compares and packers replicate per lane; the shared
timing FSM, moving-box position arithmetic and config registers do not.
At PPC>1 the per-lane multiples of the bar width, checker size, grid spacing
and gradient step are registered rather than computed each beat, and so
is each wrap-counter's per-beat step (m × size − PPC), so that the counter
chains close 100 MHz at up to 8 pixels per clock; that is most of the FF
growth. Since 0.8.1, at PPC=4 only, the colour-bar, checker and grid
counters also form their next count for every possible wrap count in
parallel (PPC+1 adders each) and select one, which takes the add out of
their feedback loop; that is about 90 of the LUTs at PPC=4. The same form
would cost about 115 LUT at PPC=2, which meets timing without it, and
about 500 at PPC=8, where it did not help in the full KV260 design (see
below). With the same script, 0.8.0 measures 1428 / 1845 / 2533 / 3979
LUT and 1300 / 1530 / 1864 / 2550 FF for PPC 1 / 2 / 4 / 8. 0.8.1 adds
registers for the line and frame end positions, the box border width and
the start-up settle count (63 to 66 FF). Its LUT counts land within about
100 of 0.8.0's either way (below them at PPC 2 and 8), as synthesis maps
the changed logic differently.

Versions of this table before September 2026 reported +56% LUT at PPC=8.
Those numbers came from RTL where several lanes drove the same pipeline
registers and Vivado silently kept only one driver, pruning the other lanes'
logic. With that fixed, and with the later per-lane colour-bar pipeline that
lets PPC>1 builds close timing, the table above is the real cost.

### Frequency on UltraScale+ (8K throughput)

The core emits active video only, `IMG_WIDTH/PPC` beats per line plus
`LINE_GAP_CYCLES` (default 1) between lines. A 7680x4320 frame at 8 pixels
per clock is therefore 960 × 4320 + 4319 = 4,151,519 clocks, and 60 fps
needs at least **249.1 MHz**. (The CTA-861 8Kp60 raster, blanking
included, is 297 MHz at 8 pixels per clock.)

Out-of-context place and route of `vtpgz_axilite_top`, all patterns, RGB
8 bpc, `PIXELS_PER_CLOCK=8`, constrained at 4.0 ns (250 MHz), Vivado
2025.2 defaults:

| Part | WNS at 4.0 ns | fmax |
|---|---:|---:|
| `xczu7ev-ffvc1156-2-e` (ZU7EV, -2) | +0.446 ns | ~281 MHz |
| `xck26-sfvc784-2LV-c` (KV260 SOM, -2LV at 0.72 V) | +0.076 ns | ~255 MHz |

Both meet 250 MHz at default strategies. Before 0.8.1 the
limiting path on both was the colour-bar wrap counter's feedback loop
(`bar_left`: clamp, threshold compare, wrap count, step select, add), and
the KV260 measured −0.006 ns when this table was first made (+0.227 ns
when 0.8.0 was rerun beside 0.8.1). On 0.8.1 the worst path on the KV260
part is the checker counter's own feedback loop, and on the ZU7EV the bar
width register into its registered per-lane multiples, a path that only
matters on the clock after a register write. These out-of-context slacks
move by about 0.25 ns with small RTL changes: an earlier 0.8.1 build
measured +0.328 / +0.609 ns. Forming the counters' next value for every
wrap count in parallel, as 0.8.1 does at 4 pixels per clock, gave +0.368
/ +0.754 ns in that run for about 500 more LUT, but
the full KV260 bench design then closed with less slack than without it
(+0.162 ns against +0.211 ns side by side), so 8 pixels per clock keeps the add after
the select. That design, built with `Performance_ExplorePostRoutePhysOpt`,
closes 250 MHz at +0.240 ns on 0.8.1 (+0.109 ns on 0.8.0), and on 0.8.0
the board runs 8Kp60 on every pattern.
See [hw/kv260/README.md](../hw/kv260/README.md#8k-throughput-bench) for
the in-system build and the hardware measurement. Reproduce with:

```
vivado -mode batch -nojournal -source synth/ooc_timing.tcl \
    -tclargs xck26-sfvc784-2LV-c 4.0 kv260_ppc8 PIXELS_PER_CLOCK:8
```

## Interlace

| Config | LUT | FF |
|---|---:|---:|
| `ppc1_full_rgb_8b_interlace` | 1444 | 1370 |
| `ppc4_full_rgb_8b_interlace` | 2594 | 1932 |

`EN_INTERLACE=1` costs 4 FF. The LUT counts differ from the progressive
builds by +4 at PPC=1 and −4 at PPC=4, which is synthesis variation.
`ppc4_full_rgb_8b_interlace` is the core build of the Arty A7 demo.

## YUV colorimetry

All patterns, YUV 4:4:4.

| Config | PPC | LUT | FF |
|---|---:|---:|---:|
| `yuv_10b_601full`   | 1 | 1376 | 1370 |
| `yuv_10b_709full`   | 1 | 1424 | 1368 |
| `yuv_10b_709lim`    | 1 | 1498 | 1369 |
| `yuv_10b_709lim_75` | 1 | 1481 | 1369 |
| `yuv_8b_709lim`     | 1 | 1472 | 1359 |
| `yuv_10b_601full`   | 4 | 2583 | 1944 |
| `yuv_10b_709full`   | 4 | 2580 | 1936 |
| `yuv_10b_709lim`    | 4 | 2873 | 1937 |
| `yuv_10b_709lim_75` | 4 | 2877 | 1937 |
| `yuv_8b_709lim`     | 4 | 2854 | 1897 |

The matrix (`YUV_MATRIX`) and the bar level (`BAR_LEVEL`) only change the
colour-bar palette constants, so they cost no logic; the differences
between those rows are synthesis variation. Limited range
(`YUV_RANGE=1`) adds the luma map for the gradients, checker, ramp and noise:
a shift-and-add constant multiply, no DSP, applied once per lane after the
stage-1 register to whichever of those patterns is selected. That is +74 LUT
at PPC=1 and +293 LUT at PPC=4 over the full-range BT.709 build.

## SMPTE RP 219 chart

`EN_SMPTE=1` rows, each against the same build without it. The EN_SMPTE=0
builds are the rows above, unchanged to the LUT: stripping the pattern
removes its registers and logic entirely. Reproducible on its own with
`python synth/run_matrix.py smpte`.

| Config | PPC | LUT | FF | ΔLUT | ΔFF |
|---|---:|---:|---:|---:|---:|
| `only_smpte_yuv` (vs `baseline_solid_yuv`) | 1 | 1238 | 1633 |  +699 |  +673 |
| `ppc1_full_rgb_8b_smpte`    | 1 | 2102 | 2018 |  +662 |  +652 |
| `ppc2_full_rgb_8b_smpte`    | 2 | 2592 | 2313 |  +841 |  +718 |
| `ppc4_full_rgb_8b_smpte`    | 4 | 3745 | 2762 | +1147 |  +834 |
| `ppc8_full_rgb_8b_smpte`    | 8 | 5910 | 3705 | +1960 | +1092 |
| `ppc1_yuv_10b_709lim_smpte` | 1 | 2290 | 2036 |  +792 |  +667 |
| `ppc4_yuv_10b_709lim_smpte` | 4 | 4171 | 2788 | +1298 |  +851 |

No DSP in any of them. About 600 FF are shared, whatever the PPC: the
three geometry registers, the registered derived widths (each also held
minus PPC, so the segment walker's update is a single add), the serial
multiplier that produces the ramp's start offset, the row and segment
counters, and the two candidate colours. Each lane adds about 60 FF: its
own ramp accumulator and registered ramp value, its multiple of the ramp
step, and its segment flag. That
per-lane registering is what keeps the chart off the critical path. Without
it, the Arty demo at 4 pixels per clock closed 100 MHz with only +0.13 ns;
with it, +0.97 ns. The LUTs that grow with PPC are the per-lane ramp
adders and output selects. The last row is the RP 219 target build at 4
pixels per clock.

**Test conditions**: Vivado 2025.2, target `xc7a100tcsg324-1` -1 speed grade,
`synth_design` default strategy, out-of-context mode. No timing constraints
applied (so the synth tool is conservative). Place-and-route results are
typically a few percent smaller after phys-opt and packing.
