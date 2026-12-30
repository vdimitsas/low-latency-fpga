module fix_tracker #(
    parameter int N_FEEDS   = 4,
    parameter int SEQ_W     = 32,
    parameter int FIX_DEPTH = 8
) (
    input  logic                          clk,
    input  logic                          rst_n,

    // failed packet, from DEDUP_EGRESS
    input  logic                          fail_valid,
    input  logic [SEQ_W-1:0]              fail_seq,

    // beats leaving DEDUP_INGRESS_SUM, per feed
    input  logic [N_FEEDS-1:0]            in_valid,
    input  logic [N_FEEDS-1:0]            in_sop,
    input  logic [N_FEEDS-1:0]            in_eop,
    input  logic [N_FEEDS-1:0]            in_seq_valid,
    input  logic [SEQ_W-1:0]              in_seq [N_FEEDS-1:0],

    // packet being served, from MARKET_LINE_ARBITER
    input  logic                          served_valid,
    input  logic [SEQ_W-1:0]              served_seq,

    // cancelled packet per feed, from MARKET_LINE_ARBITER
    input  logic [N_FEEDS-1:0]            invalidate_feed,

    // packet TIMER gave up on
    input  logic                          timeout_valid,
    input  logic [SEQ_W-1:0]              timeout_seq,

    // feeds that have a fix, to MARKET_LINE_ARBITER
    output logic [N_FEEDS-1:0]            fix_avail
);

localparam FIX_DEPTH_WIDTH = (FIX_DEPTH < 2) ? 1 : $clog2(FIX_DEPTH);

// The main structures used in the logic:
// 1: FAULT_PKT_STATUS (SEQ and FEEDS)
// It's used for recording and keeping track of the failed packets
// and if there are fixes, in which feeds do they exist. This helps for giving a hint 
// to the market_line_arbiter to select the next feed 
logic [N_FEEDS-1:0]   fault_pkt_status_feed [FIX_DEPTH-1:0];
logic [SEQ_W-1:0]     fault_pkt_status_seq  [FIX_DEPTH-1:0];
logic [FIX_DEPTH-1:0] fault_pkt_status_valid;

// 2: PKT_IN_PROG
// This table holds the status of the feeds
// if there is a packet in a feed streaming in progress
// the corresponding bit is set to 1 and cleared on the EOP of the packet
logic [N_FEEDS-1:0] pkt_in_prog;

// holds the first available slot in the FAULT_PKT_STATUS
logic [FIX_DEPTH_WIDTH-1:0] fault_pkt_status_free_slot;

// holds the next first available slot in the FAULT_PKT_STATUS
logic [FIX_DEPTH_WIDTH-1:0] fault_pkt_status_next_free_slot;

// the logic that calculates next available free slot
priority_encoder #(
    .WIDTH (FIX_DEPTH)
) pri_enc_free (
    .bit_vec (~fault_pkt_status_valid),
    .idx     (fault_pkt_status_next_free_slot)   
);

always_ff @(posedge clk) begin : free_slot_ff
    if (!rst_n) begin
        fault_pkt_status_free_slot <= 0;
    end else begin
        fault_pkt_status_free_slot <= fault_pkt_status_next_free_slot;
    end
end

// The pkt_in_prog logic
always_ff @(posedge clk) begin : pkt_in_prog_ff
    if (!rst_n) begin
        pkt_in_prog <= '0;
    end else begin
        for (int i = 0; i < N_FEEDS; i++) begin
            if (in_valid[i] && in_sop[i]) begin
                pkt_in_prog[i] <= 1'b1;
            end else if ((in_valid[i] && in_eop[i]) || invalidate_feed[i]) begin // there is no chance that for a chunk 
                                                                                 // will be sop and eop are 1
                pkt_in_prog[i] <= 1'b0;
            end
        end
    end
end

// the logic for creating the mask to remove any of the packets from the fault_pkt_status list
// when market_line_arbiter signals that the specific packet is being served or there has been a timeout
// waiting for its fix
logic [FIX_DEPTH-1:0] remove_pkt;

always_comb begin : remove_fault_pkt_status_entry
    for (int i = 0; i < FIX_DEPTH; i++) begin
        remove_pkt[i] = (served_valid  && (served_seq  == fault_pkt_status_seq[i])) ||
                        (timeout_valid && (timeout_seq == fault_pkt_status_seq[i]));
    end
end

// set a new feed for a corrupted packet after checking the new incoming sequence ID
// Compare the sequence ID
logic [N_FEEDS-1:0]         pkt_seq_found;                      
logic [FIX_DEPTH_WIDTH-1:0] pkt_idx [N_FEEDS-1:0];

always_comb begin : find_index_logic 
    pkt_seq_found = 0;
    pkt_idx       = '{default: '0};
    for (int i = 0; i < FIX_DEPTH; i++) begin
        for (int j = 0; j < N_FEEDS; j++) begin
            if (fault_pkt_status_valid[i] && (fault_pkt_status_seq[i] == in_seq[j])) begin
                pkt_idx[j]       = i[FIX_DEPTH_WIDTH-1:0];
                pkt_seq_found[j] = 1'b1;
            end
        end
    end
end

// fault_pkt_status update
always_ff @(posedge clk) begin : fault_pkt_status_ff
    if (!rst_n) begin
        fault_pkt_status_valid <=  0;
        fault_pkt_status_feed  <= '{default: '0};
        fault_pkt_status_seq   <= '{default: '0};
    end else begin
        // we put it first so in case there is not any removal but there is an insert
        // then the insert will actually have an effect. Otherwise if the following operation
        // executes last it will void the insert. 
        fault_pkt_status_valid <= fault_pkt_status_valid & ~remove_pkt;

        // The following logic sets a feed in the corresponding pkt slot
        // when it is confirmed that the specific feed carries that packet
        for (int i = 0; i < N_FEEDS; i++) begin
            if (in_valid[i] && in_seq_valid[i] && pkt_seq_found[i] && pkt_in_prog[i]) begin
                fault_pkt_status_feed[pkt_idx[i]][i] <= 1'b1;
            end
        end

        // deassert a feed that has been cancelled by the market_line_arbiter
        // An invalidate feed and a packet checksum failure can't definitely happen
        // on the same feed and that's why two separate IFs exist and not an. else-if structure
        // however, if stall occurs in the downstream they can both happen at the same cycle
        // and thus if this logic executed last it could potentially void a registeration of a new packet failure.
        if (|invalidate_feed) begin
            for (int i = 0; i < FIX_DEPTH; i++) begin
                fault_pkt_status_feed[i] <= fault_pkt_status_feed[i] & (~invalidate_feed);
            end
        end

        // Register a new failed packet
        if (fail_valid) begin
            for (int i = 0; i < N_FEEDS; i++) begin
                fault_pkt_status_feed[fault_pkt_status_free_slot][i] <= 1'b0;
            end
            fault_pkt_status_seq[fault_pkt_status_free_slot]   <= fail_seq;
            fault_pkt_status_valid[fault_pkt_status_free_slot] <= 1'b1; 
        end
    end    
end

// Driving the fix_avail to the market_line_arbiter
// which tells the it which feed(s) contain a fix
logic [N_FEEDS-1:0] fix_avail_next;

always_comb begin : fix_avail_next_logic
    fix_avail_next = 0;
    for (int i = 0; i < FIX_DEPTH; i++) begin
        fix_avail_next |= {N_FEEDS{fault_pkt_status_valid[i]}} & fault_pkt_status_feed[i];  
    end    
end

always_ff @(posedge clk) begin : fix_avail_ff
    if (!rst_n) begin
        fix_avail <= 0;
    end else begin
        fix_avail <= fix_avail_next;
    end
end

endmodule