module market_line_arbiter #(
    parameter NUM_FEEDS     = 4,
    parameter FEED_ID_W     = $clog2(NUM_FEEDS),
    parameter HICCUP_CYCLES = 4,
    parameter HICCUP_W      = $clog2(HICCUP_CYCLES + 1),
    parameter SEQ_W         = 32,
    parameter DATA_W        = 64
)(
    input  logic                 clk,
    input  logic                 rst_n,
    input  logic [NUM_FEEDS-1:0] feed_valid,
    input  logic [NUM_FEEDS-1:0] feed_sop,
    input  logic [NUM_FEEDS-1:0] feed_eop,
    input  logic [DATA_W-1:0]    feed_data [NUM_FEEDS],
    input  logic [SEQ_W-1:0]     feed_seq  [NUM_FEEDS],
    input  logic [NUM_FEEDS-1:0] feed_seq_valid,
    input  logic [$clog2(DATA_W/8)-1:0] feed_byte_cnt [NUM_FEEDS],
    input  logic [18:0]          feed_beat_sum [NUM_FEEDS],
    input  logic                 out_ready,
    input  logic [NUM_FEEDS-1:0] fix_avail,
    output logic [NUM_FEEDS-1:0] in_ready,
    output logic [NUM_FEEDS-1:0] invalidate_feed,
    output logic                 out_valid,
    output logic [DATA_W-1:0]    out_data,
    output logic [SEQ_W-1:0]     out_seq,
    output logic                 out_seq_valid,
    output logic                 out_sop,
    output logic                 out_eop,
    output logic [$clog2(DATA_W/8)-1:0] out_byte_cnt,
    output logic [18:0]          out_beat_sum,
    output logic [FEED_ID_W-1:0] out_feed,
    output logic [FEED_ID_W-1:0] fix_served_feed,
    output logic [SEQ_W-1:0]     fix_served_seq,
    output logic                 fix_served_valid
);

localparam logic [HICCUP_W-1:0] ARM_CNT = HICCUP_W'(HICCUP_CYCLES - 3);
localparam int BYTE_CNT_W = $clog2(DATA_W/8);

// synthesis translate_off
initial begin
    if (HICCUP_CYCLES < 3) begin
        $error("market_line_arbiter: HICCUP_CYCLES must be >= 3 (got %0d). ",
               HICCUP_CYCLES);
        $error("Thresholds of 1 or 2 need a different invalidate path ");
        $error("(no spare cycle to pre-arm) — not supported by this design.");
    end
end
// synthesis translate_on

logic [NUM_FEEDS-1:0] serve_feed;
logic [NUM_FEEDS-1:0] serve_feed_q;
logic serve_sop_c,   serve_eop_c,   serve_valid_c;
logic serve_sop_q,   serve_eop_q,   serve_valid_q;
logic [SEQ_W-1:0]  serve_seq_c,  serve_seq_q;
logic [DATA_W-1:0] serve_data_c, serve_data_q;
logic              serve_seq_valid_c, serve_seq_valid_q;
logic [BYTE_CNT_W-1:0] serve_byte_cnt_c, serve_byte_cnt_q;
logic [18:0]           serve_beat_sum_c, serve_beat_sum_q;

logic [NUM_FEEDS-1:0] sel_input_valid, sel_input_sop, sel_input_eop;
logic [SEQ_W-1:0]     sel_input_seq  [NUM_FEEDS];
logic [DATA_W-1:0]    sel_input_data [NUM_FEEDS];
logic [NUM_FEEDS-1:0] sel_input_seq_valid;
logic [BYTE_CNT_W-1:0] sel_input_byte_cnt [NUM_FEEDS];
logic [18:0]           sel_input_beat_sum [NUM_FEEDS];

logic [NUM_FEEDS-1:0] skid_valid,     skid_valid_nxt;
logic [DATA_W-1:0]    skid_data      [NUM_FEEDS];
logic [DATA_W-1:0]    skid_data_nxt  [NUM_FEEDS];
logic [NUM_FEEDS-1:0] skid_sop,       skid_sop_nxt;
logic [NUM_FEEDS-1:0] skid_eop,       skid_eop_nxt;
logic [SEQ_W-1:0]     skid_seq       [NUM_FEEDS];
logic [SEQ_W-1:0]     skid_seq_nxt   [NUM_FEEDS];
logic [NUM_FEEDS-1:0] skid_seq_valid, skid_seq_valid_nxt;
logic [BYTE_CNT_W-1:0] skid_byte_cnt     [NUM_FEEDS];
logic [BYTE_CNT_W-1:0] skid_byte_cnt_nxt [NUM_FEEDS];
logic [18:0]           skid_beat_sum     [NUM_FEEDS];
logic [18:0]           skid_beat_sum_nxt [NUM_FEEDS];

logic [HICCUP_W-1:0]  hiccup_cnt, hiccup_cnt_nxt;
logic                 giveup;
// invalidate_q: per-feed — records WHICH feed is armed one cycle
// before confirm. Drives invalidate_feed's live-gate check only.
logic [NUM_FEEDS-1:0] invalidate_q;
// invalidate_feed_q: faithful one-cycle-delayed record of
// invalidate_feed itself (NOT re-gated by out_ready — invalidate_feed
// already accounts for it once; re-gating here would distort history).
// Used ONLY to release sticky the cycle after a confirmed giveup,
// and only if that same feed is still genuinely empty.
logic [NUM_FEEDS-1:0] invalidate_feed_q;

// =================================================================
// STAGE 1 — all live/combinational
// =================================================================

always_comb begin : sel_input_mux
    for (int i = 0; i < NUM_FEEDS; i++) begin
        sel_input_valid[i] = skid_valid[i] || feed_valid[i];
        sel_input_sop[i]   = skid_valid[i] ? skid_sop[i]  : feed_sop[i];
        sel_input_eop[i]   = skid_valid[i] ? skid_eop[i]  : feed_eop[i];
        sel_input_seq[i]   = skid_valid[i] ? skid_seq[i]  : feed_seq[i];
        sel_input_data[i]  = skid_valid[i] ? skid_data[i] : feed_data[i];
        sel_input_seq_valid[i] = skid_valid[i] ? skid_seq_valid[i] : feed_seq_valid[i];
        sel_input_byte_cnt[i]  = skid_valid[i] ? skid_byte_cnt[i]  : feed_byte_cnt[i];
        sel_input_beat_sum[i]  = skid_valid[i] ? skid_beat_sum[i]  : feed_beat_sum[i];
    end
end

// serve_mux picks the feed to serve. sticky keeps the current feed until
// its EOP so the output does not switch feeds inside a packet. A feed that
// was given up is released one cycle after invalidate_feed, through
// invalidate_feed_q, if it still has no data. invalidate_feed itself
// depends on serve_feed, so reading it here would make a combinational loop.
// When not sticky, a feed with fix_avail goes first, then the lowest index
// feed with data.
always_comb begin : serve_mux
    automatic logic sticky;
    automatic logic picked;

    sticky = |serve_feed_q && !serve_eop_q &&
             !(|(invalidate_feed_q & ~sel_input_valid));

    serve_feed = serve_feed_q;
    picked     = 1'b0;

    if (!sticky) begin
        for (int i = 0; i < NUM_FEEDS; i++)
            if (!picked && fix_avail[i]) begin
                serve_feed = NUM_FEEDS'(1) << i;
                picked     = 1'b1;
            end
        for (int i = 0; i < NUM_FEEDS; i++)
            if (!picked && sel_input_valid[i]) begin
                serve_feed = NUM_FEEDS'(1) << i;
                picked     = 1'b1;
            end
    end

    serve_valid_c = |(serve_feed & sel_input_valid);
    serve_sop_c   = |(serve_feed & sel_input_sop);
    serve_eop_c   = |(serve_feed & sel_input_eop);
    // AND-OR of every feed with serve_feed. serve_feed is one-hot, so only
    // the served feed is non-zero.
    serve_seq_valid_c = |(serve_feed & sel_input_seq_valid);
    serve_seq_c  = '0;
    serve_data_c = '0;
    serve_byte_cnt_c = '0;
    serve_beat_sum_c = '0;
    for (int i = 0; i < NUM_FEEDS; i++) begin
        serve_seq_c  |= sel_input_seq[i]  & {SEQ_W{serve_feed[i]}};
        serve_data_c |= sel_input_data[i] & {DATA_W{serve_feed[i]}};
        serve_byte_cnt_c |= sel_input_byte_cnt[i] & {BYTE_CNT_W{serve_feed[i]}};
        serve_beat_sum_c |= sel_input_beat_sum[i] & {19{serve_feed[i]}};
    end
end

always_comb begin : skid_upd
    for (int i = 0; i < NUM_FEEDS; i++) begin
        skid_valid_nxt[i] = skid_valid[i];
        skid_data_nxt[i]  = skid_data[i];
        skid_sop_nxt[i]   = skid_sop[i];
        skid_eop_nxt[i]   = skid_eop[i];
        skid_seq_nxt[i]   = skid_seq[i];
        skid_seq_valid_nxt[i] = skid_seq_valid[i];
        skid_byte_cnt_nxt[i]  = skid_byte_cnt[i];
        skid_beat_sum_nxt[i]  = skid_beat_sum[i];

        if (skid_valid[i]) begin
            if (serve_feed[i] && out_ready) begin
                if (feed_valid[i] && in_ready[i]) begin
                    skid_data_nxt[i] = feed_data[i];
                    skid_sop_nxt[i]  = feed_sop[i];
                    skid_eop_nxt[i]  = feed_eop[i];
                    skid_seq_nxt[i]  = feed_seq[i];
                    skid_seq_valid_nxt[i] = feed_seq_valid[i];
                    skid_byte_cnt_nxt[i]  = feed_byte_cnt[i];
                    skid_beat_sum_nxt[i]  = feed_beat_sum[i];
                end else begin
                    skid_valid_nxt[i] = 1'b0;
                end
            end
        end else if (feed_valid[i] && !(serve_feed[i] && out_ready)) begin
            skid_valid_nxt[i] = 1'b1;
            skid_data_nxt[i]  = feed_data[i];
            skid_sop_nxt[i]   = feed_sop[i];
            skid_eop_nxt[i]   = feed_eop[i];
            skid_seq_nxt[i]   = feed_seq[i];
            skid_seq_valid_nxt[i] = feed_seq_valid[i];
            skid_byte_cnt_nxt[i]  = feed_byte_cnt[i];
            skid_beat_sum_nxt[i]  = feed_beat_sum[i];
        end
    end
end

always_comb begin : in_ready_upd
    for (int i = 0; i < NUM_FEEDS; i++)
        in_ready[i] = !skid_valid[i] || (serve_feed[i] && out_ready);
end

// =================================================================
// STAGE 1 -> STAGE 2 flop
// =================================================================
always_ff @(posedge clk) begin : stage1_ff
    if (!rst_n) begin
        serve_feed_q  <= '0;
        serve_valid_q <= 1'b0;
        serve_sop_q   <= 1'b0;
        serve_eop_q   <= 1'b0;
        serve_seq_q   <= '0;
        serve_data_q  <= '0;
        serve_seq_valid_q <= 1'b0;
        serve_byte_cnt_q  <= '0;
        serve_beat_sum_q  <= '0;
        skid_valid    <= '0;
        skid_sop      <= '0;
        skid_eop      <= '0;
        skid_seq_valid <= '0;
    end else begin
        serve_feed_q  <= serve_feed;
        serve_valid_q <= serve_valid_c && out_ready;
        serve_sop_q   <= serve_sop_c   && out_ready;
        serve_eop_q   <= serve_eop_c   && out_ready;
        serve_seq_q   <= serve_seq_c;
        serve_data_q  <= serve_data_c;
        serve_seq_valid_q <= serve_seq_valid_c;
        serve_byte_cnt_q  <= serve_byte_cnt_c;
        serve_beat_sum_q  <= serve_beat_sum_c;
        skid_valid    <= skid_valid_nxt;
        skid_sop      <= skid_sop_nxt;
        skid_eop      <= skid_eop_nxt;
        skid_seq_valid <= skid_seq_valid_nxt;
    end
end

always_ff @(posedge clk) begin
    skid_data <= skid_data_nxt;
    skid_seq  <= skid_seq_nxt;
    skid_byte_cnt <= skid_byte_cnt_nxt;
    skid_beat_sum <= skid_beat_sum_nxt;
end

// =================================================================
// STAGE 2
// =================================================================

assign giveup = (hiccup_cnt == HICCUP_W'(HICCUP_CYCLES - 1)) && |serve_feed_q && !serve_valid_q;

always_comb begin : hiccup_upd
    hiccup_cnt_nxt = hiccup_cnt;

    if (|serve_feed_q) begin
        if (serve_valid_q || giveup)
            hiccup_cnt_nxt = '0;
        else
            hiccup_cnt_nxt = hiccup_cnt + 1'b1;
    end else begin
        hiccup_cnt_nxt = '0;
    end
end

always_ff @(posedge clk) begin : hiccup_ff
    if (!rst_n)         hiccup_cnt <= '0;
    else if (out_ready) hiccup_cnt <= hiccup_cnt_nxt;
end

always_ff @(posedge clk) begin
    if (!rst_n)
        invalidate_q <= '0;
    else if (out_ready)
        invalidate_q <= ((hiccup_cnt == ARM_CNT) && !serve_valid_q) ? serve_feed_q : '0;
end

// ---- invalidate_feed: fires when the LIVE serve_feed matches the
//      armed feed AND this cycle's chunk is confirmed dead. Gated
//      by out_ready — this is the "did a real transfer/non-transfer
//      genuinely happen" point, the single place this signal is
//      gated. ----
always_comb begin : invalidate_upd
    invalidate_feed = '0;
    if (out_ready && |invalidate_q && !serve_valid_c)
        invalidate_feed = invalidate_q;
end

// ---- invalidate_feed_q: faithful record of invalidate_feed one
//      cycle later. NOT separately gated — invalidate_feed already
//      encodes out_ready's effect once; gating again would distort
//      history. ----
always_ff @(posedge clk) begin
    if (!rst_n) invalidate_feed_q <= '0;
    else        invalidate_feed_q <= invalidate_feed;
end

always_comb begin : output_drive
    out_valid = serve_valid_q;
    out_data  = serve_data_q;
    out_seq   = serve_seq_q;
    out_seq_valid = serve_seq_valid_q;
    out_sop   = serve_sop_q;
    out_eop   = serve_eop_q;
    out_byte_cnt  = serve_byte_cnt_q;
    out_beat_sum  = serve_beat_sum_q;

    out_feed = '0;
    for (int i = 0; i < NUM_FEEDS; i++)
        if (serve_feed_q[i]) out_feed = FEED_ID_W'(i);
end

// fix_served_valid fires only on the beat that carries the sequence ID,
// so fix_served_seq holds the sequence ID of the packet being served.
always_comb begin : sel_drive
    fix_served_feed  = out_feed;
    fix_served_seq   = out_seq;
    fix_served_valid = serve_valid_q && |(serve_feed_q & fix_avail) && serve_seq_valid_q;
end

endmodule