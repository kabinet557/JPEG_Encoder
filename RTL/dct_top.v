`timescale 1ns / 1ps

module dct_top #(
    parameter W = 1920,
    parameter H = 1072  // multiples of 16
) (
    input  wire  clk,
    input  wire rst,
    input  wire  y_valid,
    input  wire [7:0] y_data,
    input  wire c_valid,
    input  wire [7:0] cb_data,
    input  wire [7:0] cr_data,
    input  wire rd_en, // back-pressure from the zigzag store (0 = pause)
    output wire [1:0] half_busy,
    output wire coef_valid,
    output wire [127:0] coef_data,
    output wire [5:0] coef_tag
);

    wire b_valid;
    wire [63:0] b_data;
    wire [5:0] b_tag;

    mcu_buffer #(.W(W), .H(H)) u_buf (
        .clk(clk), .rst(rst),
        .y_valid(y_valid), .y_data(y_data),
        .c_valid(c_valid), .cb_data(cb_data), .cr_data(cr_data),
        .out_valid(b_valid), .out_data(b_data), .out_tag(b_tag),
        .rd_en(rd_en), .half_busy(half_busy)
    );

    wire          r_valid;
    wire [111:0]  r_data;                 // 8 x 14 bit
    wire [5:0]    r_tag;

    dct1d #(.IN_W(8), .OUT_W(14), .PASS2(0), .TAG_W(6)) u_row (
        .clk(clk), .rst(rst),
        .in_valid(b_valid), .in_data(b_data), .in_tag(b_tag),
        .out_valid(r_valid), .out_data(r_data), .out_tag(r_tag)
    );

    wire          t_valid;
    wire [111:0]  t_data;
    wire [5:0]    t_tag;

    dct_transpose #(.DATA_W(14), .TAG_W(6)) u_tr (
        .clk(clk), .rst(rst),
        .in_valid(r_valid), .in_data(r_data), .in_tag(r_tag),
        .out_valid(t_valid), .out_data(t_data), .out_tag(t_tag)
    );

    dct1d #(.IN_W(14), .OUT_W(16), .PASS2(1), .TAG_W(6)) u_col (
        .clk(clk), .rst(rst),
        .in_valid(t_valid), .in_data(t_data), .in_tag(t_tag),
        .out_valid(coef_valid), .out_data(coef_data), .out_tag(coef_tag)
    );

endmodule