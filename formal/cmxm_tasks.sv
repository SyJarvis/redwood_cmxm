// 只证明任务数量、ID 顺序及输出控制时序。数据与每个任务的计算结果由仿真核对。
module cmxm_tasks
  import cmxm_pkg::*;
(
  input  logic         clk, rst_n, task_valid, cmem_a_gnt, cmem_b_gnt, out_ready,
  input  logic [127:0] task_desc,
  input  logic [63:0]  cmem_a_rdata,
  input  logic [511:0] cmem_b_rdata,
  output logic         task_ready, cmem_a_req, cmem_b_req, busy, task_done, out_valid, out_last,
  output logic [3:0]   task_done_id, out_task_id,
  output logic [7:0]   out_lane_mask,
  output wire          witness
);
  logic cmem_a_rvalid, cmem_b_rvalid;
  cmxm_top dut (
    .clk, .rst_n, .busy, .task_valid, .task_desc, .task_ready, .task_done, .task_done_id,
    .cmem_a_req, .cmem_a_gnt, .cmem_a_addr(), .cmem_a_rvalid, .cmem_a_rdata,
    .cmem_b_req, .cmem_b_gnt, .cmem_b_addr(), .cmem_b_rvalid, .cmem_b_rdata,
    .out_valid, .out_ready, .out_last, .out_lane_mask, .out_task_id, .out_data()
  );

  // 只假定首拍复位。读握手后一拍返回，任意后续复位均取消在途读和任务。
  logic started = 1'b0;
  always_ff @(posedge clk) started <= 1'b1;
  always_comb if (!started) assume (!rst_n);
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      cmem_a_rvalid <= 1'b0;
      cmem_b_rvalid <= 1'b0;
    end else begin
      cmem_a_rvalid <= cmem_a_req && cmem_a_gnt;
      cmem_b_rvalid <= cmem_b_req && cmem_b_gnt;
    end
  end

  // 参考队列只看外部握手，队首在低位。末拍交付即出队，同拍新任务排在剩余任务之后。
  localparam int TASK_DEPTH = 2, OUT_DEPTH = 4, CAP = TASK_DEPTH + 1 + OUT_DEPTH;
  typedef logic [CAP-1:0][3:0] id_queue_t;
  wire accept = task_valid && task_ready;
  wire retire = out_valid && out_ready && out_last;
  logic [3:0] pending;
  wire [3:0] retained = pending - {3'b0, retire};
  id_queue_t expected, next_ids;
  logic expected_done, stalled;
  logic [12:0] previous;
  wire [12:0] metadata = {out_task_id, out_last, out_lane_mask};

  always_comb begin
    next_ids = retire ? expected >> 4 : expected;
    if (accept) next_ids[retained[2:0]] = task_desc[3:0];
  end
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      pending       <= '0;
      expected      <= '0;
      expected_done <= 1'b0;
      stalled       <= 1'b0;
      previous      <= '0;
    end else begin
      pending       <= retained + {3'b0, accept};
      expected      <= next_ids;
      expected_done <= retire;
      stalled       <= out_valid && !out_ready;
      previous      <= metadata;
    end
  end

  // 从最新任务向最旧任务重建内部顺序。任务 FIFO 和活动描述符各占一项。
  // 逆扫输出 FIFO 时，每个末拍再计一项，非末拍必须归属已遇到的末拍或活动任务。
  localparam int LAST_BIT = ARRAY_N * DW_ACC + ARRAY_N;
  wire [1:0] task_count = dut.u_task_fifo.count;
  wire [2:0] out_count = dut.u_out_fifo.count;
  wire active = dut.u_ctrl.state != 2'd0;
  id_queue_t physical;
  logic [3:0] owners;
  always_comb begin
    physical = '0;
    for (int i = TASK_DEPTH-1; i >= 0; i--) begin
      if (i < task_count)
        physical = {physical[CAP-2:0], dut.u_task_fifo.mem[dut.u_task_fifo.rd_ptr[0] ^ i[0]][3:0]};
    end
    if (active) physical = {physical[CAP-2:0], dut.u_ctrl.cur_desc.task_id};
    owners = {3'b0, active};
    for (int i = OUT_DEPTH-1; i >= 0; i--) begin
      logic [4:0] tag;
      tag = dut.u_out_fifo.mem[dut.u_out_fifo.rd_ptr[1:0] + i[1:0]][LAST_BIT +: 5];
      if (i < out_count) begin
        if (tag[0]) begin
          physical = {physical[CAP-2:0], tag[4:1]};
          owners = owners + 1'b1;
        end
        if (rst_n) assert (owners != 0 && tag[4:1] == physical[0]);
      end
    end
  end

  always_comb if (!rst_n) begin
    assert (!busy && !task_done && !out_valid);
  end else begin
    assert (task_count <= TASK_DEPTH && out_count <= OUT_DEPTH && dut.u_ctrl.state != 2'd3);
    assert (task_ready == (task_count < TASK_DEPTH) && out_valid == (out_count != 0));
    assert (pending == {2'b0, task_count} + owners && pending <= CAP);
    assert (expected == physical);
    assert (busy == (pending != 0));
    if (accept) assert (retained < CAP);
    // 根据当前剩余列数独立检查入队掩码，并核对输出元数据来自队首。
    if (dut.out_fifo_push) begin
      for (int j = 0; j < ARRAY_N; j++)
        assert (dut.u_out_fifo.din[ARRAY_N*DW_ACC+j] == (j < dut.u_ctrl.n_rem));
    end
    if (out_valid) begin
      assert (pending != 0 && out_task_id == expected[0]);
      assert (metadata == dut.u_out_fifo.dout[ARRAY_N*DW_ACC +: 13]);
    end
    assert (task_done == expected_done);
    if (task_done) assert (task_done_id == previous[12:9]);
    if (stalled) assert (out_valid && metadata == previous);
  end

  // 仅筛选可达性见证，不约束证明。连续两次末拍握手，ID 不同。
  // 轨迹中只提交可立即接收的 1×1×1 GEMV，步长均为 1，A 位于 0，B 位于 64。
  localparam logic [127:4] SMALL_TASK = {
    17'd1, 17'd1, 19'd64, 19'd0, 16'd1, 16'd1, 16'd1, 3'b0, MODE_GEMV
  };
  wire legal_step = (!started || rst_n) &&
                    (!task_valid || (rst_n && task_ready && task_desc[127:4] == SMALL_TASK));
  logic legal_trace = 1'b1;
  always_ff @(posedge clk) legal_trace <= legal_trace && legal_step;
  assign witness = legal_trace && legal_step && task_done && retire && task_done_id != out_task_id;
endmodule
