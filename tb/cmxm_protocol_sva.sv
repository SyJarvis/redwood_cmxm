// 仿真专用，随测试台一起编译。所有握手及前一拍历史均按上升沿采样。
module cmxm_protocol_sva
  import cmxm_pkg::*;
#(
  parameter int BUF_DEPTH = 4,
  parameter int CNT_W = $clog2(BUF_DEPTH) + 1
) (
  input logic clk, rst_n, busy, task_done, task_valid, task_ready,
  input logic [3:0] task_done_id, out_task_id,
  input logic [127:0] task_desc,
  input logic out_valid, out_ready, out_last,
  input logic [ARRAY_N-1:0] out_lane_mask,
  input logic [ARRAY_N*DW_ACC-1:0] out_data, arr_result_row,
  input logic cmem_a_req, cmem_a_gnt, cmem_a_rvalid,
  input logic cmem_b_req, cmem_b_gnt, cmem_b_rvalid,
  input logic [ADDR_W-1:0] cmem_a_addr, cmem_b_addr,

  input logic task_fifo_pop, out_fifo_push, out_fifo_full, ctrl_out_last,
  input logic [1:0] task_count, state, a_inflight, b_inflight,
  input logic [CNT_W-1:0] out_count, a_buf_cnt, b_buf_cnt,
  input logic a_buf_pop, b_buf_pop, a_buf_empty, b_buf_empty,
  input logic arr_mode, arr_pipe_en, arr_in_valid, arr_tile_done, arr_flush,
  input logic [2:0] arr_drain_row_sel,
  input logic [15:0] a_req_rem, b_req_rem, feed_rem, feed_idx
);
  initial $display("CMXM_PROTOCOL_SVA_ACTIVE");

  localparam logic [1:0] IDLE = 2'd0, COMPUTE = 2'd1, DRAIN = 2'd2;
  wire reset = !rst_n;
  logic history;
  default clocking cb @(posedge clk); endclocking
  default disable iff (reset);

  wire accept_task = task_valid && task_ready;
  wire take_beat   = out_valid && out_ready;
  wire finish_task = take_beat && out_last;
  wire queue_last  = out_fifo_push && ctrl_out_last;

  // 未交付末拍的任务至多为任务 FIFO 2 条 + 控制器 1 条 + 输出 FIFO 每槽 1 条。
  // 以接收顺序记录每条任务的 ID 和预期拍数，允许 ID 重复及同拍接收、完成。
  localparam int CAP = 2 + 1 + BUF_DEPTH;
  localparam int PTR_W = $clog2(CAP);
  logic [PTR_W-1:0] head, tail;
  logic [PTR_W:0] pending, queued_lasts;
  logic [3:0] ids [CAP];
  logic [31:0] beats [CAP];
  wire [3:0] head_id = ids[head];
  wire [31:0] head_beats = beats[head];
  wire [31:0] rows = task_desc[4] ? 32'd1 : {16'd0, task_desc[23:8]};
  wire [31:0] col_tiles = ({16'd0, task_desc[39:24]} + 32'd7) >> 3;

  function automatic logic [PTR_W-1:0] advance(input logic [PTR_W-1:0] ptr);
    return (ptr == PTR_W'(CAP-1)) ? '0 : ptr + 1'b1;
  endfunction

  // 即使整个复位脉冲落在两个时钟沿之间，也要丢弃在途读、握手历史和未完成任务。
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      history      <= 1'b0;
      head         <= '0;
      tail         <= '0;
      pending      <= '0;
      queued_lasts <= '0;
    end else begin
      history      <= 1'b1;
      pending      <= pending + (PTR_W+1)'(accept_task) - (PTR_W+1)'(finish_task);
      queued_lasts <= queued_lasts + (PTR_W+1)'(queue_last) - (PTR_W+1)'(finish_task);
      if (accept_task) begin
        ids[tail]   <= task_desc[3:0];
        beats[tail] <= rows * col_tiles;
        tail        <= advance(tail);
      end
      if (finish_task) head <= advance(head);
      else if (take_beat) beats[head] <= head_beats - 32'd1;
    end
  end

  assert property (!history |-> state == IDLE && !busy && task_ready && !out_valid &&
                   !task_done && !cmem_a_req && !cmem_b_req && !arr_tile_done)
    else $fatal(1, "CMXM_SVA_RESET_RELEASE");
  assert property (!$isunknown({task_valid, task_ready, out_valid, task_done, busy, state,
                               cmem_a_req, cmem_b_req, cmem_a_rvalid, cmem_b_rvalid}))
    else $fatal(1, "CMXM_SVA_UNKNOWN_CONTROL");
  assert property (history && $past(task_valid && !task_ready) |-> task_valid && $stable(task_desc))
    else $fatal(1, "CMXM_SVA_TASK_HOLD");
  assert property (history && $past(out_valid && !out_ready) |-> out_valid &&
                   $stable({out_data, out_lane_mask, out_last, out_task_id}))
    else $fatal(1, "CMXM_SVA_OUTPUT_HOLD");
  assert property (out_valid |-> !$isunknown({out_data, out_lane_mask, out_last, out_task_id}))
    else $fatal(1, "CMXM_SVA_OUTPUT_UNKNOWN");
  assert property (task_done == (history && $past(finish_task)))
    else $fatal(1, "CMXM_SVA_DONE_CYCLE");
  assert property (task_done |-> task_done_id == $past(out_task_id))
    else $fatal(1, "CMXM_SVA_DONE_ID");

  // 用实际队列占用和已写入的末拍数核对外部计数。下游可无限期反压。
  assert property (accept_task |-> pending < (PTR_W+1)'(CAP) || finish_task)
    else $fatal(1, "CMXM_SVA_TASK_CAPACITY");
  assert property (pending == queued_lasts + (PTR_W+1)'(task_count) + (PTR_W+1)'(state != IDLE))
    else $fatal(1, "CMXM_SVA_TASK_ACCOUNTING");
  assert property (queued_lasts <= (PTR_W+1)'(out_count) && (!out_valid || !out_last || queued_lasts != 0))
    else $fatal(1, "CMXM_SVA_LAST_ACCOUNTING");
  assert property (busy == (pending != 0))
    else $fatal(1, "CMXM_SVA_BUSY");
  assert property (out_valid |-> pending != 0 && out_task_id == head_id)
    else $fatal(1, "CMXM_SVA_TASK_ORDER");
  assert property (out_valid |-> head_beats != 0 && out_last == (head_beats == 1))
    else $fatal(1, "CMXM_SVA_BEAT_COUNT");

  // 请求未获授权时保持。只检查读响应有效位，允许无效周期和尾部字节含 X。
  wire a_fire = cmem_a_req && cmem_a_gnt;
  wire b_fire = cmem_b_req && cmem_b_gnt;
  wire [CNT_W:0] a_credit_used = {1'b0, a_buf_cnt} + (CNT_W+1)'(a_inflight);
  wire [CNT_W:0] b_credit_used = {1'b0, b_buf_cnt} + (CNT_W+1)'(b_inflight);
  assert property (history && $past(cmem_a_req && !cmem_a_gnt) |-> cmem_a_req && $stable(cmem_a_addr))
    else $fatal(1, "CMXM_SVA_A_HOLD");
  assert property (history && $past(cmem_b_req && !cmem_b_gnt) |-> cmem_b_req && $stable(cmem_b_addr))
    else $fatal(1, "CMXM_SVA_B_HOLD");
  assert property (cmem_a_req |-> cmem_a_addr[2:0] == 0)
    else $fatal(1, "CMXM_SVA_A_ALIGN");
  assert property (cmem_b_req |-> cmem_b_addr[5:0] == 0)
    else $fatal(1, "CMXM_SVA_B_ALIGN");
  assert property (cmem_a_rvalid == (history && $past(a_fire)))
    else $fatal(1, "CMXM_SVA_A_RESPONSE");
  assert property (cmem_b_rvalid == (history && $past(b_fire)))
    else $fatal(1, "CMXM_SVA_B_RESPONSE");
  assert property (a_inflight == {1'b0, cmem_a_rvalid} && b_inflight == {1'b0, cmem_b_rvalid})
    else $fatal(1, "CMXM_SVA_INFLIGHT");
  assert property (a_credit_used + (CNT_W+1)'(cmem_a_req) <= (CNT_W+1)'(BUF_DEPTH))
    else $fatal(1, "CMXM_SVA_A_CREDIT");
  assert property (b_credit_used + (CNT_W+1)'(cmem_b_req) <= (CNT_W+1)'(BUF_DEPTH))
    else $fatal(1, "CMXM_SVA_B_CREDIT");

  // 原始 push/pop 表示意图。任务和输出 FIFO 分别以 accept_task、take_beat 计数。
  wire [1:0] next_task_count = task_count + 2'(accept_task) - 2'(task_fifo_pop);
  wire [CNT_W-1:0] next_out_count = out_count + CNT_W'(out_fifo_push) - CNT_W'(take_beat);
  wire [CNT_W-1:0] next_a_count = a_buf_cnt + CNT_W'(cmem_a_rvalid) - CNT_W'(a_buf_pop);
  wire [CNT_W-1:0] next_b_count = b_buf_cnt + CNT_W'(cmem_b_rvalid) - CNT_W'(b_buf_pop);
  assert property (task_count <= 2 && task_ready == (task_count < 2) &&
                   task_fifo_pop == (task_count != 0 && (state == IDLE || queue_last)))
    else $fatal(1, "CMXM_SVA_TASK_FIFO");
  assert property (out_count <= CNT_W'(BUF_DEPTH) && out_valid == (out_count != 0) &&
                   out_fifo_full == (out_count == CNT_W'(BUF_DEPTH)) &&
                   out_fifo_push == (state == DRAIN && !out_fifo_full))
    else $fatal(1, "CMXM_SVA_OUT_FIFO");
  assert property (a_buf_empty == (a_buf_cnt == 0) && !(a_buf_pop && a_buf_empty) &&
                   !(cmem_a_rvalid && a_buf_cnt == CNT_W'(BUF_DEPTH)))
    else $fatal(1, "CMXM_SVA_A_FIFO");
  assert property (b_buf_empty == (b_buf_cnt == 0) && !(b_buf_pop && b_buf_empty) &&
                   !(cmem_b_rvalid && b_buf_cnt == CNT_W'(BUF_DEPTH)))
    else $fatal(1, "CMXM_SVA_B_FIFO");
  assert property (task_count == (history ? $past(next_task_count) : '0))
    else $fatal(1, "CMXM_SVA_TASK_DEPTH");
  assert property (out_count == (history ? $past(next_out_count) : '0))
    else $fatal(1, "CMXM_SVA_OUT_DEPTH");
  assert property (a_buf_cnt == (history ? $past(next_a_count) : '0))
    else $fatal(1, "CMXM_SVA_A_DEPTH");
  assert property (b_buf_cnt == (history ? $past(next_b_count) : '0))
    else $fatal(1, "CMXM_SVA_B_DEPTH");

  // 满队列冻结新请求和阵列，但上一拍的响应仍可入队。切换行或模式允许输出选择变化。
  assert property (out_fifo_full |-> !(cmem_a_req || cmem_b_req || arr_pipe_en || out_fifo_push))
    else $fatal(1, "CMXM_SVA_FULL_FREEZE");
  assert property (state == COMPUTE && feed_rem != 0 && (a_buf_empty || b_buf_empty) |-> !arr_pipe_en)
    else $fatal(1, "CMXM_SVA_STARVED_FREEZE");
  assert property (arr_in_valid == (arr_pipe_en && feed_rem != 0) && a_buf_pop == arr_in_valid &&
                   (!b_buf_pop || arr_in_valid) && (!arr_in_valid || (!a_buf_empty && !b_buf_empty)))
    else $fatal(1, "CMXM_SVA_FEED");
  assert property (history && $past(state == COMPUTE && !arr_pipe_en) |-> $stable({feed_rem, feed_idx}))
    else $fatal(1, "CMXM_SVA_FEED_FREEZE");
  assert property (history && $past(!arr_pipe_en && !arr_flush) && $stable({arr_mode, arr_drain_row_sel})
                   |-> $stable({arr_tile_done, arr_result_row}))
    else $fatal(1, "CMXM_SVA_ARRAY_FREEZE");

  // 检查非法编码的恢复行为及 URG 未命中的三个条件组合，不约束环境去排除它们。
  assert property (history && $past(state == 2'd3) |-> state == IDLE)
    else $fatal(1, "CMXM_SVA_STATE_RECOVERY");
  assert property (!(state != COMPUTE && a_req_rem != 0 && !out_fifo_full &&
                     a_credit_used < (CNT_W+1)'(BUF_DEPTH)))
    else $fatal(1, "CMXM_SVA_A_REQ_0111");
  assert property (!(state != COMPUTE && b_req_rem != 0 && !out_fifo_full &&
                     b_credit_used < (CNT_W+1)'(BUF_DEPTH)))
    else $fatal(1, "CMXM_SVA_B_REQ_0111");
  assert property (!(state == COMPUTE && !arr_tile_done && out_fifo_full &&
                     (feed_rem == 0 || (!a_buf_empty && !b_buf_empty))))
    else $fatal(1, "CMXM_SVA_PIPE_1101");
endmodule

bind cmxm_top cmxm_protocol_sva #(.BUF_DEPTH(BUF_DEPTH)) u_protocol_sva (
  .task_count (task_fifo_cnt_unused),
  .out_count  (out_fifo_cnt_unused),
  .state      (u_ctrl.state),
  .a_inflight (u_ctrl.a_inflight_cnt),
  .b_inflight (u_ctrl.b_inflight_cnt),
  .a_req_rem  (u_ctrl.a_req_rem),
  .b_req_rem  (u_ctrl.b_req_rem),
  .feed_rem   (u_ctrl.feed_rem),
  .feed_idx   (u_ctrl.feed_idx),
  .*
);
