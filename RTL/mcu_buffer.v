`timescale 1ns / 1ps

module mcu_buffer #(
    parameter W = 1920,
    parameter H = 1080 - 1080 % 16
) (
    input wire clk,
    input wire rst,
    input wire y_valid,
    input wire [7:0] y_data,
    input wire c_valid,
    input wire [7:0] cb_data,
    input wire [7:0] cr_data,
    output reg out_valid,
    output reg [63:0] out_data,
    output reg  [5:0] out_tag,
    input wire rd_en,
    output wire [1:0] half_busy
);

    localparam MCUS   = W / 16; 
    localparam STRIPS = H / 16;
    localparam XW = $clog2(W);
    localparam CW = W / 2; 
    localparam CXW = $clog2(CW);
    localparam XG_W = $clog2(W / 8);
    localparam CG_W = $clog2(W / 16);
    localparam MW = (MCUS > 1) ? $clog2(MCUS) : 1;
    localparam SW = (STRIPS > 1) ? $clog2(STRIPS) : 1;
    localparam YA_W = 1 + 4 + XG_W;
    localparam CA_W = 1 + 3 + CG_W;
    
    reg [XW-1:0] yx; // keeps track of which column ur in 
    reg [3:0] yr; // keeps track of which row ur in(sets of 16)
    reg wy_half; //logic signal for pingponging
    reg [CXW-1:0] cx; //same ones just for chrominance 
    reg [2:0] cr_row;
    reg wc_half;

    wire y_done = y_valid && (yx == W - 1) && (yr == 4'd15);
    wire c_done = c_valid && (cx == CW - 1) && (cr_row == 3'd7);

    wire [YA_W-1:0] y_waddr = {wy_half, yr, yx[XW-1:3]}; //stores address in 8x8 chunks(look at the 8 chunks of memory blocks allocated in the generate loop)
    wire [CA_W-1:0] c_waddr = {wc_half, cr_row, cx[CXW-1:3]}; 

    reg rd_active;  // read side is busy with a strip
    reg y_rdy, c_rdy; //finished strip is waiting in the Y / chroma stream
    wire launch = (y_rdy | y_done) & (c_rdy | c_done) & !rd_active;

    always @(posedge clk) begin
        if (rst) begin
            yx <= 0; yr <= 0; wy_half <= 1'b0;
            cx <= 0; cr_row <= 0; wc_half <= 1'b0;
            y_rdy <= 1'b0; c_rdy <= 1'b0;
        end else begin
            if (y_valid) begin
                if (yx == W - 1) begin
                    yx <= 0;
                    yr <= yr + 4'd1;
                end else begin
                    yx <= yx + 1'b1;
                end
            end
            if (y_done) wy_half <= ~wy_half;

            if (c_valid) begin
                if (cx == CW - 1) begin
                    cx <= 0;
                    cr_row <= cr_row + 3'd1;
                end else begin
                    cx <= cx + 1'b1;
                end
            end
            if (c_done) wc_half <= ~wc_half;

            if (launch) begin
                y_rdy <= 1'b0;
                c_rdy <= 1'b0;
            end else begin
                if (y_done) y_rdy <= 1'b1;
                if (c_done) c_rdy <= 1'b1;
            end
        end
    end

    // Read side
    reg rd_half;
    reg [2:0] row;
    reg [2:0] blk;
    reg [MW-1:0] mcu;
    reg [SW-1:0] rd_strip;

    wire last_blk_of_strip = (row == 3'd7) && (blk == 3'd5) && (mcu == MCUS - 1);

    wire [YA_W-1:0] y_raddr = {rd_half, blk[1], row, mcu, blk[0]};
    wire [CA_W-1:0] c_raddr = {rd_half, row, mcu};

    wire [1:0] comp_now = (blk < 3'd4) ? 2'd0 : (blk == 3'd4) ? 2'd1 : 2'd2;
    wire first_blk = (rd_strip == 0) && (mcu == 0) && (blk == 3'd0);
    wire last_blk  = (rd_strip == STRIPS - 1) && (mcu == MCUS - 1) && (blk == 3'd5);

    reg v1;
    reg [1:0] comp1;
    reg [5:0] tag1;

    // Back-pressure: a block is only started while rd_en = 1; blocks already started always finish.
    wire hold = !rd_en && (row == 3'd0);

    // A half is busy from the moment its strip is complete until its last block has been issued.
    reg [1:0] busy;
    assign half_busy = busy;
    always @(posedge clk) begin
        if (rst) busy <= 2'b00;
        else begin
            if (launch)                                    busy[rd_half] <= 1'b1;
            if (rd_active && !hold && last_blk_of_strip)   busy[rd_half] <= 1'b0;
        end
    end

    always @(posedge clk) begin
        if (rst) begin
            rd_active <= 1'b0;
            rd_half <= 1'b0;
            row <= 0; blk <= 0; mcu <= 0;
            rd_strip <= 0;
            v1 <= 1'b0;
            out_valid <= 1'b0;
        end else begin
            if (launch) begin
                rd_active <= 1'b1;
                row <= 0; blk <= 0; mcu <= 0;
            end else if (rd_active && !hold) begin
                row <= row + 3'd1;
                if (row == 3'd7) begin // counter set up
                    if (blk == 3'd5) begin
                        blk <= 3'd0;
                        if (mcu == MCUS - 1) //mcu counter 
                            rd_active <= 1'b0;
                        else                 
                            mcu <= mcu + 1'b1;
                    end else begin
                        blk <= blk + 3'd1;
                    end
                end
            end
            if (rd_active && !hold && last_blk_of_strip) begin //pingponging to determine where to read
                rd_half  <= ~rd_half;
                rd_strip <= (rd_strip == STRIPS - 1) ? 0 : rd_strip + 1'b1;
            end

            v1 <= rd_active && !hold;
            out_valid <= v1;
        end
        comp1 <= comp_now;
        tag1  <= {last_blk, first_blk, comp_now, (row == 3'd7), (row == 3'd0)};
    end

    // Memories
    wire [63:0] ydo, cbdo, crdo;

    genvar b;
    generate
        for (b = 0; b < 8; b = b + 1) begin : bank
            (* ram_style = "block" *) reg [7:0] ymem  [0:(1 << YA_W) - 1]; // blocks of ram allocated and stored(the b determined which of the 8 chunks)
            (* ram_style = "block" *) reg [7:0] cbmem [0:(1 << CA_W) - 1];
            (* ram_style = "block" *) reg [7:0] crmem [0:(1 << CA_W) - 1];
            reg [7:0] yq, cbq, crq;

            wire y_we = y_valid && (yx[2:0] == b);
            wire c_we = c_valid && (cx[2:0] == b);

            always @(posedge clk) begin
                if (y_we) ymem[y_waddr] <= y_data;
                yq <= ymem[y_raddr];
            end
            always @(posedge clk) begin
                if (c_we) begin
                    cbmem[c_waddr] <= cb_data;
                    crmem[c_waddr] <= cr_data;
                end
                cbq <= cbmem[c_raddr];
                crq <= crmem[c_raddr];
            end

            assign ydo [8*b +: 8] = yq;
            assign cbdo[8*b +: 8] = cbq;
            assign crdo[8*b +: 8] = crq;
        end
    endgenerate

    localparam [63:0] MSBS = 64'h8080808080808080;

    always @(posedge clk) begin
        out_data <= ((comp1 == 2'd0) ? ydo : (comp1 == 2'd1) ? cbdo : crdo) ^ MSBS;
        out_tag  <= tag1;
    end

endmodule