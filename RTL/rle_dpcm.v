`timescale 1ns / 1ps

module rle_dpcm #(
    parameter SLOT_W = 4
) (
    input  wire clk,
    input  wire rst,
    input  wire blk_avail,
    input  wire [63:0] head_zmask, // nonzero map of the block from zigzag, in zigzag order
    input  wire [1:0] head_comp,
    input  wire head_last,
    input  wire [SLOT_W-1:0] head_slot,
    output wire blk_pop,
    output wire [SLOT_W-1:0] rd_slot,
    output wire [5:0] rd_zidx,
    input  wire [11:0] rd_val,
    output reg sym_valid,
    output reg  [7:0] sym_byte, // huffman symbol, {run, size} for AC, size for DC
    output reg sym_dc,
    output reg sym_chroma,
    output reg  [10:0] sym_amp, // amplitude bits that go after the huffman code
    output reg  [3:0] sym_alen,
    output reg sym_last
);

    localparam [1:0] K_DC = 2'd0, K_AC = 2'd1, K_ZRL = 2'd2, K_EOB = 2'd3;

    // Stage A: symbol decision
    // only the nonzero coeffs get visited, one symbol per cycle, zeros are skipped using the mask
    reg in_blk;
    reg [62:0] rem; // AC nonzero bits that havent been sent yet
    reg [5:0] last_pos; // zigzag position of the last coeff sent
    reg [1:0] cur_comp;
    reg cur_last;
    reg [SLOT_W-1:0] cur_slot;

    // priority encoder, finds the lowest nonzero AC still left
    reg [5:0] fidx;
    reg fany;
    integer j;
    always @* begin
        fany = 1'b0;
        fidx = 6'd0;
        for (j = 62; j >= 0; j = j - 1) begin
            if (rem[j]) begin
                fany = 1'b1;
                fidx = j;
            end
        end
    end

    wire [5:0] zz = fidx + 6'd1; // rem starts at AC1 so add 1 to get the zigzag index
    wire [5:0] gap = zz - last_pos - 6'd1; // run of zeros before this coeff
    wire is_zrl = fany && (gap >= 6'd16); // run too long for 4 bits, send ZRL(16 zeros) first
    wire is_ac = fany && !is_zrl;

    assign blk_pop = in_blk && (!fany || (is_ac && zz == 6'd63));

    reg a_valid, a_last;
    reg [1:0] a_kind, a_comp;
    reg [5:0] a_idx;
    reg [3:0] a_run;
    reg [SLOT_W-1:0] a_slot;

    always @(posedge clk) begin
        if (rst) begin
            in_blk <= 1'b0;
            a_valid <= 1'b0;
            rem <= 63'd0;
            last_pos <= 6'd0;
        end
        else begin
            a_valid <= 1'b0;
            if (!in_blk) begin
                if (blk_avail) begin //new block, DC always goes out first
                    a_valid <= 1'b1;
                    a_kind <= K_DC;
                    a_idx <= 6'd0;
                    a_run <= 4'd0;
                    a_slot <= head_slot;
                    a_comp <= head_comp;
                    a_last <= 1'b0;
                    rem <= head_zmask[63:1];
                    last_pos <= 6'd0;
                    cur_slot <= head_slot;
                    cur_comp <= head_comp;
                    cur_last <= head_last;
                    in_blk <= 1'b1;
                end
            end
            else begin
                a_valid <= 1'b1;
                a_slot <= cur_slot;
                a_comp <= cur_comp;
                a_last <= 1'b0;
                a_idx <= 6'd0;
                a_run <= 4'd0;
                if (!fany) begin // nothing left, end of block
                    a_kind <= K_EOB;
                    a_last <= cur_last;
                    in_blk <= 1'b0;
                end
                else if (is_zrl) begin
                    a_kind <= K_ZRL;
                    a_run <= 4'd15;
                    last_pos <= last_pos + 6'd16;
                end
                else begin
                    a_kind <= K_AC;
                    a_idx <= zz;
                    a_run <= gap[3:0];
                    last_pos <= zz;
                    rem[fidx] <= 1'b0;
                    if (zz == 6'd63) begin // last coeff is nonzero, so no EOB needed
                        a_last <= cur_last;
                        in_blk <= 1'b0;
                    end
                end
            end
        end
    end

    // Stage B: coefficient read
    // zigzag gives back rd_val one cycle later, so the control just gets delayed by one
    assign rd_slot = a_slot;
    assign rd_zidx = a_idx;

    reg b_valid, b_last;
    reg [1:0] b_kind, b_comp;
    reg [3:0] b_run;

    always @(posedge clk) begin
        if (rst)
            b_valid <= 1'b0;
        else
            b_valid <= a_valid;
        b_kind <= a_kind;
        b_comp <= a_comp;
        b_run <= a_run;
        b_last <= a_last;
    end

    // Stage C: DC difference, size, amplitude
    // DC is coded as difference from previous DC of the same component(dpcm)
    reg signed [11:0] pred_y, pred_cb, pred_cr;

    wire is_dc = (b_kind == K_DC);
    wire has_val = is_dc || (b_kind == K_AC);

    wire signed [11:0] pv = (b_comp == 2'd0) ? pred_y : (b_comp == 2'd1) ? pred_cb : pred_cr;
    wire signed [12:0] dcdiff = $signed({rd_val[11], rd_val}) - $signed({pv[11], pv});
    wire signed [12:0] val = is_dc ? dcdiff : $signed({rd_val[11], rd_val});
    wire [11:0] absv = val[12] ? -val[11:0] : val[11:0];

    // number of bits needed for the magnitude, this is the jpeg "size" category
    function [3:0] bitlen;
        input [11:0] x;
        integer n;
        begin
            bitlen = 4'd0;
            for (n = 0; n < 12; n = n + 1) begin
                if (x[n])
                    bitlen = n + 1;
            end
        end
    endfunction

    //negative values are sent as ones complement of the magnitude, cut to size bits
    wire [3:0] size = bitlen(absv);
    wire [11:0] smask = (12'd1 << size) - 12'd1;
    wire [11:0] amp = val[12] ? (~absv & smask) : absv;

    always @(posedge clk) begin
        if (rst) begin
            sym_valid <= 1'b0;
            pred_y <= 12'sd0;
            pred_cb <= 12'sd0;
            pred_cr <= 12'sd0;
        end
        else begin
            sym_valid <= b_valid;
            if (b_valid && is_dc) begin
                case (b_comp)
                    2'd0: pred_y <= rd_val;
                    2'd1: pred_cb <= rd_val;
                    default: pred_cr <= rd_val;
                endcase
            end
            if (b_valid && b_last) begin // end of image, predictors go back to 0
                pred_y <= 12'sd0;
                pred_cb <= 12'sd0;
                pred_cr <= 12'sd0;
            end
        end
        sym_byte <= is_dc ? {4'h0, size} :
                    (b_kind == K_AC) ? {b_run, size} :
                    (b_kind == K_ZRL) ? 8'hF0 : 8'h00;
        sym_dc <= is_dc;
        sym_chroma <= (b_comp != 2'd0);
        sym_amp <= has_val ? amp[10:0] : 11'd0;
        sym_alen <= has_val ? size : 4'd0;
        sym_last <= b_last;
    end

endmodule
