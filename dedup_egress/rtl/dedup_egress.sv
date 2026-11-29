// -----------------------------------------------------------------------------
// dedup_egress
//
// Last stage before the output. Finishes the checksum check on each EOP beat,
// and drops any beat whose sequence number has already passed it.
//
// Two things reach this block and cannot be stopped earlier: fragments of
// packets killed mid flight by DEDUP_INGRESS_SUM, and whole copies that were
// already draining from FEED_BUFFER when their twin completed. In both cases
// the completion arrives after the decision to forward was made.
//
// Single stream. The arbiter has already serialised the feeds.
//
// The sequence number is not extracted here. Every beat carries it on in_seq,
// put there by DEDUP_INGRESS_SUM and passed through untouched.
//
// -----------------------------------------------------------------------------

module dedup_egress #(
    parameter int DATA_W    = 64,
    parameter int SEQ_W     = 32,
    parameter int CPT_DEPTH = 8
) (
    input  logic              clk,
    input  logic              rst_n,

    // input stream
    input  logic              in_valid,
    output logic              in_ready,
    input  logic [DATA_W-1:0] in_data,
    input  logic [SEQ_W-1:0]  in_seq,
    input  logic              in_seq_valid,
    input  logic              in_sop,
    input  logic              in_eop,
    input  logic [$clog2(DATA_W/8)-1:0] in_byte_cnt,

    // output stream
    output logic              out_valid,
    input  logic              out_ready,
    output logic [DATA_W-1:0] out_data,
    output logic [SEQ_W-1:0]  out_seq,
    output logic              out_seq_valid,
    output logic              out_sop,
    output logic              out_eop,
    output logic [$clog2(DATA_W/8)-1:0] out_byte_cnt,

    // 1 if the checksum check shall be skipped
    input logic               skip_checksum_check,

    // the cumulative sum CHECKSUM
    input  logic              acc_sum_valid,
    input  logic [25:0]       acc_sum,

    // completion feedback to DEDUP_INGRESS_SUM
    output logic              cmpl_valid,
    output logic [SEQ_W-1:0]  cmpl_seq,

    // fail feedback to FIX_TRACKER and TIMER
    output logic              fail_valid,
    output logic [SEQ_W-1:0]  fail_seq
);

// -------------------------------------------------------------------------
// parameter checks
// -------------------------------------------------------------------------
initial begin
    if (CPT_DEPTH < 1)
        $error("dedup_egress: CPT_DEPTH must be at least 1");
end

localparam int CPT_PTR_W = (CPT_DEPTH == 1) ? 1 : $clog2(CPT_DEPTH);
localparam int BYTE_CNT_W = $clog2(DATA_W/8);

logic drop;

// -------------------------------------------------------------------------
// the pipeline cut
//
// The match results are registered with their beat, and the drop is
// decided from the registered results.
// -------------------------------------------------------------------------
logic                  valid_q;
logic [DATA_W-1:0]     data_q;
logic                  sop_q;
logic                  eop_q;
logic [SEQ_W-1:0]      seq_q;
logic                  seq_valid_q;
logic [BYTE_CNT_W-1:0] byte_cnt_q;
logic [CPT_DEPTH-1:0]  cpt_match_q;

// completion feedback to DEDUP_INGRESS_SUM
logic                  cmpl_valid_q;
logic [SEQ_W-1:0]      cmpl_seq_q;

// fail feedback to FIX_TRACKER and TIMER
logic                  fail_valid_q;
logic [SEQ_W-1:0]      fail_seq_q;

// -------------------------------------------------------------------------
// Since in_ready is flopped (driven by skid_valid), upstream sees it one 
// cycle later. When out_ready drops and the boundary register is full, one  
// more beat can still arrive in that cycle, and the skid buffer holds it 
// until out_ready is high again.
// -------------------------------------------------------------------------
logic                        boundary_ready;
logic                        skid_valid;
logic                        skid_valid_set;
logic                        skid_valid_clear; 
logic [DATA_W-1:0]           skid_data;
logic [SEQ_W-1:0]            skid_seq;
logic                        skid_seq_valid;
logic                        skid_sop;
logic                        skid_eop;
logic [$clog2(DATA_W/8)-1:0] skid_byte_cnt;
logic                        skid_skip_checksum_check;
logic                        skid_acc_sum_valid;
logic [25:0]                 skid_acc_sum;

// -------------------------------------------------------------------------
// MUX signals driving the input data either from the upstream or the skid
// buffer.
// -------------------------------------------------------------------------
logic                        sel_input_valid; 
logic [DATA_W-1:0]           sel_input_data;
logic [SEQ_W-1:0]            sel_input_seq;
logic                        sel_input_seq_valid;
logic                        sel_input_sop;
logic                        sel_input_eop;
logic [$clog2(DATA_W/8)-1:0] sel_input_byte_cnt;
logic                        sel_input_skip_checksum_check;
logic                        sel_input_acc_sum_valid;
logic [25:0]                 sel_input_acc_sum;

// 1 if the folded sum is all Fs
logic        allFs;

// Final checksum result evaluation before loaded to the boundary flops and driven 
// to FIX_TRACKER, TIMER and DEDUP_INGRESS_SUM
logic       checksum_passed;
logic       checksum_failed;

assign boundary_ready = (~valid_q) | out_ready;
assign in_ready       = (~skid_valid);

// Here we use in_ready. It is the actual signal that confirms the handshake and the upstream is accepted
assign skid_valid_set   = in_valid & in_ready & valid_q & (~(out_ready ^ skid_valid));
assign skid_valid_clear = skid_valid & out_ready; 

// SKID
always_ff @(posedge clk) begin : skid_valid_ff
    if (!rst_n) begin
        skid_valid <= 1'b0;
    end else if (skid_valid_set) begin
        skid_valid <= 1'b1;
    end else if (skid_valid_clear) begin
        skid_valid <= 1'b0;
    end
end

always_ff @(posedge clk) begin : skid_data_ff
    if (!rst_n) begin
        skid_data <= 0;
    end else if (skid_valid_set) begin
        skid_data <= in_data;
    end
end

always_ff @(posedge clk) begin : skid_seq_ff
    if (!rst_n) begin
        skid_seq <= 0;
    end else if (skid_valid_set) begin
        skid_seq <= in_seq;
    end
end

always_ff @(posedge clk) begin : skid_seq_valid_ff
    if (!rst_n) begin
        skid_seq_valid <= 1'b0;
    end else if (skid_valid_set) begin
        skid_seq_valid <= in_seq_valid;
    end
end

always_ff @(posedge clk) begin : skid_sop_ff
    if (!rst_n) begin
        skid_sop <= 1'b0;
    end else if (skid_valid_set) begin
        skid_sop <= in_sop;
    end
end

always_ff @(posedge clk) begin : skid_eop_ff
    if (!rst_n) begin
        skid_eop <= 1'b0;
    end else if (skid_valid_set) begin
        skid_eop <= in_eop;
    end
end

always_ff @(posedge clk) begin : skid_byte_cnt_ff
    if (!rst_n) begin
        skid_byte_cnt <= 0;
    end else if (skid_valid_set) begin
        skid_byte_cnt <= in_byte_cnt;
    end
end

always_ff @(posedge clk) begin : skid_skip_checksum_check_ff
    if (!rst_n) begin
        skid_skip_checksum_check <= 0;
    end else if (skid_valid_set) begin
        skid_skip_checksum_check <= skip_checksum_check;
    end
end

always_ff @(posedge clk) begin : skid_acc_sum_valid_ff
    if (!rst_n) begin
        skid_acc_sum_valid <= 1'b0;
    end else if (skid_valid_set) begin
        skid_acc_sum_valid <= acc_sum_valid;
    end
end

always_ff @(posedge clk) begin : skid_acc_sum_ff
    if (!rst_n) begin
        skid_acc_sum <= 0;
    end else if (skid_valid_set) begin
        skid_acc_sum <= acc_sum;
    end
end

// The MUX signals
assign sel_input_valid               = (in_valid & in_ready) | skid_valid;
assign sel_input_data                = (skid_valid) ? skid_data                : in_data;
assign sel_input_seq                 = (skid_valid) ? skid_seq                 : in_seq;
assign sel_input_seq_valid           = (skid_valid) ? skid_seq_valid           : in_seq_valid;
assign sel_input_sop                 = (skid_valid) ? skid_sop                 : in_sop;
assign sel_input_eop                 = (skid_valid) ? skid_eop                 : in_eop;
assign sel_input_byte_cnt            = (skid_valid) ? skid_byte_cnt            : in_byte_cnt;
assign sel_input_skip_checksum_check = (skid_valid) ? skid_skip_checksum_check : skip_checksum_check;
assign sel_input_acc_sum_valid       = (skid_valid) ? skid_acc_sum_valid       : acc_sum_valid;
assign sel_input_acc_sum             = (skid_valid) ? skid_acc_sum             : acc_sum;

// The folded sum is all Fs only when the low 16 bits plus the high 10 bits are
// exactly 0xFFFF, with no carry. That happens only when one is the inverse of
// the other, which is what allFs compares.
assign allFs = (sel_input_acc_sum[15:0] == ~{6'b0, sel_input_acc_sum[25:16]});

assign checksum_passed = sel_input_acc_sum_valid &&  (sel_input_skip_checksum_check || allFs);
assign checksum_failed = sel_input_acc_sum_valid && !(sel_input_skip_checksum_check || allFs);

// -------------------------------------------------------------------------
// completed packets table
// -------------------------------------------------------------------------
logic [CPT_DEPTH-1:0][SEQ_W-1:0] cpt_seq;
logic [CPT_DEPTH-1:0]            cpt_occupied;
logic [CPT_PTR_W-1:0]            cpt_wr_ptr;

always_ff @(posedge clk) begin
    if (!rst_n) begin
        cpt_seq      <= '0;
        cpt_occupied <= '0;
        cpt_wr_ptr   <= '0;

    // Ensuring that cpt_seq is updated only once and thus, including boundary_ready for that 
    end else if (sel_input_valid && boundary_ready && checksum_passed) begin
        cpt_seq[cpt_wr_ptr]      <= sel_input_seq;
        cpt_occupied[cpt_wr_ptr] <= 1'b1;

        if (cpt_wr_ptr == CPT_PTR_W'(CPT_DEPTH-1))
            cpt_wr_ptr <= '0;
        else
            cpt_wr_ptr <= cpt_wr_ptr + 1'b1;
    end
end

// -------------------------------------------------------------------------
// comparator tree
//
// Runs every cycle. The incoming beat's seq is compared against every
// occupied CPT entry.
//
// CPT_DEPTH equality comparisons of SEQ_W bits. One stream, so this is
// N_FEEDS times narrower than the same tree in DEDUP_INGRESS_SUM.
// -------------------------------------------------------------------------
logic [CPT_DEPTH-1:0] cpt_match;

always_comb begin
    for (int e = 0; e < CPT_DEPTH; e++) begin
        cpt_match[e] = sel_input_seq_valid && cpt_occupied[e] && (cpt_seq[e] == sel_input_seq);
    end
end

always_ff @(posedge clk) begin
    if (!rst_n) begin
        valid_q        <= 1'b0;
        data_q         <= '0;
        sop_q          <= 1'b0;
        eop_q          <= 1'b0;
        seq_q          <= '0;
        seq_valid_q    <= 1'b0;
        byte_cnt_q     <= '0;
        cpt_match_q    <= '0;
        cmpl_valid_q   <= 1'b0;
        cmpl_seq_q     <= 0;
        fail_valid_q   <= 1'b0;
        fail_seq_q     <= 0;
    end else begin
        if (boundary_ready) begin
            valid_q         <= sel_input_valid;
            cmpl_valid_q    <= sel_input_valid & checksum_passed;
            fail_valid_q    <= sel_input_valid & checksum_failed;
            data_q          <= sel_input_data;
            sop_q           <= sel_input_sop;
            eop_q           <= sel_input_eop;
            seq_q           <= sel_input_seq;
            seq_valid_q     <= sel_input_seq_valid;
            byte_cnt_q      <= sel_input_byte_cnt;
            cpt_match_q     <= cpt_match;
            cmpl_seq_q      <= sel_input_seq;
            fail_seq_q      <= sel_input_seq;
        end
    end
end

assign drop = valid_q && (|cpt_match_q);

// -------------------------------------------------------------------------
// output
//
// The registered beat passes straight through. The only thing DEDUP_EGRESS
// does to the stream is withhold valid on a beat whose seq matches a
// completed packet.
// -------------------------------------------------------------------------
always_comb begin
    out_valid     = valid_q && !drop;
    out_data      = data_q;
    out_sop       = sop_q;
    out_eop       = eop_q;
    out_seq       = seq_q;
    out_seq_valid = seq_valid_q;
    out_byte_cnt  = byte_cnt_q;
    cmpl_valid    = cmpl_valid_q & out_ready;
    cmpl_seq      = cmpl_seq_q;
    fail_valid    = fail_valid_q & out_ready;
    fail_seq      = fail_seq_q;
end

endmodule
