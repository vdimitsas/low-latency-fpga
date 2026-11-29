// -----------------------------------------------------------------------------
// dedup_ingress_sum_tb_wrap
//
// Verification wrapper. NOT design RTL.
//
// dedup_ingress_sum uses packed two dimensional ports of the form [N_FEEDS-1:0][W-1:0].
// Those are awkward to reach from cocotb, so this wrapper presents each of
// them as a single flat vector and does the slicing internally.
//
// Feed f occupies bits [f*W +: W] of the flat vector.
// -----------------------------------------------------------------------------

module dedup_ingress_sum_tb_wrap #(
    parameter int N_FEEDS    = 4,
    parameter int DATA_W     = 64,
    parameter int SEQ_W      = 32,
    parameter int CPT_DEPTH  = 8
) (
    input  logic                          clk,
    input  logic                          rst_n,

    input  logic [N_FEEDS-1:0]            in_valid,
    output logic [N_FEEDS-1:0]            in_ready,
    input  logic [N_FEEDS*DATA_W-1:0]     in_data_flat,
    input  logic [N_FEEDS-1:0]            in_sop,
    input  logic [N_FEEDS-1:0]            in_eop,
    input  logic [N_FEEDS*SEQ_W-1:0]      in_seq_flat,
    input  logic [N_FEEDS-1:0]            in_seq_valid,
    input  logic [N_FEEDS*$clog2(DATA_W/8)-1:0] in_byte_cnt_flat,
    input  logic [N_FEEDS*64-1:0]         in_partial_16bit_flat,
    input  logic [N_FEEDS*16-1:0]         in_udp_len_word_flat,

    output logic [N_FEEDS-1:0]            out_valid,
    input  logic [N_FEEDS-1:0]            out_ready,
    output logic [N_FEEDS*DATA_W-1:0]     out_data_flat,
    output logic [N_FEEDS-1:0]            out_sop,
    output logic [N_FEEDS-1:0]            out_eop,
    output logic [N_FEEDS*SEQ_W-1:0]      out_seq_flat,
    output logic [N_FEEDS-1:0]            out_seq_valid,
    output logic [N_FEEDS*$clog2(DATA_W/8)-1:0] out_byte_cnt_flat,
    output logic [N_FEEDS*19-1:0]         out_beat_sum_flat,

    input  logic                          cmpl_valid,
    input  logic [SEQ_W-1:0]              cmpl_seq
);

    localparam int BYTE_CNT_W = $clog2(DATA_W/8);

    logic [N_FEEDS-1:0][DATA_W-1:0] in_data;
    logic [N_FEEDS-1:0][SEQ_W-1:0]  in_seq;
    logic [N_FEEDS-1:0][DATA_W-1:0] out_data;
    logic [N_FEEDS-1:0][SEQ_W-1:0]  out_seq;
    logic [N_FEEDS-1:0][BYTE_CNT_W-1:0] in_byte_cnt;
    logic [N_FEEDS-1:0][BYTE_CNT_W-1:0] out_byte_cnt;
    logic [N_FEEDS-1:0][3:0][15:0]      in_partial_16bit;
    logic [N_FEEDS-1:0][15:0]           in_udp_len_word;
    logic [N_FEEDS-1:0][18:0]           out_beat_sum;

    // packed arrays are contiguous, so these copy bit for bit
    assign in_partial_16bit  = in_partial_16bit_flat;
    assign in_udp_len_word   = in_udp_len_word_flat;
    assign out_beat_sum_flat = out_beat_sum;

    always_comb begin
        for (int f = 0; f < N_FEEDS; f++) begin
            in_data[f] = in_data_flat[f*DATA_W +: DATA_W];
            in_seq[f]  = in_seq_flat[f*SEQ_W  +: SEQ_W];
            in_byte_cnt[f] = in_byte_cnt_flat[f*BYTE_CNT_W +: BYTE_CNT_W];
        end
    end

    always_comb begin
        for (int f = 0; f < N_FEEDS; f++) begin
            out_data_flat[f*DATA_W +: DATA_W]              = out_data[f];
            out_seq_flat[f*SEQ_W  +: SEQ_W]                = out_seq[f];
            out_byte_cnt_flat[f*BYTE_CNT_W  +: BYTE_CNT_W] = out_byte_cnt[f];
        end
    end

    dedup_ingress_sum #(
        .N_FEEDS    (N_FEEDS),
        .DATA_W     (DATA_W),
        .SEQ_W      (SEQ_W),
        .CPT_DEPTH  (CPT_DEPTH)
    ) u_dedup_ingress_sum (
        .clk        (clk),
        .rst_n      (rst_n),

        .in_valid     (in_valid),
        .in_ready     (in_ready),
        .in_data      (in_data),
        .in_sop       (in_sop),
        .in_eop       (in_eop),
        .in_seq       (in_seq),
        .in_seq_valid (in_seq_valid),
        .in_byte_cnt  (in_byte_cnt),
        .in_partial_16bit (in_partial_16bit),
        .in_udp_len_word  (in_udp_len_word),

        .out_valid    (out_valid),
        .out_ready    (out_ready),
        .out_data     (out_data),
        .out_sop      (out_sop),
        .out_eop      (out_eop),
        .out_seq       (out_seq),
        .out_seq_valid (out_seq_valid),
        .out_byte_cnt  (out_byte_cnt),
        .out_beat_sum  (out_beat_sum),

        .cmpl_valid   (cmpl_valid),
        .cmpl_seq     (cmpl_seq)
    );

endmodule
