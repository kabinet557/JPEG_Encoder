`timescale 1ns / 1ps

module dct_transpose #(
    parameter DATA_W = 14,
    parameter TAG_W  = 6
) (
    input  wire clk,
    input  wire rst,
    input  wire in_valid,
    input  wire [8*DATA_W-1:0] in_data,//one row of coeff data coming in
    input  wire [TAG_W-1:0] in_tag, //tag representing which block we're on, whihch row and which component( Y, Cb or Cr)
    output reg out_valid,
    output reg  [8*DATA_W-1:0] out_data,
    output reg  [TAG_W-1:0] out_tag
);

    // two banks of 64 values; element (r, c) of bank b lives at bit (r*8 + c) * DATA_W
    reg [64*DATA_W-1:0] bank0, bank1;
    reg [2:0] wr_row_q;
    reg wr_half;
    wire [2:0] wr_row  = in_tag[0] ? 3'd0 : wr_row_q;
    wire blk_end = in_valid && (wr_row == 3'd7);

    integer k;
    always @(posedge clk) begin
        if (in_valid) begin
            for (k = 0; k < 8; k = k + 1) begin
                if (!wr_half) 
                    bank0[(wr_row*8 + k)*DATA_W +: DATA_W] <= in_data[k*DATA_W +: DATA_W];
                else          
                    bank1[(wr_row*8 + k)*DATA_W +: DATA_W] <= in_data[k*DATA_W +: DATA_W];
            end
        end
    end

    reg rd_active;
    reg [2:0] rd_col;
    reg rd_half;
    reg [TAG_W-1:0] rd_tag;

    always @(posedge clk) begin
        if (rst) begin
            wr_row_q  <= 3'd0;
            wr_half   <= 1'b0;
            rd_active <= 1'b0;
            rd_col    <= 3'd0;
            rd_half   <= 1'b0;
        end else begin
            if (in_valid) begin
                wr_row_q <= wr_row + 3'd1;
                if (wr_row == 3'd7)
                    wr_half <= ~wr_half;
            end

            if (blk_end) begin 
                rd_active <= 1'b1;
                rd_col <= 3'd0;
                rd_half <= wr_half;
                rd_tag <= in_tag;
            end 
            else if (rd_active) begin
                if (rd_col == 3'd7) 
                    rd_active <= 1'b0;
                    rd_col <= rd_col + 3'd1;
            end
        end
    end

    // ---- column select (8:1 per bit), registered output ------------------------------------
    reg [8*DATA_W-1:0] col_data;
    integer r;
    always @* begin
        for (r = 0; r < 8; r = r + 1) begin
            if (!rd_half) 
                col_data[r*DATA_W +: DATA_W] = bank0[(r*8 + rd_col)*DATA_W +: DATA_W];
            else         
                col_data[r*DATA_W +: DATA_W] = bank1[(r*8 + rd_col)*DATA_W +: DATA_W];
        end
    end

    always @(posedge clk) begin
        if (rst) 
            out_valid <= 1'b0;
        else     
            out_valid <= rd_active;
        out_data <= col_data;
        out_tag  <= {rd_tag[TAG_W-1:2], (rd_col == 3'd7), (rd_col == 3'd0)};
    end

endmodule