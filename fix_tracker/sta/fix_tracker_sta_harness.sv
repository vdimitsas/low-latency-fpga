// -----------------------------------------------------------------------------
// fix_tracker_sta_harness
//
// Synthesis harness. NOT design RTL and NOT part of the pipeline.
//
// fix_tracker holds registers inside it, but the comparisons on in_seq,
// served_seq and timeout_seq are fed from the input ports. Without a harness
// those paths have no assumed I/O budget and are not timed.
//
// This harness flops every input and every output of fix_tracker. That turns
// both ends into register to register paths, and the reported worst path is
// then the logic depth of the block itself.
//
// The flops here are an artefact of the measurement, not of the design.
// -----------------------------------------------------------------------------

module fix_tracker_sta_harness #(
    parameter int N_FEEDS   = 4,
    parameter int SEQ_W     = 32,
    parameter int FIX_DEPTH = 8
) (
    input  logic               clk,
    input  logic               rst_n,

    input  logic               fail_valid,
    input  logic [SEQ_W-1:0]   fail_seq,

    input  logic [N_FEEDS-1:0] in_valid,
    input  logic [N_FEEDS-1:0] in_sop,
    input  logic [N_FEEDS-1:0] in_eop,
    input  logic [N_FEEDS-1:0] in_seq_valid,
    input  logic [SEQ_W-1:0]   in_seq [N_FEEDS-1:0],

    input  logic               served_valid,
    input  logic [SEQ_W-1:0]   served_seq,

    input  logic [N_FEEDS-1:0] invalidate_feed,

    input  logic               timeout_valid,
    input  logic [SEQ_W-1:0]   timeout_seq,

    output logic [N_FEEDS-1:0] fix_avail
);

    // -------------------------------------------------------------------------
    // input side registers
    // -------------------------------------------------------------------------
    logic               fail_valid_q;
    logic [SEQ_W-1:0]   fail_seq_q;
    logic [N_FEEDS-1:0] in_valid_q;
    logic [N_FEEDS-1:0] in_sop_q;
    logic [N_FEEDS-1:0] in_eop_q;
    logic [N_FEEDS-1:0] in_seq_valid_q;
    logic [SEQ_W-1:0]   in_seq_q [N_FEEDS-1:0];
    logic               served_valid_q;
    logic [SEQ_W-1:0]   served_seq_q;
    logic [N_FEEDS-1:0] invalidate_feed_q;
    logic               timeout_valid_q;
    logic [SEQ_W-1:0]   timeout_seq_q;

    always_ff @(posedge clk) begin
        if (!rst_n) begin
            fail_valid_q      <= '0;
            fail_seq_q        <= '0;
            in_valid_q        <= '0;
            in_sop_q          <= '0;
            in_eop_q          <= '0;
            in_seq_valid_q    <= '0;
            in_seq_q          <= '{default: '0};
            served_valid_q    <= '0;
            served_seq_q      <= '0;
            invalidate_feed_q <= '0;
            timeout_valid_q   <= '0;
            timeout_seq_q     <= '0;
        end else begin
            fail_valid_q      <= fail_valid;
            fail_seq_q        <= fail_seq;
            in_valid_q        <= in_valid;
            in_sop_q          <= in_sop;
            in_eop_q          <= in_eop;
            in_seq_valid_q    <= in_seq_valid;
            in_seq_q          <= in_seq;
            served_valid_q    <= served_valid;
            served_seq_q      <= served_seq;
            invalidate_feed_q <= invalidate_feed;
            timeout_valid_q   <= timeout_valid;
            timeout_seq_q     <= timeout_seq;
        end
    end

    // -------------------------------------------------------------------------
    // device under test
    // -------------------------------------------------------------------------
    logic [N_FEEDS-1:0] dut_fix_avail;

    fix_tracker #(
        .N_FEEDS   (N_FEEDS),
        .SEQ_W     (SEQ_W),
        .FIX_DEPTH (FIX_DEPTH)
    ) u_fix_tracker (
        .clk             (clk),
        .rst_n           (rst_n),

        .fail_valid      (fail_valid_q),
        .fail_seq        (fail_seq_q),

        .in_valid        (in_valid_q),
        .in_sop          (in_sop_q),
        .in_eop          (in_eop_q),
        .in_seq_valid    (in_seq_valid_q),
        .in_seq          (in_seq_q),

        .served_valid    (served_valid_q),
        .served_seq      (served_seq_q),

        .invalidate_feed (invalidate_feed_q),

        .timeout_valid   (timeout_valid_q),
        .timeout_seq     (timeout_seq_q),

        .fix_avail       (dut_fix_avail)
    );

    // -------------------------------------------------------------------------
    // output side registers
    // -------------------------------------------------------------------------
    always_ff @(posedge clk) begin
        if (!rst_n) begin
            fix_avail <= '0;
        end else begin
            fix_avail <= dut_fix_avail;
        end
    end

endmodule
