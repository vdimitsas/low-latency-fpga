module priority_encoder #(
    parameter  int WIDTH = 8,
    localparam int IDX_W = (WIDTH < 2) ? 1 : $clog2(WIDTH)
) (
    input  logic [WIDTH-1:0] bit_vec,
    output logic [IDX_W-1:0] idx    // position of the first 1 in bit_vec
);

// This is the total number of bits per group
// and the output index
localparam int LEAF_BITS_NUM  = 4;
localparam int LEAF_IDX_W = $clog2(LEAF_BITS_NUM); 

// the number of groups (leaves) being shaped
// from the total number of bits in the bit vector
localparam int N_LEAVES   = WIDTH / LEAF_BITS_NUM;

// the number of levels needed to calculate the index
// based on the number of leaves. The result is TOTAL LEVELS - 1 
// because this calculation doesn't count the initial
// level of the leaves
localparam int LEVELS     = $clog2(N_LEAVES);

logic node_valid [LEVELS:0][N_LEAVES-1:0];
logic [IDX_W-1:0] node_idx [LEVELS:0][N_LEAVES-1:0];

generate
    for (genvar i = 0; i < N_LEAVES; i++) begin : g_leaf
        prio_enc_leaf #(.WIDTH(LEAF_BITS_NUM)) u_leaf (
            .bit_vec (bit_vec[i*LEAF_BITS_NUM +: LEAF_BITS_NUM]),
            .valid   (node_valid[0][i]),
            .idx     (node_idx[0][i][LEAF_IDX_W-1:0])
        );
    end
endgenerate

generate
    for (genvar i = 0; i < LEVELS; i++) begin : g_merge_levels
        localparam int MERGE_UNITS = (N_LEAVES >> i);
        for (genvar y = 0; y < MERGE_UNITS-1; y += 2)
        prio_enc_merge #(.IDX_W(LEAF_IDX_W + i)) u_leaf (
            .valid_lo   (node_valid[i][y]),
            .idx_lo     (node_idx[i][y][LEAF_IDX_W+i-1:0]),
            .valid_hi   (node_valid[i][y+1]),
            .idx_hi     (node_idx[i][y+1][LEAF_IDX_W+i-1:0]),
            .valid      (node_valid[i+1][y/2]),
            .idx        (node_idx[i+1][y/2][(LEAF_IDX_W + i):0])  
        );
    end
endgenerate

assign idx = node_idx[LEVELS][0];

endmodule