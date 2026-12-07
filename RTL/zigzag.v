`timescale 1ns / 1ps

module zigzag #(
    parameter SLOT_W = 4,
    parameter TAG_W = 6,
    parameter INFLIGHT = 6 // blocks that can still come out of the dct after blk_ready drops
) (
    input  wire clk,
    input  wire rst,
    input  wire in_valid,
    input  wire [95:0] in_data, // one column of quantized coeffs, 8 x 12 bit
    input  wire [TAG_W-1:0] in_tag, // same tag as the dct, {last, first, comp, last col, first col}
    output reg blk_ready, // back-pressure to the mcu buffer
    output reg overflow,
    output wire blk_avail,
    output wire [63:0] head_zmask, // nonzero map of the oldest block, already in zigzag order
    output wire [1:0] head_comp,
    output wire head_last,
    output wire [SLOT_W-1:0] head_slot,
    input  wire blk_pop,
    input  wire [SLOT_W-1:0] rd_slot,
    input  wire [5:0] rd_zidx,
    output reg  [11:0] rd_val
);

    localparam NSLOT = 1 << SLOT_W;
    // zigzag table, entry i (6 bits each) is the natural index (row*8 + col) of the i'th zigzag coeff
    localparam [383:0] ZZ = 384'hFFEDEFDBDF35BA77E6B74EFACEC95E5CF59D92BCB9E31AA371538718D51B8A9C2885A4CC1442D2660611283089408040;

    // Write side
    reg [2:0] wcol_q;
    wire [2:0] wcol = in_tag[0] ? 3'd0 : wcol_q; // first col of a block resets the column counter
    reg [SLOT_W-1:0] wslot, rslot; // circular buffer of block slots, write and read pointers
    reg [SLOT_W:0] stored; // how many full blocks are sitting in the buffer
    wire blk_done = in_valid && in_tag[1];

    reg [1:0] s_comp [0:NSLOT-1]; // per slot info that the rle stage needs
    reg s_last [0:NSLOT-1];

    always @(posedge clk) begin
        if (rst) begin
            wcol_q <= 3'd0;
            wslot <= {SLOT_W{1'b0}};
            rslot <= {SLOT_W{1'b0}};
            stored <= {(SLOT_W+1){1'b0}};
            blk_ready <= 1'b1;
            overflow <= 1'b0;
        end
        else begin
            if (in_valid)
                wcol_q <= wcol + 3'd1;
            if (blk_done)
                wslot <= wslot + 1'b1;
            if (blk_pop)
                rslot <= rslot + 1'b1;
            case ({blk_done, blk_pop})
                2'b10: stored <= stored + 1'b1;
                2'b01: stored <= stored - 1'b1;
                default: ;
            endcase
            //keep enough free slots for the blocks still in the dct pipeline
            blk_ready <= (stored <= NSLOT - 1 - INFLIGHT);
            if (blk_done && !blk_pop && stored == NSLOT)
                overflow <= 1'b1;
        end
    end

    always @(posedge clk) begin
        if (blk_done) begin
            s_comp[wslot] <= in_tag[3:2];
            s_last[wslot] <= in_tag[5];
        end
    end

    assign blk_avail = (stored != 0);
    assign head_slot = rslot;
    assign head_comp = s_comp[rslot];
    assign head_last = s_last[rslot];

    // Read side
    // zigzag index -> natural position, column picks the address and row picks the bank
    wire [5:0] nat = ZZ[6*rd_zidx +: 6];
    wire [2:0] rrow = nat[5:3];
    wire [2:0] rcol = nat[2:0];
    wire [SLOT_W+2:0] raddr = {rd_slot, rcol};

    wire [95:0] rbus;
    wire [7:0] nzbits;

    // Banks
    // one bank per row, each column comes in as one word so all 8 rows get written in the same cycle
    genvar v, k, i;
    generate
        for (v = 0; v < 8; v = v + 1) begin : bank
            (* ram_style = "distributed" *) reg [11:0] mem [0:NSLOT*8-1];
            always @(posedge clk) begin
                if (in_valid)
                    mem[{wslot, wcol}] <= in_data[12*v +: 12];
            end
            assign rbus[12*v +: 12] = mem[raddr];
            assign nzbits[v] = |in_data[12*v +: 12];
        end
    endgenerate

    always @(posedge clk) begin
        rd_val <= rbus[12*rrow +: 12];
    end

    // Nonzero mask
    // 8 bit nonzero flag for every column written, so rle can skip zeros without reading them
    reg [7:0] nzc [0:NSLOT*8-1];
    always @(posedge clk) begin
        if (in_valid)
            nzc[{wslot, wcol}] <= nzbits;
    end

    wire [63:0] nat_mask;
    generate
        for (k = 0; k < 8; k = k + 1) begin : mcol
            localparam [2:0] KK = k; // plain constant instead of k[2:0]
            wire [7:0] w = nzc[{rslot, KK}];
            for (v = 0; v < 8; v = v + 1) begin : mrow
                assign nat_mask[8*v + k] = w[v];
            end
        end
        //reorder the natural mask into zigzag order, just wiring since ZZ is a constant
        for (i = 0; i < 64; i = i + 1) begin : zperm
            localparam integer SRC = ZZ[6*i +: 6];
            assign head_zmask[i] = nat_mask[SRC];
        end
    endgenerate

endmodule
