// first level: one group of bits
module prio_enc_leaf #(
    parameter  int WIDTH = 4,
    localparam int IDX_W = (WIDTH < 2) ? 1 : $clog2(WIDTH)
) (
    input  logic [WIDTH-1:0] bit_vec,
    output logic             valid,   // at least one 1 in bit_vec
    output logic [IDX_W-1:0] idx      // first 1 (from the LSB) in bit_vec
);

logic bit_vec_or;
always_comb begin : valid_logic
    bit_vec_or = 1'b0;
    for (int i = 0; i < WIDTH; i++) begin
        bit_vec_or |= bit_vec[i];
    end
end

always_comb begin : idx_logic
    idx = 0;
    for (int i = WIDTH-1; i >= 0; i--) begin
        if (bit_vec[i]) idx = IDX_W'(i);
    end
end

assign valid = bit_vec_or;

endmodule