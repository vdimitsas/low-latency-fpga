// next levels: merges two groups
module prio_enc_merge #(
    parameter int IDX_W = 2           // index width of each group
) (
    input  logic             valid_lo,
    input  logic [IDX_W-1:0] idx_lo,
    input  logic             valid_hi,
    input  logic [IDX_W-1:0] idx_hi,
    output logic             valid,
    output logic [IDX_W:0]   idx      // one bit wider
);

always_comb begin : merge_logic
    valid = valid_hi | valid_lo;
    idx   = 0;
    if (valid_lo) begin
        idx = {1'b0, idx_lo};
    end else begin
        idx = {1'b1, idx_hi};
    end    
end

endmodule