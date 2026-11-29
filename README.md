# Hardware-Accelerated Baseline JPEG Encoder on PYNQ-Z2

A streaming, zero-stall hardware–software co-designed **Baseline JPEG (ITU-T T.81 / JFIF) Encoder** targeting the **TUL PYNQ-Z2** (`xc7z020clg400-1`) Zynq-7000 SoC. Operating at **100 MHz** in the Programmable Logic (PL), the accelerator encodes Full-HD-class `1920 × 1072` frames (`2,058,240` pixels) in **21.93 ms** (**93.88 Mpixels/s**, or **45.6 fps**)—achieving **93.9%** of the theoretical 1-pixel-per-cycle pipeline ceiling and a **7.5×–7.6× speedup** over C-optimized `libjpeg` running on the dual-core ARM Cortex-A9 Processing System (PS).

---

## 1. System Architecture & Hardware–Software Partitioning

```
+---------------------------------------------------------------------------------------------------+
|                             Zynq-7000 PS (Dual-Core ARM Cortex-A9 + Linux)                        |
|                                                                                                   |
|  [Source Image] ---> Fit (1920x1072) & Pack (R | G<<8 | B<<16) ---> DDR3 CMA Input Buffer (8.2 MB)|
|                                                                           |                       |
|  [output.jpg]   <--- JFIF Headers + 0xFF->0xFF00 Byte Stuffing <--- DDR3 CMA Output Buffer        |
+---------------------------------------------------------------------------------------------------+
         | (M_AXI_GP0: AXI4-Lite Control)                            ^               |
         v                                                           | (S_AXI_HP0)   v
+--------------------------------------+                   +----------------------------------------+
|       axi_gpio_0 / axi_gpio_1        |                   |               axi_dma_0                |
|  ch1 out -> soft_rst (1-bit)         |                   |   MM2S (32-bit)   |   S2MM (32-bit)    |
|  ch1 in  <- status[31:0] (32-bit)    |                   +----------------------------------------+
+--------------------------------------+                             |               ^
         |                            ^                              v (s_axis)      | (m_axis)
         |                            |                    +----------------------------------------+
         +----------------------------|------------------->|           jpeg_encoder_top           |
                                      +--------------------|          (PL Fabric @ 100 MHz)         |
                                                           +----------------------------------------+
```

### Architectural Partitioning Rationale

Rather than forcing variable-rate byte stuffing and static file-container formatting into RTL state machines, the workload is partitioned across the AXI4-Stream boundary where raw entropy-coded scan words emerge:

| Pipeline Stage | Domain | Implementation | Engineering Rationale |
| :--- | :---: | :--- | :--- |
| **Image Fitting & 32-Bit Word Packing** | PS | Python / Pillow / NumPy | Adapts arbitrary source resolutions (`resize`, `crop`, or `pad`) to the hardware's compile-time frame size (`1920 × 1072`) and packs RGB pixels into little-endian 32-bit words (`R \| G<<8 \| B<<16`). |
| **RGB $\rightarrow$ YCbCr & 4:2:0 Subsampling** | PL | `rgb2ycbcr`, `chroma_subsample` | Deterministic pixel-rate arithmetic; halves horizontal and vertical chroma resolution immediately, reducing total sample volume by **50%** (`3` channels $\to$ `1.5` samples/pixel). |
| **MCU Buffering & Separable 2D-DCT** | PL | `mcu_buffer`, `dct_top` | Compute-bound $8 \times 8$ row/column transforms executed in pipelined fixed-point DSP stages at 1 sample/cycle. |
| **Quantization & Zigzag Reordering** | PL | `quantizer`, `zigzag` | Multiplier-shift division and double-buffered $8 \times 8$ block traversal without stalling upstream stages. |
| **DPCM, RLE, Huffman & Bit Packing** | PL | `rle_dpcm`, `huff_encode`, `bit_packer` | Bit-level variable-length code concatenation into aligned 32-bit AXI4-Stream words with hardware byte counting and overflow telemetry. |
| **Byte Stuffing & JFIF Framing** | PS | Python (`build_jpeg`) | Decouples data-dependent `0xFF` $\to$ `0xFF00` byte expansion from the PL packer; ARM prepends `SOI`/`APP0`/`DQT`/`SOF0`/`DHT`/`SOS`, stuffs `0xFF` bytes, and appends `EOI` in ~11–26 ms. |

---

## 2. End-to-End JPEG Compression Pipeline

For a `1920 × 1072` frame, the pipeline processes **`2,058,240` RGB pixels** grouped into **`8,040` Minimum Coded Units (MCUs)** (`120 × 67` macroblocks of `16 × 16` pixels). Under 4:2:0 chroma subsampling, each MCU expands into **six $8 \times 8$ blocks** ($Y_0, Y_1, Y_2, Y_3, C_b, C_r$), totaling **`48,240` $8 \times 8$ blocks** (`3,087,360` DCT coefficients) per frame.

### Stage-by-Stage RTL & Software Breakdown

1. **Pixel Unpacking & ITU-R BT.601 Color Conversion (`rgb_to_ycbcr.v` $\to$ `rgb2ycbcr`):**
   * Unpacks `s_axis_tdata[7:0]` ($R$), `[15:8]` ($G$), and `[23:16]` ($B$).
   * Computes luminance ($Y$) and level-shifted chrominance ($C_b, C_r \in [0, 255]$) using scaled integer constants and arithmetic right-shifts:
     $$Y = \left(77R + 150G + 29B + 128\right) \gg 8$$
     $$C_b = \left(-43R - 85G + 128B + 128\right) \gg 8 + 128$$
     $$C_r = \left(128R - 107G - 21B + 128\right) \gg 8 + 128$$
2. **4:2:0 Chrominance Subsampling (`chroma_subsample.v` $\to$ `chroma_subsample`):**
   * Retains full-resolution $Y$ samples on every pixel clock while buffering across scanlines (`IMG_W = 1920`) to average $2 \times 2$ blocks of $C_b$ and $C_r$ samples into single decimated chroma values.
3. **MCU Reordering & Separable 2D-DCT (`dct_top.v` $\to$ `mcu_buffer`, `dct1d`, `dct_transpose`):**
   * **`mcu_buffer`:** Accumulates 16 scanlines of $Y$ and 8 scanlines of subsampled $C_b/C_r$ to emit six contiguous $8 \times 8$ blocks per MCU in standard JPEG scan order: $Y_0$ (top-left), $Y_1$ (top-right), $Y_2$ (bottom-left), $Y_3$ (bottom-right), $C_b$, and $C_r$.
   * **Level Shift:** Subtracts `128` from each unsigned 8-bit sample (`[-128, +127]`) to center energy around zero prior to the DCT.
   * **Row 1D-DCT (`dct1d`, `IN_W=8, OUT_W=14, PASS2=0`):** Applies an 8-point fixed-point 1D-DCT butterfly across each row of 8 samples.
   * **Ping-Pong Transpose (`dct_transpose`, `DATA_W=14`):** Writes row-transformed vectors into Bank A while simultaneously reading column-major vectors from Bank B.
   * **Column 1D-DCT (`dct1d`, `IN_W=14, OUT_W=16, PASS2=1`):** Completes the separable 2D transform:
     $$F(u, v) = \frac{1}{4} C(u)C(v) \sum_{x=0}^{7} \sum_{y=0}^{7} f(x, y) \cos\!\left(\frac{(2x+1)u\pi}{16}\right) \cos\!\left(\frac{(2y+1)v\pi}{16}\right)$$
4. **Fixed-Point Reciprocal Quantization (`quantizer.v` + `jpeg_tables.v: quant_rom`):**
   * Divides each 16-bit frequency coefficient $F(u, v)$ by its corresponding entry $Q(u, v)$ in the standard ITU-T T.81 Annex K luminance (`QY`) or chrominance (`QC`) matrix using precomputed fixed-point reciprocals (`(coeff * inv_q + round) >>> shift`), discarding high-frequency psychovisual detail while avoiding multi-cycle hardware dividers.
5. **Double-Buffered Zigzag Reordering (`zigzag.v` $\to$ `zigzag`):**
   * Reorders each quantized $8 \times 8$ block from row-major raster order into diagonal zigzag order (`(0,0), (0,1), (1,0), (2,0), (1,1), ...`) so non-zero low-frequency coefficients cluster at the start of the block and trailing zeros form long contiguous runs.
   * Uses dual ping-pong $64$-entry block memories so `quantizer` writes block $k+1$ concurrently while `rle_dpcm` reads block $k$.
6. **DC DPCM & AC Run-Length Encoding (`rle_dpcm.v` $\to$ `rle_dpcm`):**
   * **DC Terms ($k = 0$):** Computes $\Delta\text{DC} = \text{DC}_i - \text{DC}_{i-1}$ using three independent predictor registers ($Y$, $C_b$, $C_r$) initialized to `0` on `soft_rst`. Encodes the bit-length category `SIZE` (`0..11`) and one's-complement amplitude bits.
   * **AC Terms ($k = 1..63$):** Counts consecutive zero coefficients (`RUNLENGTH` $\in [0, 15]$) preceding each non-zero coefficient (`SIZE` $\in [1, 10]$):
     * Emits `(15, 0)` (**ZRL** — Zero Run Length) for every run of 16 consecutive zeros.
     * Emits `(0, 0)` (**EOB** — End of Block) immediately when all remaining coefficients in the block are zero.
7. **Canonical Huffman Entropy Coding (`huff_encode.v` + `jpeg_tables.v: huff_rom`):**
   * Looks up each `(RUNLENGTH, SIZE)` symbol in four standard ITU-T T.81 Annex K ROM tables (`DC_LUM`, `AC_LUM`, `DC_CHR`, `AC_CHR`) and concatenates the variable-length Huffman code prefix with the raw amplitude bits.
8. **32-Bit Word Packing & Elastic Output FIFO (`bit_packer.v` $\to$ `bit_packer`):**
   * Shifts variable-width codewords (`1..26` bits) into a 64-bit barrel-shifter accumulator, emitting aligned 32-bit little-endian words (`byte 0` in `[7:0]`, `byte 3` in `[31:24]`) into a 512-word (`FIFO_AW = 9`) output FIFO.
   * On the final MCU of the frame, pads any partial trailing byte with `1` bits (`0x7F` / `0x3F` / etc. per ITU-T T.81 Section F.1.2.3), sets exact byte valid strobes on `m_axis_tkeep[3:0]`, and asserts `m_axis_tlast` to terminate the AXI DMA `S2MM` transfer cleanly.
9. **PS-Side Byte Stuffing & JFIF Container Framing (`build_jpeg` in Python):**
   * Reads `scan_bytes = status[23:0]` from `axi_gpio_1` and slices the exact raw scan payload from DDR3.
   * Replaces every literal `0xFF` data byte with `0xFF00` (`raw_scan.replace(b"\xff", b"\xff\x00")`) so no entropy-coded byte sequence can be misinterpreted as a JPEG marker.
   * Wraps the stuffed scan stream with `SOI` (`0xFFD8`), `APP0` (`JFIF 1.01`), zigzag-ordered `DQT` (`QY`, `QC`), `SOF0` (8-bit baseline, `1920 × 1072`, 4:2:0 sampling factors `0x22`/`0x11`/`0x11`), `DHT` (all four Annex K tables), `SOS`, and `EOI` (`0xFFD9`).

---

## 3. Zero-Stall Microarchitecture & Pipeline Flow

```
s_axis[31:0] ---> [rgb2ycbcr] ---> [chroma_subsample] ---> [mcu_buffer]
                                                                |
   +------------------------------------------------------------+
   v
[dct1d (Row)] ---> [dct_transpose (Ping-Pong)] ---> [dct1d (Col)] ---> [quantizer]
                                                                            |
   +------------------------------------------------------------------------+
   v
[zigzag (Ping-Pong)] ---> [rle_dpcm] ---> [huff_encode] ---> [bit_packer + 512x32 FIFO] ---> m_axis[31:0]
```

### How Zero-Stall Streaming Is Achieved

* **Theoretical vs. Measured Cycle Efficiency:** A `1920 × 1072` frame contains `2,058,240` pixels, which requires `20.582 ms` at a strict `100 MHz` (`10 ns`/pixel) streaming rate. Across both `big_building.ppm` and `big_tree.ppm`, the measured end-to-end hardware DMA + encode time is **21.93 ms** (**93.88 Mpixels/s**)—accounting for ~1.35 ms of initial line-buffer fill, pipeline latency, and AXI DMA descriptor setup/teardown, with **zero pipeline stalls** during active frame streaming.
* **Data-Independent Execution Time:** Whether encoding dense architectural edges (`270,720` compressed scan bytes) or high-frequency foliage (`233,933` compressed scan bytes), hardware execution time remains constant at **21.93 ms**, proving that bursty variable-length Huffman output does not back-pressure the front-end pixel datapath.
* **Four Key Anti-Stall Mechanisms:**
  1. **Single-Cycle Multiplier-Shift Arithmetic:** Eliminates multi-cycle division latency in color conversion, 1D-DCT butterflies, and quantization.
  2. **Ping-Pong Transpose Memory (`dct_transpose`):** Decouples row-wise DCT writes from column-wise DCT reads so `dct1d` Pass 1 and Pass 2 run concurrently without idle bubbles.
  3. **Ping-Pong Zigzag Buffer (`zigzag`):** Decouples raster-order quantization writes from diagonal zigzag reads so `rle_dpcm` drains block $k$ while `quantizer` fills block $k+1$.
  4. **512-Word Output FIFO (`bit_packer`, `FIFO_AW = 9`):** Absorbs transient DDR3 `S_AXI_HP0` arbitration delays and variable-length Huffman word bursts, backed by sticky overflow detectors (`status[24]` and `status[25]`).

---

## 4. Vivado Block Design, AXI Interfaces & Register Map

### Top-Level RTL Port Interface (`jpeg_encoder_top`)

| Port / Bus | Width | Direction | Clock / Domain | Description |
| :--- | :---: | :---: | :--- | :--- |
| `aclk` | 1 | Input | `FCLK_CLK0` (`100 MHz`) | Synchronous PL system clock shared across DMA, GPIOs, and RTL. |
| `aresetn` | 1 | Input | `peripheral_aresetn` | Active-low synchronous hardware reset from Processor System Reset. |
| `soft_rst` | 1 | Input | `axi_gpio_0` (`ch1[0]`) | Active-high software reset pulsed before each frame to clear counters, FIFOs, and DC predictors. |
| `s_axis_*` | 32 + ctrl | Input | AXI4-Stream Slave | Incoming pixel stream (`tdata[23:0] = {B, G, R}`, `tvalid`, `tready`, `tlast`). |
| `m_axis_*` | 32 + ctrl | Output | AXI4-Stream Master | Outgoing compressed scan words (`tdata[31:0]`, `tkeep[3:0]`, `tvalid`, `tready`, `tlast`). |
| `status[31:0]` | 32 | Output | `axi_gpio_1` (`ch1[31:0]`) | Telemetry word reporting byte count and sticky overflow flags. |

### Telemetry Register Layout (`axi_gpio_1`, Channel 1)

| Bits | Field | Access | Description |
| :---: | :--- | :---: | :--- |
| `[23:0]` | `scan_byte_count` | Read-Only | Exact number of raw compressed bytes emitted by `bit_packer` for the completed frame (up to 16 MB). |
| `[24]` | `zigzag_overflow` | Read-Only (Sticky) | Asserts `1` if `quantizer` attempts to write while both ping-pong zigzag buffers are full (`0` = clean). |
| `[25]` | `fifo_overflow` | Read-Only (Sticky) | Asserts `1` if `bit_packer` attempts to push when the 512-word output FIFO is full (`0` = clean). |
| `[31:26]` | `reserved` | Read-Only | Tied to `0`. |

### Vivado IP Integrator Configuration (`design_1`)

* **`processing_system7_0` (ZYNQ7 Processing System):**
  * `FCLK_CLK0`: Enabled at **100 MHz**.
  * `M_AXI_GP0`: Master AXI4-Lite interface mapped to `axi_dma_0`, `axi_gpio_0` (`0x4120_0000`), and `axi_gpio_1` (`0x4121_0000`).
  * `S_AXI_HP0`: 64-bit High-Performance slave interface mapped to DDR3 (`0x0000_0000`, `512 MB` range) via `axi_mem_intercon`.
* **`axi_dma_0` (AXI Direct Memory Access):**
  * **Enable Scatter Gather Engine:** Unchecked (Simple Register Mode).
  * **Width of Buffer Length Register:** `26` bits (supports single-transfer payloads up to $64\text{ MB}$, comfortably exceeding the `1920 × 1072 × 4 = 8,232,960`-byte input frame).
  * **Memory Map Data Width (`MM2S` & `S2MM`):** `64` bits (matches `S_AXI_HP0` for burst efficiency).
  * **Stream Data Width (`MM2S` & `S2MM`):** `32` bits, **Allow Unaligned Transfers (DRE)** enabled on both channels.
* **`axi_gpio_0`:** **All Outputs**, **GPIO Width = `1`**, wired to `jpeg_encoder_top_0/soft_rst`.
* **`axi_gpio_1`:** **All Inputs**, **GPIO Width = `32`**, wired to `jpeg_encoder_top_0/status[31:0]`.

---

## 5. Hardware Implementation & Timing Closure (Vivado 2026.1)

Synthesized and implemented for `xc7z020clg400-1` at **100 MHz** (`10.000 ns` clock period) with zero timing or routing violations:

| Metric | Value | Status / Notes |
| :--- | :---: | :--- |
| **Target Clock Frequency** | `100.0 MHz` (`10.000 ns`) | Single synchronous clock domain (`FCLK_CLK0`) |
| **Worst Negative Slack (WNS)** | **`+0.150 ns`** | Setup timing met (`TNS = 0.000 ns`) |
| **Worst Hold Slack (WHS)** | **`+0.027 ns`** | Hold timing met (`THS = 0.000 ns`) |
| **Failed Routes** | **`0`** | Clean routing across all interconnects and DSP blocks |
| **Block RAM (36 Kb Tiles)** | **`30.5` / `140` (`21.8%`)** | `28.5` tiles in `jpeg_encoder_top` (line buffers & FIFOs), `2.0` tiles in `axi_dma_0` |
| **UltraRAM (URAM)** | **`0`** | Not present on Zynq-7020 |
| **Estimated Total On-Chip Power** | **`1.765 W`** | Combined PS + PL dynamic and static power |

---

## 6. Measured Performance & Quality Benchmarks on PYNQ-Z2

Evaluated on physical PYNQ-Z2 hardware comparing the PL accelerator against Pillow / C-optimized `libjpeg` (`quality=50`, `subsampling=2` [4:2:0], `optimize=False`, identical ITU-T T.81 Annex K quantization and Huffman tables) on the ARM Cortex-A9 PS:

| Test Image | Source Resolution | Fitted Frame (`W×H`) | Raw RGB Size | PL JFIF Size | `libjpeg` Size | Compression Ratio | Decoded PSNR | PL Encode Time (Best-of-3) | ARM `libjpeg` Time (Best-of-3) | Hardware Speedup |
| :--- | :---: | :---: | :---: | :---: | :---: | :---: | :---: | :---: | :---: | :---: |
| **`big_building.ppm`** | `7216 × 5412` (`39.05 MP`) | `1920 × 1072` | `6,174,720 B` | **`272,288 B`** | `272,244 B` | **`22.68×`** | **`29.74 dB`** | **`21.93 ms`** (`93.88 MP/s`) | `166.74 ms` (`12.34 MP/s`) | **`7.6×`** |
| **`big_tree.ppm`** | `6088 × 4550` (`27.70 MP`) | `1920 × 1072` | `6,174,720 B` | **`235,146 B`** | `235,168 B` | **`26.26×`** | **`28.25 dB`** | **`21.93 ms`** (`93.87 MP/s`) | `164.09 ms` (`12.54 MP/s`) | **`7.5×`** |

### Key Takeaways from Hardware Measurements

* **Bit-Stream Fidelity:** Compressed JFIF output sizes match C-optimized `libjpeg` within **`+44 bytes` (`+0.016%`)** on `big_building.ppm` (`270,720` raw scan bytes) and **`-22 bytes` (`-0.009%`)** on `big_tree.ppm` (`233,933` raw scan bytes), confirming exact Annex K Huffman table alignment and minimal fixed-point quantization variance.
* **Real-Time 1080p Frame Rate:** At **21.93 ms/frame** (**45.6 fps**), the accelerator easily satisfies real-time 1080p30 (`33.3 ms`/frame) video encoding constraints while leaving the ARM Cortex-A9 cores free for networking, storage, or JFIF container framing (`11.20–26.10 ms` in pure Python).
* **Host Preprocessing Overhead Note:** When feeding multi-megapixel raw `.ppm` files (`7216 × 5412`, `112 MB`), CPU Lanczos downscaling on the ARM processor takes `~9–16 s`; for native `1920 × 1072` frames, total end-to-end latency (pixel pack + DMA + PL encode + JFIF framing) is under **60 ms**.

---

## 7. Repository Structure

```text
JPEG_Encoder/
├── RTL/
│   ├── jpeg_encoder_top.v       # Top-level AXI4-Stream encoder wrapper (W=1920, H=1072, FIFO_AW=9)
│   ├── rgb_to_ycbcr.v           # Fixed-point ITU-R BT.601 RGB -> YCbCr converter
│   ├── chroma_subsample.v       # 4:2:0 line-buffered chroma decimator
│   ├── mcu_buffer.v             # 16x16 MCU block organizer (Y0, Y1, Y2, Y3, Cb, Cr)
│   ├── dct_top.v                # Separable 2D-DCT wrapper
│   ├── dct1d.v                  # 8-point 1D-DCT butterfly stage (Pass 1 & Pass 2)
│   ├── dct_transpose.v          # Ping-pong 8x8 transpose memory
│   ├── quantizer.v              # Fixed-point reciprocal-multiply quantizer
│   ├── zigzag.v                 # Double-buffered 8x8 zigzag scanner
│   ├── rle_dpcm.v               # DC DPCM & AC Run-Length Encoder
│   ├── huff_encode.v            # Variable-length Annex K Huffman encoder
│   ├── bit_packer.v             # 32-bit word packer & 512-word elastic output FIFO
│   └── jpeg_tables.v            # Standard Annex K quantization (quant_rom) & Huffman (huff_rom) ROMs
├── jpeg_tables.py               # Python reference quantization & Huffman tables
├── jpeg_encoder_pynq.ipynb      # Self-contained PYNQ-Z2 DMA driver, JFIF framer & benchmark notebook
├── output.jpg                   # Hardware-encoded JFIF output (big_building.ppm)
├── output_tree.jpg              # Hardware-encoded JFIF output (big_tree.ppm)
└── README.md
```

---

## 8. Building & Deploying on the PYNQ-Z2

### Step 1: Export Overlay Files from Vivado
1. Open the Vivado project (`JPEG_Encoder_RTL.xpr`) targeting `xc7z020clg400-1` and run **Generate Bitstream** (`design_1_wrapper` set as Top).
2. Copy and rename both generated artifacts into a single folder with matching base names:
   * `JPEG_Encoder_RTL.runs/impl_1/design_1_wrapper.bit` $\rightarrow$ **`jpeg_enc.bit`**
   * `JPEG_Encoder_RTL.gen/sources_1/bd/design_1/hw_handoff/design_1.hwh` $\rightarrow$ **`jpeg_enc.hwh`**

### Step 2: Boot PYNQ-Z2 & Upload Artifacts
1. Set jumper **JP4** to **SD** (with the PYNQ Linux microSD card inserted) and power on the board.
2. Connect via Ethernet and open Jupyter Notebook in your browser (`http://192.168.2.99:9090` over direct static Ethernet `192.168.2.1/24`, or `http://pynq:9090` on a router; password: `xilinx`).
3. Upload **`jpeg_enc.bit`**, **`jpeg_enc.hwh`**, **`jpeg_encoder_pynq.ipynb`**, and your test image into the same folder.

### Step 3: Execute & Download Compressed JPEGs
1. Open `jpeg_encoder_pynq.ipynb`, set `INPUT_IMAGE` in Cell 1, and run all cells (`Cell → Run All`).
2. `Overlay("jpeg_enc.bit")` programs the PL fabric over PCAP, streams the frame through `axi_dma_0`, verifies zero overflow flags (`status[25:24] == 2'b00`), assembles the JFIF file (`output.jpg`), and renders a clickable download link alongside PSNR and throughput metrics.
