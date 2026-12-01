`timescale 1ns / 1ps

module dct1d #(
    parameter IN_W   = 8,
    parameter OUT_W  = 14,
    parameter PASS2  = 0,
    parameter TAG_W  = 6
) (
    input  wire clk,
    input  wire rst,
    input  wire in_valid,
    input  wire [8*IN_W-1:0] in_data,
    input  wire [TAG_W-1:0] in_tag,
    output wire out_valid,
    output wire [8*OUT_W-1:0] out_data,
    output wire [TAG_W-1:0] out_tag
);

    // implemented loefflers dct
    //constants scaled by root 2
    //core intention is to reduce multiplications, so you add common terms and multiply them together
    //each 8x8 chunk has symmetry, for even frequencies its the same cosine term, for odd its same magnitude, opposite sign(pixels at opposite ends)
    //previous step rerduces multiplications by half, next step you can reduce 32 to 12 by, becaus you can again use those sums to create another one 
    localparam signed [17:0] K_0298  =  18'sd2446;    // 0.298631336
    localparam signed [17:0] K_0390N = -18'sd3196;    // -0.390180644
    localparam signed [17:0] K_0541  =  18'sd4433;    // 0.541196100
    localparam signed [17:0] K_0765  =  18'sd6270;    // 0.765366865
    localparam signed [17:0] K_0899N = -18'sd7373;    // -0.899976223
    localparam signed [17:0] K_1175  =  18'sd9633;    // 1.175875602
    localparam signed [17:0] K_1501  =  18'sd12299;   // 1.501321110
    localparam signed [17:0] K_1847N = -18'sd15137;   // -1.847759065
    localparam signed [17:0] K_1961N = -18'sd16069;   // -1.961570560
    localparam signed [17:0] K_2053  =  18'sd16819;   // 2.053119869
    localparam signed [17:0] K_2562N = -18'sd20995;   // -2.562915447
    localparam signed [17:0] K_3072  =  18'sd25172;   // 3.072711026

    localparam SH     = PASS2 ? 15 : 11;              // CONST_BITS +/- PASS1_BITS
    localparam DC_RSH = PASS2 ? 2  : 0;               // DC: pass 1 shifts left by 2, pass 2 descales by 2

    //wids
    localparam T_W = IN_W + 1;  // t0..t7
    localparam U_W = IN_W + 2; // t10..t13, z1..z4
    localparam V_W = IN_W + 3; // 4-input sums
    localparam P_W = IN_W + 19;// product of a V_W value and a 16-bit constant
    localparam S_W = P_W + 3; // sum of up to 4 products and the rounding constant
    localparam DC_W = OUT_W + DC_RSH;

    localparam signed [S_W-1:0] RND = (1 <<< (SH - 1));

    // unpacking
    wire signed [IN_W-1:0] x0 = in_data[0*IN_W +: IN_W];
    wire signed [IN_W-1:0] x1 = in_data[1*IN_W +: IN_W];
    wire signed [IN_W-1:0] x2 = in_data[2*IN_W +: IN_W];
    wire signed [IN_W-1:0] x3 = in_data[3*IN_W +: IN_W];
    wire signed [IN_W-1:0] x4 = in_data[4*IN_W +: IN_W];
    wire signed [IN_W-1:0] x5 = in_data[5*IN_W +: IN_W];
    wire signed [IN_W-1:0] x6 = in_data[6*IN_W +: IN_W];
    wire signed [IN_W-1:0] x7 = in_data[7*IN_W +: IN_W];

    // S1
    reg signed [T_W-1:0] t0, t1, t2, t3, t4, t5, t6, t7;

    // S2
    reg signed [U_W-1:0] t10, t11, t12, t13, z1, z2, z3, z4;
    reg signed [V_W-1:0] e_sum, z34; 
    reg signed [T_W-1:0] d4, d5, d6, d7;        
    //S3
    reg signed [P_W-1:0] pe1, pe2, pe3, pz5;
    reg signed [P_W-1:0] q4, q5, q6, q7, r1, r2, r3, r4;
    reg signed [V_W-1:0] s_dc0, s_dc4;
    //S4
    reg signed [S_W-1:0]  y1, y2, y3, y5, y6, y7;
    reg signed [DC_W-1:0] y0, y4;

    reg [3:0]       v_pipe;
    reg [TAG_W-1:0] g1, g2, g3, g4;

    always @(posedge clk) begin
        // S1
        t0 <= x0 + x7;   t7 <= x0 - x7;
        t1 <= x1 + x6;   t6 <= x1 - x6;
        t2 <= x2 + x5;   t5 <= x2 - x5;
        t3 <= x3 + x4;   t4 <= x3 - x4;
        g1 <= in_tag;

        // S2
        t10 <= t0 + t3;  t13 <= t0 - t3;
        t11 <= t1 + t2;  t12 <= t1 - t2;
        e_sum <= t0 + t1 - t2 - t3;
        z1 <= t4 + t7;   z2 <= t5 + t6;
        z3 <= t4 + t6;   z4 <= t5 + t7;
        z34 <= t4 + t5 + t6 + t7;
        d4 <= t4;  d5 <= t5;  d6 <= t6;  d7 <= t7;
        g2 <= g1;

        // S3
        pe1 <= e_sum * K_0541;
        pe2 <= t13 * K_0765;
        pe3 <= t12 * K_1847N;
        pz5 <= z34 * K_1175;
        q4  <= d4 * K_0298;
        q5  <= d5 * K_2053;
        q6  <= d6 * K_3072;
        q7  <= d7 * K_1501;
        r1  <= z1 * K_0899N;
        r2  <= z2 * K_2562N;
        r3  <= z3 * K_1961N;
        r4  <= z4 * K_0390N;
        s_dc0 <= t10 + t11;
        s_dc4 <= t10 - t11;
        g3 <= g2;

        // S4
        y2 <= pe1 + pe2 + RND;
        y6 <= pe1 + pe3 + RND;
        y7 <= q4 + r1 + r3 + pz5 + RND;
        y5 <= q5 + r2 + r4 + pz5 + RND;
        y3 <= q6 + r2 + r3 + pz5 + RND;
        y1 <= q7 + r1 + r4 + pz5 + RND;
        if (PASS2) begin
            y0 <= s_dc0 + 2;
            y4 <= s_dc4 + 2;
        end else begin
            y0 <= s_dc0 <<< 2;
            y4 <= s_dc4 <<< 2;
        end
        g4 <= g3;
    end

    always @(posedge clk) begin
        if (rst) v_pipe <= 4'b0000;
        else     v_pipe <= {v_pipe[2:0], in_valid};
    end

    //the descale is just choosing which bits to look at
    assign out_valid = v_pipe[3];
    assign out_tag   = g4;
    assign out_data  = {
        y7[SH +: OUT_W],
        y6[SH +: OUT_W],
        y5[SH +: OUT_W],
        y4[DC_RSH +: OUT_W],
        y3[SH +: OUT_W],
        y2[SH +: OUT_W],
        y1[SH +: OUT_W],
        y0[DC_RSH +: OUT_W]
    };

endmodule