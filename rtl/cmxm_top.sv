module cmxm_top
  import cmxm_pkg::*;
(
  input  logic                               clk,
  input  logic                               rst_n,

  // 状态接口
  output logic                               busy,
  output logic                               task_done,
  output logic [3:0]                         task_done_id,

  // 任务控制接口（来自 CTM / SE）
  input  logic                               task_valid,
  output logic                               task_ready,
  input  logic [127:0]                       task_desc,

  // 本地存储 CMEM A 读接口（64-bit，8B 对齐）
  output logic                               cmem_a_req,
  input  logic                               cmem_a_gnt,
  output logic [ADDR_W-1:0]                  cmem_a_addr,
  input  logic                               cmem_a_rvalid,
  input  logic [ARRAY_M*DW_IN-1:0]           cmem_a_rdata,

  // 本地存储 CMEM B 读接口（512-bit，64B 对齐）
  output logic                               cmem_b_req,
  input  logic                               cmem_b_gnt,
  output logic [ADDR_W-1:0]                  cmem_b_addr,
  input  logic                               cmem_b_rvalid,
  input  logic [ARRAY_M*ARRAY_N*DW_IN-1:0]   cmem_b_rdata,

  // 流式结果输出接口（去往 CVXM，256-bit = 8x INT32）
  output logic                               out_valid,
  input  logic                               out_ready,
  output logic [ARRAY_N*DW_ACC-1:0]          out_data,
  output logic [ARRAY_N-1:0]                 out_lane_mask,
  output logic                               out_last,
  output logic [3:0]                         out_task_id
);

  localparam int BUF_DEPTH = 4;
  localparam int BUF_CNT_W = $clog2(BUF_DEPTH) + 1;
  localparam int OUT_DW    = (ARRAY_N * DW_ACC) + ARRAY_N + 1 + 4; // 269-bit

  // -------------------------------------------------------------------------
  // 1. 深度为 2 的任务描述符 FIFO
  // -------------------------------------------------------------------------
  logic        task_fifo_full;
  logic        task_fifo_empty;
  logic        task_fifo_pop;
  logic [127:0] task_fifo_dout_raw;
  logic [1:0]  task_fifo_cnt_unused;

  assign task_ready = !task_fifo_full;

  cmxm_fifo #(
    .DW    (128),
    .DEPTH (2)
  ) u_task_fifo (
    .clk   (clk),
    .rst_n (rst_n),
    .push  (task_valid),
    .din   (task_desc),
    .full  (task_fifo_full),
    .pop   (task_fifo_pop),
    .dout  (task_fifo_dout_raw),
    .empty (task_fifo_empty),
    .count (task_fifo_cnt_unused)
  );

  // -------------------------------------------------------------------------
  // 2. CMEM A/B 预取 Skid Buffer（B FIFO 同时充当 GEMM 8 行 Line Buffer）
  // -------------------------------------------------------------------------
  logic                               a_buf_full_unused;
  logic                               a_buf_empty;
  logic                               a_buf_pop;
  logic [BUF_CNT_W-1:0]               a_buf_cnt;
  logic [ARRAY_M*DW_IN-1:0]           a_buf_dout;

  logic                               b_buf_full_unused;
  logic                               b_buf_empty;
  logic                               b_buf_pop;
  logic [BUF_CNT_W-1:0]               b_buf_cnt;
  logic [ARRAY_M*ARRAY_N*DW_IN-1:0]   b_buf_dout;
  logic [2:0]                         b_gemm_row_sel;

  cmxm_fifo #(
    .DW    (ARRAY_M * DW_IN),
    .DEPTH (BUF_DEPTH)
  ) u_a_buf (
    .clk   (clk),
    .rst_n (rst_n),
    .push  (cmem_a_rvalid),
    .din   (cmem_a_rdata),
    .full  (a_buf_full_unused),
    .pop   (a_buf_pop),
    .dout  (a_buf_dout),
    .empty (a_buf_empty),
    .count (a_buf_cnt)
  );

  cmxm_fifo #(
    .DW    (ARRAY_M * ARRAY_N * DW_IN),
    .DEPTH (BUF_DEPTH)
  ) u_b_buf (
    .clk   (clk),
    .rst_n (rst_n),
    .push  (cmem_b_rvalid),
    .din   (cmem_b_rdata),
    .full  (b_buf_full_unused),
    .pop   (b_buf_pop),
    .dout  (b_buf_dout),
    .empty (b_buf_empty),
    .count (b_buf_cnt)
  );

  // -------------------------------------------------------------------------
  // 3. 控制状态机与核心 8x8 阵列互联
  // -------------------------------------------------------------------------
  logic                     ctrl_busy;
  logic                     arr_pipe_en;
  logic                     arr_flush;
  logic                     arr_mode;
  logic                     arr_in_valid;
  logic                     arr_in_clear;
  logic                     arr_in_last;
  logic [ARRAY_M-1:0]       arr_gemv_k_mask;
  logic [2:0]               arr_drain_row_sel;
  logic                     arr_tile_done;
  logic [ARRAY_N*DW_ACC-1:0] arr_result_row;

  logic                     out_fifo_full;
  logic                     out_fifo_empty;
  logic                     out_fifo_push;
  logic [ARRAY_N-1:0]       ctrl_lane_mask;
  logic                     ctrl_out_last;
  logic [3:0]               ctrl_out_task_id;
  logic [BUF_CNT_W-1:0]     out_fifo_cnt_unused;

  cmxm_ctrl #(
    .BUF_DEPTH (BUF_DEPTH)
  ) u_ctrl (
    .clk               (clk),
    .rst_n             (rst_n),
    .ctrl_busy         (ctrl_busy),
    .task_fifo_empty   (task_fifo_empty),
    .task_fifo_dout    (task_desc_t'(task_fifo_dout_raw)),
    .task_fifo_pop     (task_fifo_pop),
    .cmem_a_req        (cmem_a_req),
    .cmem_a_gnt        (cmem_a_gnt),
    .cmem_a_addr       (cmem_a_addr),
    .cmem_a_rvalid     (cmem_a_rvalid),
    .cmem_b_req        (cmem_b_req),
    .cmem_b_gnt        (cmem_b_gnt),
    .cmem_b_addr       (cmem_b_addr),
    .cmem_b_rvalid     (cmem_b_rvalid),
    .a_buf_empty       (a_buf_empty),
    .a_buf_cnt         (a_buf_cnt),
    .a_buf_pop         (a_buf_pop),
    .b_buf_empty       (b_buf_empty),
    .b_buf_cnt         (b_buf_cnt),
    .b_buf_pop         (b_buf_pop),
    .b_gemm_row_sel    (b_gemm_row_sel),
    .arr_pipe_en       (arr_pipe_en),
    .arr_flush         (arr_flush),
    .arr_mode          (arr_mode),
    .arr_in_valid      (arr_in_valid),
    .arr_in_clear      (arr_in_clear),
    .arr_in_last       (arr_in_last),
    .arr_gemv_k_mask   (arr_gemv_k_mask),
    .arr_drain_row_sel (arr_drain_row_sel),
    .arr_tile_done     (arr_tile_done),
    .out_fifo_full     (out_fifo_full),
    .out_fifo_push     (out_fifo_push),
    .out_lane_mask     (ctrl_lane_mask),
    .out_last          (ctrl_out_last),
    .out_task_id       (ctrl_out_task_id)
  );

  // GEMM 模式下从 512-bit 队头按行切片出 64-bit
  logic [ARRAY_N*DW_IN-1:0] b_gemm_slice;
  assign b_gemm_slice = b_buf_dout[b_gemm_row_sel * (ARRAY_N * DW_IN) +: (ARRAY_N * DW_IN)];

  cmxm_array u_array (
    .clk            (clk),
    .rst_n          (rst_n),
    .pipe_en        (arr_pipe_en),
    .flush          (arr_flush),
    .mode           (arr_mode),
    .in_valid       (arr_in_valid),
    .in_clear       (arr_in_clear),
    .in_last        (arr_in_last),
    .gemv_k_mask    (arr_gemv_k_mask),
    .a_in           (a_buf_dout),
    .b_gemm_in      (b_gemm_slice),
    .b_gemv_in      (b_buf_dout),
    .drain_row_sel  (arr_drain_row_sel),
    .tile_done      (arr_tile_done),
    .result_row_out (arr_result_row)
  );

  // -------------------------------------------------------------------------
  // 4. N 维越界通道清零与流式输出 FIFO
  // -------------------------------------------------------------------------
  logic [ARRAY_N*DW_ACC-1:0] masked_result_row;
  logic [OUT_DW-1:0]         out_fifo_din;
  logic [OUT_DW-1:0]         out_fifo_dout;

  always_comb begin
    for (int j = 0; j < ARRAY_N; j++) begin
      masked_result_row[j*DW_ACC +: DW_ACC] = ctrl_lane_mask[j]
                                            ? arr_result_row[j*DW_ACC +: DW_ACC]
                                            : 32'd0;
    end
  end

  assign out_fifo_din = {ctrl_out_task_id, ctrl_out_last, ctrl_lane_mask, masked_result_row};

  cmxm_fifo #(
    .DW    (OUT_DW),
    .DEPTH (BUF_DEPTH)
  ) u_out_fifo (
    .clk   (clk),
    .rst_n (rst_n),
    .push  (out_fifo_push),
    .din   (out_fifo_din),
    .full  (out_fifo_full),
    .pop   (out_ready),
    .dout  (out_fifo_dout),
    .empty (out_fifo_empty),
    .count (out_fifo_cnt_unused)
  );

  assign out_valid = !out_fifo_empty;
  assign {out_task_id, out_last, out_lane_mask, out_data} = out_fifo_dout;

  // -------------------------------------------------------------------------
  // 5. 状态输出与单周期 task_done 脉冲（严格滞后 out_last 握手 1 拍）
  // -------------------------------------------------------------------------
  assign busy = !task_fifo_empty || ctrl_busy || !out_fifo_empty;

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      task_done    <= 1'b0;
      task_done_id <= 4'd0;
    end else begin
      task_done <= out_valid && out_ready && out_last;
      if (out_valid && out_ready && out_last) begin
        task_done_id <= out_task_id;
      end
    end
  end

endmodule
