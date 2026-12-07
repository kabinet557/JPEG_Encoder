`timescale 1ns / 1ps

module quantizer #(
    parameter TAG_W = 6
) (
    input  wire clk,
    input  wire rst,
    input  wire in_valid,
    input  wire [127:0] in_data, // one column of dct coeffs, 8 x 16 bit, lane v = vertical frequency
    input  wire [TAG_W-1:0] in_tag,
    output wire out_valid,
    output wire [95:0] out_data, // quantized column, 8 x 12 bit, same order and tag as the input
    output wire [TAG_W-1:0] out_tag
);

    // dct output is 8x the orthonormal dct, so we divide by 8*Q and round half away from zero
    // division is done as a multiply by R = ceil(2^26 / 8Q): q = sign(F) * (((|F| + 4Q) * R) >> 26)
    // this matches F / 8Q rounded exactly for |F| < 2^15 (checked by brute force in gen_verilog_tables.py)
    // one 15x24 multiply per lane so each lane fits in a single DSP48
    // AC results get clamped to +/-1023, DC to +/-2047
    // S1 |F|, sign, rom lookup -> S2 |F| + 4Q -> S3 multiply by R -> S4 shift, clamp, sign (4 clocks)

    //column position inside the block, tag[0] marks the first column
    reg [2:0] col_q;
    wire [2:0] col = in_tag[0] ? 3'd0 : col_q;
    wire chroma = (in_tag[3:2] != 2'd0);

    always @(posedge clk) begin
        if (rst)
            col_q <= 3'd0;
        else if (in_valid)
            col_q <= col + 3'd1;
    end

    reg k0_1, k0_2, k0_3; // "this is column 0", delayed to line up with each stage
    reg [3:0] v_pipe;
    reg [TAG_W-1:0] g1, g2, g3, g4;

    always @(posedge clk) begin
        k0_1 <= (col == 3'd0);
        k0_2 <= k0_1;
        k0_3 <= k0_2;
        g1 <= in_tag;
        g2 <= g1;
        g3 <= g2;
        g4 <= g3;
    end

    always @(posedge clk) begin
        if (rst)
            v_pipe <= 4'b0000;
        else
            v_pipe <= {v_pipe[2:0], in_valid};
    end

    genvar li;
    generate
        for (li = 0; li < 8; li = li + 1) begin : lane
            wire signed [15:0] f = in_data[16*li +: 16];

            // lane number as a plain constant (no part-select of the genvar, which Vivado rejects)
            localparam [2:0] LANE = li;

            //small rom per lane, gives R and 4Q for this lane's (chroma, column)
            wire [23:0] rc;
            wire [9:0] hf;
            quant_rom u_rom (.chroma(chroma), .v(LANE), .k(col), .recip(rc), .half(hf));

            wire [15:0] absf = f[15] ? -f : f;

            reg neg1, neg2, neg3;
            reg [14:0] mag1, n2;
            reg [23:0] rc1, rc2;
            reg [9:0] hf1;
            reg [38:0] p3;
            reg signed [11:0] q4;

            wire [12:0] qm = p3[38:26]; // the >> 26
            // only the DC position (lane 0, column 0) can go up to +/-2047, decided at elaboration
            wire [12:0] lim;
            if (li == 0) begin : g_lim_dc
                assign lim = k0_3 ? 13'd2047 : 13'd1023;
            end
            else begin : g_lim_ac
                assign lim = 13'd1023;
            end
            wire [12:0] qc = (qm > lim) ? lim : qm;

            always @(posedge clk) begin
                // S1
                neg1 <= f[15];
                mag1 <= absf[14:0];
                rc1 <= rc;
                hf1 <= hf;
                // S2
                neg2 <= neg1;
                n2 <= mag1 + hf1;
                rc2 <= rc1;
                // S3
                neg3 <= neg2;
                p3 <= n2 * rc2;
                // S4
                q4 <= neg3 ? -qc[11:0] : qc[11:0];
            end

            assign out_data[12*li +: 12] = q4;
        end
    endgenerate

    assign out_valid = v_pipe[3];
    assign out_tag = g4;

endmodule
