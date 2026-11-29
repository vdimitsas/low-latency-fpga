module checksum #(
    parameter int DATA_W = 64,
    parameter int SEQ_W  = 32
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

    // sum of the words the UDP checksum covers in this beat
    input  logic [18:0]       in_beat_sum,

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
    output logic              skip_checksum_check,

    // the cumulative sum CHECKSUM
    output logic              acc_sum_valid,
    output logic [25:0]       acc_sum
);

// -------------------------------------------------------------------------
// The counter stops after beat 3, the beat that carries the UDP checksum
// field
// -------------------------------------------------------------------------
localparam INITIAL_BEATS_NUM       = 4;
localparam BEAT3                   = 3;
localparam INITIAL_BEATS_NUM_WIDTH = $clog2(INITIAL_BEATS_NUM+1); 

// -------------------------------------------------------------------------
// counter - controller that holds at which beat the flow currently is, so
// that no_check can read the UDP checksum field on beat 3
// -------------------------------------------------------------------------
logic [INITIAL_BEATS_NUM_WIDTH-1:0] init_beat_ctr;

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
logic [18:0]                 skid_beat_sum;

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
logic [18:0]                 sel_input_beat_sum;

// The checksum accumulator
logic [25:0] checksum_acc;

// -------------------------------------------------------------------------
// This is a sticky bit that is set to 1 if the UDP checksum in beat 3 is 0
// That means the sender never calculated the UDP checksum and thus, neither
// the parser should. So chunks should pass without checksum calculation 
// -------------------------------------------------------------------------
logic no_check;

// The boundary registers
logic              valid_q;
logic [DATA_W-1:0] data_q;
logic [SEQ_W-1:0]  seq_q;
logic              seq_valid_q;
logic              sop_q;
logic              eop_q;
logic [$clog2(DATA_W/8)-1:0] byte_cnt_q;

assign boundary_ready = (~valid_q) | out_ready;

assign in_ready       = ~skid_valid;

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
        skid_sop <= 0;
    end else if (skid_valid_set) begin
        skid_sop <= in_sop;
    end
end

always_ff @(posedge clk) begin : skid_eop_ff
    if (!rst_n) begin
        skid_eop <= 0;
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

always_ff @(posedge clk) begin : skid_beat_sum_ff
    if (!rst_n) begin
        skid_beat_sum <= 0;
    end else if (skid_valid_set) begin
        skid_beat_sum <= in_beat_sum;
    end
end

// The MUX signals
assign sel_input_valid     = (in_valid & in_ready) | skid_valid;
assign sel_input_data      = (skid_valid) ? skid_data      : in_data;
assign sel_input_seq       = (skid_valid) ? skid_seq       : in_seq;
assign sel_input_seq_valid = (skid_valid) ? skid_seq_valid : in_seq_valid;
assign sel_input_sop       = (skid_valid) ? skid_sop       : in_sop;
assign sel_input_eop       = (skid_valid) ? skid_eop       : in_eop;
assign sel_input_byte_cnt  = (skid_valid) ? skid_byte_cnt  : in_byte_cnt;
assign sel_input_beat_sum  = (skid_valid) ? skid_beat_sum  : in_beat_sum;

always_ff @(posedge clk) begin : init_beat_ctr_ff
    if (!rst_n) begin
        init_beat_ctr <= 0;
    end else if (sel_input_valid && boundary_ready) begin
        if (sel_input_sop) begin
            init_beat_ctr <= 1;
        end else if (init_beat_ctr != INITIAL_BEATS_NUM) begin
            init_beat_ctr <= init_beat_ctr + 1;
        end
    end
end

always_ff @(posedge clk) begin : no_check_ff
    if (!rst_n) begin
        no_check <= 1'b0;
    end else if (sel_input_valid && boundary_ready && sel_input_sop) begin
        no_check <= 1'b0;
    end else if (sel_input_valid && boundary_ready && (init_beat_ctr == BEAT3) && (sel_input_data[31:16] == 0)) begin
        no_check <= 1'b1;
    end
end

// The checksum accumulator
always_ff @(posedge clk) begin : accum_ff
    if (!rst_n) begin
        checksum_acc <= 0;
    end else if (sel_input_valid && boundary_ready && sel_input_sop) begin
        checksum_acc <= 0;
    end else if (sel_input_valid && boundary_ready) begin
        checksum_acc <= checksum_acc + sel_input_beat_sum;
    end
end

// boundary registers
always_ff @(posedge clk) begin : boundary_ff
    if (!rst_n) begin
        valid_q      <= 1'b0;
        data_q       <= 0;
        seq_q        <= 0;
        seq_valid_q  <= 1'b0;
        sop_q        <= 1'b0;
        eop_q        <= 1'b0;
        byte_cnt_q   <= 0;
    end else if (boundary_ready) begin
        valid_q      <= sel_input_valid;
        data_q       <= sel_input_data;
        seq_q        <= sel_input_seq;
        seq_valid_q  <= sel_input_seq_valid;
        sop_q        <= sel_input_sop;
        eop_q        <= sel_input_eop;
        byte_cnt_q   <= sel_input_byte_cnt;
    end
end

assign out_valid           = valid_q;
assign out_data            = data_q;
assign out_seq             = seq_q;
assign out_seq_valid       = seq_valid_q;
assign out_sop             = sop_q;
assign out_eop             = eop_q;
assign out_byte_cnt        = byte_cnt_q;
assign skip_checksum_check = no_check;
assign acc_sum_valid       = valid_q & eop_q;
assign acc_sum             = checksum_acc;

endmodule