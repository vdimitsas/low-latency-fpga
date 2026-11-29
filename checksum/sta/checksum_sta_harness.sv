// -----------------------------------------------------------------------------
// checksum_sta_harness
//
// Synthesis harness. NOT design RTL and NOT part of the pipeline.
//
// checksum holds registers inside it, but the slice and the adder tree are fed
// from the input ports, and acc_sum and acc_sum_valid go straight to the
// output ports. Without a harness those ends have no assumed I/O budget and are
// not timed.
//
// This harness flops every input and every output of checksum. That turns both
// ends into register to register paths, and the reported worst path is then
// the logic depth of the block itself.
//
// The flops here are an artefact of the measurement, not of the design.
// -----------------------------------------------------------------------------

module checksum_sta_harness #(
    parameter int DATA_W = 64,
    parameter int SEQ_W  = 32
) (
    input  logic              clk,
    input  logic              rst_n,

    input  logic              in_valid,
    output logic              in_ready,
    input  logic [DATA_W-1:0] in_data,
    input  logic [SEQ_W-1:0]  in_seq,
    input  logic              in_seq_valid,
    input  logic              in_sop,
    input  logic              in_eop,
    input  logic [$clog2(DATA_W/8)-1:0] in_byte_cnt,
    input  logic [18:0]       in_beat_sum,

    output logic              out_valid,
    input  logic              out_ready,
    output logic [DATA_W-1:0] out_data,
    output logic [SEQ_W-1:0]  out_seq,
    output logic              out_seq_valid,
    output logic              out_sop,
    output logic              out_eop,
    output logic [$clog2(DATA_W/8)-1:0] out_byte_cnt,

    output logic              skip_checksum_check,
    output logic              acc_sum_valid,
    output logic [25:0]       acc_sum
);

    localparam int BYTE_CNT_W = $clog2(DATA_W/8);

    // -------------------------------------------------------------------------
    // input side registers
    // -------------------------------------------------------------------------
    logic                  in_valid_q;
    logic [DATA_W-1:0]     in_data_q;
    logic [SEQ_W-1:0]      in_seq_q;
    logic                  in_seq_valid_q;
    logic                  in_sop_q;
    logic                  in_eop_q;
    logic [BYTE_CNT_W-1:0] in_byte_cnt_q;
    logic [18:0]           in_beat_sum_q;
    logic                  out_ready_q;

    always_ff @(posedge clk) begin
        if (!rst_n) begin
            in_valid_q     <= '0;
            in_data_q      <= '0;
            in_seq_q       <= '0;
            in_seq_valid_q <= '0;
            in_sop_q       <= '0;
            in_eop_q       <= '0;
            in_byte_cnt_q  <= '0;
            in_beat_sum_q  <= '0;
            out_ready_q    <= '0;
        end else begin
            in_valid_q     <= in_valid;
            in_data_q      <= in_data;
            in_seq_q       <= in_seq;
            in_seq_valid_q <= in_seq_valid;
            in_sop_q       <= in_sop;
            in_eop_q       <= in_eop;
            in_byte_cnt_q  <= in_byte_cnt;
            in_beat_sum_q  <= in_beat_sum;
            out_ready_q    <= out_ready;
        end
    end

    // -------------------------------------------------------------------------
    // device under test
    // -------------------------------------------------------------------------
    logic                  dut_in_ready;
    logic                  dut_out_valid;
    logic [DATA_W-1:0]     dut_out_data;
    logic [SEQ_W-1:0]      dut_out_seq;
    logic                  dut_out_seq_valid;
    logic                  dut_out_sop;
    logic                  dut_out_eop;
    logic [BYTE_CNT_W-1:0] dut_out_byte_cnt;
    logic                  dut_skip_checksum_check;
    logic                  dut_acc_sum_valid;
    logic [25:0]           dut_acc_sum;

    checksum #(
        .DATA_W (DATA_W),
        .SEQ_W  (SEQ_W)
    ) u_checksum (
        .clk           (clk),
        .rst_n         (rst_n),

        .in_valid      (in_valid_q),
        .in_ready      (dut_in_ready),
        .in_data       (in_data_q),
        .in_seq        (in_seq_q),
        .in_seq_valid  (in_seq_valid_q),
        .in_sop        (in_sop_q),
        .in_eop        (in_eop_q),
        .in_byte_cnt   (in_byte_cnt_q),
        .in_beat_sum   (in_beat_sum_q),

        .out_valid     (dut_out_valid),
        .out_ready     (out_ready_q),
        .out_data      (dut_out_data),
        .out_seq       (dut_out_seq),
        .out_seq_valid (dut_out_seq_valid),
        .out_sop       (dut_out_sop),
        .out_eop       (dut_out_eop),
        .out_byte_cnt  (dut_out_byte_cnt),

        .skip_checksum_check (dut_skip_checksum_check),
        .acc_sum_valid       (dut_acc_sum_valid),
        .acc_sum             (dut_acc_sum)
    );

    // -------------------------------------------------------------------------
    // output side registers
    // -------------------------------------------------------------------------
    always_ff @(posedge clk) begin
        if (!rst_n) begin
            in_ready      <= '0;
            out_valid     <= '0;
            out_data      <= '0;
            out_seq       <= '0;
            out_seq_valid <= '0;
            out_sop       <= '0;
            out_eop       <= '0;
            out_byte_cnt  <= '0;
            skip_checksum_check <= '0;
            acc_sum_valid       <= '0;
            acc_sum             <= '0;
        end else begin
            in_ready      <= dut_in_ready;
            out_valid     <= dut_out_valid;
            out_data      <= dut_out_data;
            out_seq       <= dut_out_seq;
            out_seq_valid <= dut_out_seq_valid;
            out_sop       <= dut_out_sop;
            out_eop       <= dut_out_eop;
            out_byte_cnt  <= dut_out_byte_cnt;
            skip_checksum_check <= dut_skip_checksum_check;
            acc_sum_valid       <= dut_acc_sum_valid;
            acc_sum             <= dut_acc_sum;
        end
    end

endmodule
