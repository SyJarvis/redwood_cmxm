module cmxm_ctrl
  import cmxm_pkg::*;
#(
  parameter int BUF_DEPTH = 4,
  parameter int BUF_CNT_W = $clog2(BUF_DEPTH) + 1
) (
  input  logic                 clk,
  input  logic                 rst_n,

  // 状态指示
  output logic                 ctrl_busy,

  // Task FIFO 读侧
  input  logic                 task_fifo_empty,
  input  task_desc_t           task_fifo_dout,
  output logic                 task_fifo_pop,

  // CMEM A/B 读请求控制
  output logic                 cmem_a_req,
  input  logic                 cmem_a_gnt,
  output logic [ADDR_W-1:0]    cmem_a_addr,
  input  logic                 cmem_a_rvalid,

  output logic                 cmem_b_req,
  input  logic                 cmem_b_gnt,
  output logic [ADDR_W-1:0]    cmem_b_addr,
  input  logic                 cmem_b_rvalid,

  // A/B 预取 Skid Buffer 交互
  input  logic                 a_buf_empty,
  input  logic [BUF_CNT_W-1:0] a_buf_cnt,
  output logic                 a_buf_pop,

  input  logic                 b_buf_empty,
  input  logic [BUF_CNT_W-1:0] b_buf_cnt,
  output logic                 b_buf_pop,
  output logic [2:0]           b_gemm_row_sel,

  // 核心阵列控制
  output logic                 arr_pipe_en,
  output logic                 arr_flush,
  output logic                 arr_mode,
  output logic                 arr_in_valid,
  output logic                 arr_in_clear,
  output logic                 arr_in_last,
  output logic [ARRAY_M-1:0]   arr_gemv_k_mask,
  output logic [2:0]           arr_drain_row_sel,
  input  logic                 arr_tile_done,

  // 输出 FIFO 写侧控制
  input  logic                 out_fifo_full,
  output logic                 out_fifo_push,
  output logic [ARRAY_N-1:0]   out_lane_mask,
  output logic                 out_last,
  output logic [3:0]           out_task_id
);

  typedef enum logic [1:0] {
    S_IDLE    = 2'd0,
    S_COMPUTE = 2'd1,
    S_DRAIN   = 2'd2
  } state_t;

  // 只保存跨 Tile 仍需使用的字段。A 基址和 M 在弹出时直接装入独立计数器。
  typedef struct packed {
    logic [16:0]       b_tile_stride;
    logic [16:0]       a_tile_stride;
    logic [ADDR_W-1:0] b_base_addr;
    logic [15:0]       k_dim;
    logic [15:0]       n_dim;
    logic              mode;
    logic [3:0]        task_id;
  } active_task_t;

  state_t       state;
  active_task_t cur_desc;
  logic [2:0]   reserved_unused;
  assign reserved_unused = task_fifo_dout.reserved_0;

  // M/N 剩余维度与当前 Tile 基址
  logic [15:0]       m_rem;
  logic [15:0]       n_rem;
  logic [ADDR_W-1:0] a_mtile_base;
  logic [ADDR_W-1:0] b_ntile_base;

  // 当前 Tile 访存与喂数计数
  logic [ADDR_W-1:0] a_req_addr;
  logic [ADDR_W-1:0] b_req_addr;
  logic [15:0]       a_req_rem;
  logic [15:0]       b_req_rem;
  logic [15:0]       feed_rem;
  logic [15:0]       feed_idx;
  logic [2:0]        drain_row;

  // CMEM 在途读响应计数器（确保反压冻结时 Skid Buffer 绝不溢出）
  logic [1:0]        a_inflight_cnt;
  logic [1:0]        b_inflight_cnt;

  // 辅助组合量：新任务与当前任务的 ceil(K/8)
  logic [15:0] new_k_groups, cur_k_groups;

  assign new_k_groups = ((task_fifo_dout.k_dim - 16'd1) >> 3) + 16'd1;
  assign cur_k_groups = ((cur_desc.k_dim - 16'd1) >> 3) + 16'd1;

  // 当前 Tile 有效行列与边界标志
  logic [3:0] valid_rows;
  logic [3:0] valid_cols;
  logic [3:0] k_tail_cnt;
  logic       is_last_row_in_tile;
  logic       is_last_ntile;
  logic       is_last_mtile;

  assign valid_rows          = (m_rem >= 16'd8) ? 4'd8 : m_rem[3:0];
  assign valid_cols          = (n_rem >= 16'd8) ? 4'd8 : n_rem[3:0];
  assign k_tail_cnt          = (cur_desc.k_dim[2:0] == 3'd0) ? 4'd8 : {1'b0, cur_desc.k_dim[2:0]};
  assign is_last_row_in_tile = ({1'b0, drain_row} == (valid_rows - 4'd1));
  assign is_last_ntile       = (n_rem <= 16'd8);
  assign is_last_mtile       = (m_rem <= 16'd8);

  // 无乘法器地址步进（A 步长单位 8B，B 步长单位 64B）
  logic [ADDR_W-1:0] next_a_mtile_base;
  logic [ADDR_W-1:0] next_b_ntile_base;

  assign next_a_mtile_base = a_mtile_base + {cur_desc.a_tile_stride[ADDR_W-4:0], 3'b000};
  assign next_b_ntile_base = b_ntile_base + {cur_desc.b_tile_stride[ADDR_W-7:0], 6'b000000};

  // 下游反压与信用检查
  logic       down_stall;
  logic [3:0] a_used_slots;
  logic [3:0] b_used_slots;
  logic       a_req_fire;
  logic       b_req_fire;

  assign down_stall   = out_fifo_full;
  assign a_used_slots = {1'b0, a_buf_cnt} + {2'b00, a_inflight_cnt};
  assign b_used_slots = {1'b0, b_buf_cnt} + {2'b00, b_inflight_cnt};

  assign cmem_a_req   = (state == S_COMPUTE) && (a_req_rem > 16'd0)
                     && !down_stall && (a_used_slots < 4'(BUF_DEPTH));
  assign cmem_b_req   = (state == S_COMPUTE) && (b_req_rem > 16'd0)
                     && !down_stall && (b_used_slots < 4'(BUF_DEPTH));
  assign cmem_a_addr  = a_req_addr;
  assign cmem_b_addr  = b_req_addr;

  assign a_req_fire   = cmem_a_req && cmem_a_gnt;
  assign b_req_fire   = cmem_b_req && cmem_b_gnt;

  // 阵列喂数与全局流水线使能
  logic feed_avail;

  assign feed_avail      = !a_buf_empty && !b_buf_empty;
  assign arr_mode        = cur_desc.mode;
  assign arr_pipe_en     = (state == S_COMPUTE) && !arr_tile_done && !down_stall
                        && ((feed_rem == 16'd0) || feed_avail);
  assign arr_in_valid    = arr_pipe_en && (feed_rem > 16'd0);
  assign arr_in_clear    = arr_in_valid && (feed_idx == 16'd0);
  assign arr_in_last     = arr_in_valid && (feed_rem == 16'd1);

  assign a_buf_pop       = arr_in_valid;
  assign b_buf_pop       = arr_in_valid
                        && ((cur_desc.mode == MODE_GEMV)
                            || (feed_idx[2:0] == 3'd7)
                            || (feed_rem == 16'd1));
  assign b_gemm_row_sel  = feed_idx[2:0];

  // GEMV 尾拍 K 维通道掩码与输出 N 维通道掩码
  always_comb begin
    for (int i = 0; i < ARRAY_M; i++) begin
      arr_gemv_k_mask[i] = (feed_rem == 16'd1) ? (4'(i) < k_tail_cnt) : 1'b1;
    end
    for (int j = 0; j < ARRAY_N; j++) begin
      out_lane_mask[j] = (4'(j) < valid_cols);
    end
  end

  // 排空与背靠背任务弹出控制
  logic drain_tile_finish;
  logic drain_task_finish;

  assign out_fifo_push     = (state == S_DRAIN) && !out_fifo_full;
  assign drain_tile_finish = out_fifo_push && is_last_row_in_tile;
  assign drain_task_finish = drain_tile_finish && is_last_ntile && is_last_mtile;

  assign arr_drain_row_sel = drain_row;
  assign arr_flush         = drain_tile_finish;
  assign out_last          = is_last_row_in_tile && is_last_ntile && is_last_mtile;
  assign out_task_id       = cur_desc.task_id;
  assign ctrl_busy         = (state != S_IDLE);

  // 空闲时弹出新任务，或在当前任务最后一拍排空时零气泡背靠背弹出下一任务
  assign task_fifo_pop     = !task_fifo_empty && ((state == S_IDLE) || drain_task_finish);

  // -------------------------------------------------------------------------
  // 主状态机与计数器时序逻辑
  // -------------------------------------------------------------------------
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      state          <= S_IDLE;
      cur_desc       <= '0;
      m_rem          <= '0;
      n_rem          <= '0;
      a_mtile_base   <= '0;
      b_ntile_base   <= '0;
      a_req_addr     <= '0;
      b_req_addr     <= '0;
      a_req_rem      <= '0;
      b_req_rem      <= '0;
      feed_rem       <= '0;
      feed_idx       <= '0;
      drain_row      <= '0;
      a_inflight_cnt <= '0;
      b_inflight_cnt <= '0;
    end else begin
      // 持续追踪在途读响应（跨任意状态有效）
      a_inflight_cnt <= a_inflight_cnt + {1'b0, a_req_fire} - {1'b0, cmem_a_rvalid};
      b_inflight_cnt <= b_inflight_cnt + {1'b0, b_req_fire} - {1'b0, cmem_b_rvalid};

      if (task_fifo_pop) begin
        cur_desc.b_tile_stride <= task_fifo_dout.b_tile_stride;
        cur_desc.a_tile_stride <= task_fifo_dout.a_tile_stride;
        cur_desc.b_base_addr   <= task_fifo_dout.b_base_addr;
        cur_desc.k_dim         <= task_fifo_dout.k_dim;
        cur_desc.n_dim         <= task_fifo_dout.n_dim;
        cur_desc.mode          <= task_fifo_dout.mode;
        cur_desc.task_id       <= task_fifo_dout.task_id;
      end

      case (state)
        S_IDLE: begin
          if (task_fifo_pop) begin
            m_rem        <= (task_fifo_dout.mode == MODE_GEMV) ? 16'd1 : task_fifo_dout.m_dim;
            n_rem        <= task_fifo_dout.n_dim;
            a_mtile_base <= task_fifo_dout.a_base_addr;
            b_ntile_base <= task_fifo_dout.b_base_addr;
            a_req_addr   <= task_fifo_dout.a_base_addr;
            b_req_addr   <= task_fifo_dout.b_base_addr;
            a_req_rem    <= (task_fifo_dout.mode == MODE_GEMV) ? new_k_groups : task_fifo_dout.k_dim;
            b_req_rem    <= new_k_groups;
            feed_rem     <= (task_fifo_dout.mode == MODE_GEMV) ? new_k_groups : task_fifo_dout.k_dim;
            feed_idx     <= 16'd0;
            state        <= S_COMPUTE;
          end
        end

        S_COMPUTE: begin
          if (a_req_fire) begin
            a_req_addr <= a_req_addr + ADDR_W'(8);
            a_req_rem  <= a_req_rem - 16'd1;
          end
          if (b_req_fire) begin
            b_req_addr <= b_req_addr + ADDR_W'(64);
            b_req_rem  <= b_req_rem - 16'd1;
          end
          if (arr_in_valid) begin
            feed_rem <= feed_rem - 16'd1;
            feed_idx <= feed_idx + 16'd1;
          end
          if (arr_tile_done) begin
            drain_row <= 3'd0;
            state     <= S_DRAIN;
          end
        end

        S_DRAIN: begin
          if (out_fifo_push) begin
            if (!is_last_row_in_tile) begin
              drain_row <= drain_row + 3'd1;
            end else if (!is_last_ntile) begin
              // 切下一个 N-Tile（同一 M-Tile）
              n_rem        <= n_rem - 16'd8;
              b_ntile_base <= next_b_ntile_base;
              a_req_addr   <= a_mtile_base;
              b_req_addr   <= next_b_ntile_base;
              a_req_rem    <= (cur_desc.mode == MODE_GEMV) ? cur_k_groups : cur_desc.k_dim;
              b_req_rem    <= cur_k_groups;
              feed_rem     <= (cur_desc.mode == MODE_GEMV) ? cur_k_groups : cur_desc.k_dim;
              feed_idx     <= 16'd0;
              state        <= S_COMPUTE;
            end else if (!is_last_mtile) begin
              // 切下一个 M-Tile（复位 N-Tile 到 0，仅 GEMM 可达）
              m_rem        <= m_rem - 16'd8;
              n_rem        <= cur_desc.n_dim;
              a_mtile_base <= next_a_mtile_base;
              b_ntile_base <= cur_desc.b_base_addr;
              a_req_addr   <= next_a_mtile_base;
              b_req_addr   <= cur_desc.b_base_addr;
              a_req_rem    <= cur_desc.k_dim;
              b_req_rem    <= cur_k_groups;
              feed_rem     <= cur_desc.k_dim;
              feed_idx     <= 16'd0;
              state        <= S_COMPUTE;
            end else if (task_fifo_pop) begin
              // 当前任务结束，立即无缝启动队列中的下一条任务
              m_rem        <= (task_fifo_dout.mode == MODE_GEMV) ? 16'd1 : task_fifo_dout.m_dim;
              n_rem        <= task_fifo_dout.n_dim;
              a_mtile_base <= task_fifo_dout.a_base_addr;
              b_ntile_base <= task_fifo_dout.b_base_addr;
              a_req_addr   <= task_fifo_dout.a_base_addr;
              b_req_addr   <= task_fifo_dout.b_base_addr;
              a_req_rem    <= (task_fifo_dout.mode == MODE_GEMV) ? new_k_groups : task_fifo_dout.k_dim;
              b_req_rem    <= new_k_groups;
              feed_rem     <= (task_fifo_dout.mode == MODE_GEMV) ? new_k_groups : task_fifo_dout.k_dim;
              feed_idx     <= 16'd0;
              state        <= S_COMPUTE;
            end else begin
              state <= S_IDLE;
            end
          end
        end

        default: state <= S_IDLE;
      endcase
    end
  end

endmodule
