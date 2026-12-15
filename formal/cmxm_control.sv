// 单时钟控制路径的安全性质。信号均从真实顶层和子模块读取。
module cmxm_control
  import cmxm_pkg::*;
(
  input  logic         clk,
  input  logic         rst_n,
  input  logic         task_valid,
  input  logic [127:0] task_desc,
  input  logic         cmem_a_gnt,
  input  logic         cmem_b_gnt,
  input  logic [63:0]  cmem_a_rdata,
  input  logic [511:0] cmem_b_rdata,
  input  logic         out_ready,
  output logic         task_ready,
  output logic         cmem_a_req,
  output logic         cmem_b_req,
  output logic         out_valid,
  output logic         out_last,
  output logic         task_done,
  output wire          compute,
  output wire          arr_in_valid,
  output wire          arr_pipe_en,
  output wire          out_fifo_full,
  output wire [15:0]   feed,
  output logic [2:0]   progress,
  output wire          witness
);
  logic busy, cmem_a_rvalid, cmem_b_rvalid;
  logic [3:0] task_done_id, out_task_id;
  logic [ADDR_W-1:0] cmem_a_addr, cmem_b_addr;

  cmxm_top dut (
    .clk, .rst_n, .busy, .task_valid, .task_desc, .task_ready,
    .cmem_a_req, .cmem_a_gnt, .cmem_a_addr, .cmem_a_rvalid, .cmem_a_rdata,
    .cmem_b_req, .cmem_b_gnt, .cmem_b_addr, .cmem_b_rvalid, .cmem_b_rdata,
    .out_valid, .out_ready, .out_last, .task_done,
    .task_done_id, .out_data(), .out_lane_mask(), .out_task_id
  );

  // 环境只约束首次采样时复位、被接收描述符的尺寸与对齐。
  // 不限制请求间距、地址高位、数据、授权、下游就绪或后续复位。
  function automatic logic legal(input task_desc_t desc);
    return desc.k_dim != 0 && desc.n_dim != 0 && (desc.mode == MODE_GEMV || desc.m_dim != 0)
        && desc.a_base_addr[2:0] == 0 && desc.b_base_addr[5:0] == 0;
  endfunction

  logic started = 1'b0;
  always_ff @(posedge clk) started <= 1'b1;
  always_comb begin
    if (!started) assume (!rst_n);
    if (rst_n && task_valid && task_ready) assume (legal(task_desc_t'(task_desc)));
  end

  // CMEM 固定在握手后的下一拍返回。复位丢弃所有未返回的读。
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      cmem_a_rvalid <= 1'b0;
      cmem_b_rvalid <= 1'b0;
    end else begin
      cmem_a_rvalid <= cmem_a_req && cmem_a_gnt;
      cmem_b_rvalid <= cmem_b_req && cmem_b_gnt;
    end
  end

  assign compute = dut.u_ctrl.state == 2'd1;
  assign arr_in_valid = dut.arr_in_valid;
  assign arr_pipe_en = dut.arr_pipe_en;
  assign out_fifo_full = dut.out_fifo_full;
  assign feed = dut.u_ctrl.feed_rem;
  wire [15:0] m = dut.u_ctrl.m_rem;
  wire [15:0] n = dut.u_ctrl.n_rem;
  wire [15:0] k = dut.u_ctrl.cur_desc.k_dim;
  wire [15:0] n_total = dut.u_ctrl.cur_desc.n_dim;
  wire [15:0] groups = 16'((17'(k) + 17'd7) >> 3);
  wire [15:0] steps = dut.arr_mode ? groups : k;
  wire [2:0] row = dut.u_ctrl.drain_row;
  wire [3:0] rows = m >= 8 ? 4'd8 : m[3:0];
  wire last_row = {1'b0, row} + 4'd1 == rows;
  wire task_desc_t queued = dut.u_ctrl.task_fifo_dout;
  wire [1:0] task_count = dut.u_task_fifo.count;
  wire [2:0] out_count = dut.u_out_fifo.count;
  wire idle = dut.u_ctrl.state == 2'd0;
  wire drain = dut.u_ctrl.state == 2'd2;
  wire [15:0] index = dut.u_ctrl.feed_idx;
  wire [15:0] a_rem = dut.u_ctrl.a_req_rem;
  wire [15:0] b_rem = dut.u_ctrl.b_req_rem;
  wire [3:0] a_used = dut.u_ctrl.a_used_slots;
  wire [3:0] b_used = dut.u_ctrl.b_used_slots;

  // 末行经过 7 级错拍和 8 个 PE，GEMV 经过两级加法及完成寄存器。
  wire [16:0] valid_path, clear_path;
  wire [17:0] last_path;
  for (genvar s = 0; s < 7; s++) begin : row_skew
    assign valid_path[s] = dut.u_array.gen_row_skew[7].gen_row_n.vld_sr[s];
    assign clear_path[s] = dut.u_array.gen_row_skew[7].gen_row_n.clr_sr[s];
    assign last_path[s]  = dut.u_array.gen_row_skew[7].gen_row_n.lst_sr[s];
  end
  for (genvar j = 0; j < 8; j++) begin : pe_row
    assign valid_path[7+j] = dut.u_array.pe_vld_out[7][j];
    assign clear_path[7+j] = dut.u_array.pe_clr_out[7][j];
    assign last_path[7+j]  = dut.u_array.pe_lst_out[7][j];
  end
  assign valid_path[16:15] = {dut.u_array.s2_valid, dut.u_array.s1_valid};
  assign clear_path[16:15] = {dut.u_array.s2_clear, dut.u_array.s1_clear};
  assign last_path[17:15]  = {dut.u_array.gemv_done_q, dut.u_array.s2_last, dut.u_array.s1_last};

  // 未喂完的 GEMM 块数含队首块已消费的行，末拍弹出整个尾块。
  // 17 位运算覆盖 K=65535，避免余量相加后 16 位回绕。
  wire [16:0] gemm_blocks = (17'(feed) + 17'(index[2:0]) + 17'd7) >> 3;
  wire [16:0] b_needed = (feed == 0) ? 17'd0 : (dut.arr_mode ? 17'(feed) : gemm_blocks);

  always_comb if (!rst_n) begin
    assert (idle && !busy && !task_done && !out_valid && !cmem_a_req && !cmem_b_req);
  end else begin
    // 状态编码及 URG 未命中的三个表达式组合，位序与控制器条件从左至右一致。
    assert (idle || compute || drain);
    assert ({compute, a_rem != 0, !dut.u_ctrl.down_stall, a_used < 4} != 4'b0111);
    assert ({compute, b_rem != 0, !dut.u_ctrl.down_stall, b_used < 4} != 4'b0111);
    assert ({compute, !dut.arr_tile_done, !dut.u_ctrl.down_stall,
             (feed == 0 || dut.u_ctrl.feed_avail)} != 4'b1101);

    // 任务和结果队列只在握手时传输。队内次序由 FIFO 的独立性质覆盖。
    assert (task_count <= 2 && task_ready == (task_count < 2));
    assert (out_count <= 4 && out_valid == (out_count != 0) && out_fifo_full == (out_count == 4));
    assert (dut.u_task_fifo.push_en == (task_valid && task_ready));
    assert (dut.u_task_fifo.pop_en == dut.task_fifo_pop);
    assert (dut.task_fifo_pop == (task_count != 0 && (idle || (dut.out_fifo_push && dut.ctrl_out_last))));
    assert (dut.u_out_fifo.pop_en == (out_valid && out_ready));
    assert (dut.u_out_fifo.push_en == dut.out_fifo_push);
    assert (dut.out_fifo_push == (drain && !out_fifo_full));
    assert (dut.u_task_fifo.din == task_desc && queued == dut.u_task_fifo.dout);
    assert (dut.u_out_fifo.din[dut.OUT_DW-1 -: 5] == {dut.ctrl_out_task_id, dut.ctrl_out_last});
    assert (dut.u_out_fifo.dout[dut.OUT_DW-1 -: 5] == {out_task_id, out_last});

    // 16 位 K 最多分为 8192 块。空队列不要求存储槽仍含合法描述符。
    assert (dut.u_ctrl.new_k_groups <= 16'd8192);
    assert (dut.u_ctrl.cur_k_groups <= 16'd8192);
    assert (b_rem <= 16'd8192);
    if (!dut.task_fifo_empty) begin
      assert (legal(queued));
      assert (17'(dut.u_ctrl.new_k_groups) == ((17'(queued.k_dim) + 17'd7) >> 3));
    end
    if (dut.task_fifo_full) begin
      assert (legal(task_desc_t'(dut.u_task_fifo.mem[0])));
      assert (legal(task_desc_t'(dut.u_task_fifo.mem[1])));
    end
    if (!idle) begin
      assert (k != 0 && n_total != 0 && dut.u_ctrl.cur_k_groups == groups);
      assert (17'(feed) + 17'(index) == 17'(steps));
      assert (m != 0 && n != 0);
      if (dut.arr_mode) assert (m == 1);
    end
    assert (dut.u_ctrl.a_mtile_base[2:0] == 0 && dut.u_ctrl.b_ntile_base[5:0] == 0);
    assert (dut.u_ctrl.cur_desc.b_base_addr[5:0] == 0);
    assert (cmem_a_addr[2:0] == 0 && cmem_b_addr[5:0] == 0);

    // 每条读请求占一个位置，返回时信用从在途转为队内。
    assert (dut.u_ctrl.a_inflight_cnt == {1'b0, cmem_a_rvalid});
    assert (dut.u_ctrl.b_inflight_cnt == {1'b0, cmem_b_rvalid});
    assert (a_used == 4'(dut.a_buf_cnt) + 4'(cmem_a_rvalid) && a_used <= 4);
    assert (b_used == 4'(dut.b_buf_cnt) + 4'(cmem_b_rvalid) && b_used <= 4);
    assert (!(cmem_a_rvalid && dut.u_a_buf.full) && !(dut.a_buf_pop && dut.a_buf_empty));
    assert (!(cmem_b_rvalid && dut.u_b_buf.full) && !(dut.b_buf_pop && dut.b_buf_empty));

    assert (17'(a_rem) + 17'(a_used) == 17'(feed));
    assert (17'(b_rem) + 17'(b_used) == b_needed);
    if (!compute) assert (feed == 0 && a_rem == 0 && b_rem == 0);
    if (|last_path) assert (feed == 0 && !idle);
    if (dut.arr_tile_done) assert (feed == 0);
    if (compute && out_fifo_full)
      assert (feed != 0 && index == 0 && a_used == 0 && b_used == 0);
    if (out_fifo_full) assert (!cmem_a_req && !cmem_b_req && !arr_pipe_en);
    if (feed != 0 && (dut.a_buf_empty || dut.b_buf_empty)) assert (!arr_pipe_en);
    if (!arr_pipe_en) assert (!arr_in_valid && !dut.a_buf_pop && !dut.b_buf_pop);
    assert (arr_in_valid == (compute && feed != 0 && !out_fifo_full
                             && !dut.a_buf_empty && !dut.b_buf_empty));
    assert (dut.arr_in_last == (arr_in_valid && feed == 1));
    assert (dut.arr_gemv_k_mask[0]);

    // 仍需喂数且队内和在途均空时须请求。两口有数据且无反压时须消费。
    if (compute && feed != 0 && !out_fifo_full) begin
      if (a_used == 0) assert (cmem_a_req);
      if (b_used == 0) assert (cmem_b_req);
    end

    // 输入耗尽后，所选路径上必有有效末拍，未到末端时每拍推进。
    assert ((last_path[16:0] & ~valid_path) == 0);
    if (compute && feed == 0) begin
      assert (dut.arr_mode ? (|last_path[17:15]) : (|last_path[14:0]));
      assert (dut.arr_tile_done == (dut.arr_mode ? last_path[17] : last_path[14]));
      if (!dut.arr_tile_done) assert (arr_pipe_en);
    end
    if (drain) begin
      assert ({1'b0, row} < rows);
      assert (dut.ctrl_out_last == (last_row && m <= 8 && n <= 8));
    end
  end

  // 只比较连续两个非复位采样沿，复位取消原任务和所有在途请求。
  always_ff @(posedge clk) if (rst_n && $past(rst_n)) begin
    if ($past(cmem_a_req && !cmem_a_gnt)) assert (cmem_a_req && cmem_a_addr == $past(cmem_a_addr));
    if ($past(cmem_b_req && !cmem_b_gnt)) assert (cmem_b_req && cmem_b_addr == $past(cmem_b_addr));
    if ($past(!arr_pipe_en && !dut.arr_flush)) begin
      assert (valid_path == $past(valid_path));
      assert (clear_path == $past(clear_path));
      assert (last_path == $past(last_path));
    end

    // 前一任务最后一行入队时可同步装入下一任务。每个新 Tile 重装完整 K。
    if ($past(dut.task_fifo_pop)) begin
      assert (compute && k == $past(queued.k_dim) && n_total == $past(queued.n_dim));
      assert (m == ($past(queued.mode) ? 16'd1 : $past(queued.m_dim)) && n == n_total);
      assert ({dut.arr_mode, dut.ctrl_out_task_id} == $past({queued.mode, queued.task_id}));
    end else begin
      assert ({k, n_total, dut.arr_mode, dut.ctrl_out_task_id}
           == $past({k, n_total, dut.arr_mode, dut.ctrl_out_task_id}));
      if ($past(idle)) assert (idle);
    end
    if (compute && !$past(compute)) begin
      assert (index == 0 && feed == steps && a_rem == steps && b_rem == groups);
    end

    if ($past(compute)) begin
      assert ({m, n} == $past({m, n}));
      assert ($past(dut.arr_tile_done) ? (drain && row == 0) : compute);
      if ($past(arr_in_valid)) begin
        assert (feed == $past(feed) - 16'd1 && index == $past(index) + 16'd1);
      end else begin
        assert ({feed, index} == $past({feed, index}));
        if ($past(a_used != 0)) assert (!dut.a_buf_empty);
        if ($past(b_used != 0)) assert (!dut.b_buf_empty);
      end
      if ($past(feed == 0 && !dut.arr_tile_done)) begin
        if ($past(dut.arr_mode)) begin
          assert (last_path[17:15] == {$past(last_path[16:15]), 1'b0});
        end else begin
          assert (last_path[14:0] == {$past(last_path[13:0]), 1'b0});
        end
      end
    end

    // 排空按行推进。换 Tile 时 M 下降，或 M 不变且 N 下降。
    if ($past(drain)) begin
      if ($past(out_fifo_full)) begin
        assert (drain && {m, n, row} == $past({m, n, row}));
      end else if (!$past(last_row)) begin
        assert (drain && {m, n} == $past({m, n}) && row == $past(row) + 3'd1);
      end else if (!$past(dut.ctrl_out_last)) begin
        assert (compute && {m, n} < $past({m, n}));
        if ($past(n) > 8) begin
          assert (m == $past(m) && n == $past(n) - 16'd8);
        end else begin
          assert (m == $past(m) - 16'd8 && n == n_total);
        end
      end else if (!$past(dut.task_fifo_pop)) begin
        assert (idle);
      end
    end
    if ($past(out_fifo_full && out_ready)) assert (!out_fifo_full);
    if ($past(out_valid && !out_ready))
      assert (out_valid && {out_last, out_task_id} == $past({out_last, out_task_id}));
    assert (task_done == $past(out_valid && out_ready && out_last));
    if (task_done) assert (task_done_id == $past(out_task_id));
  end

  // 只筛选见证轨迹，以下信号不驱动 DUT，也不参与 assume。
  // GEMV，M=1, N=5, K=9，ID=1，A/B 基址 0/64。7 表示轨迹不符合筛选条件。
  localparam logic [127:0] EXAMPLE = {17'd2, 17'd2, 19'd64, 19'd0, 16'd9, 16'd5, 16'd1,
                                     3'd0, MODE_GEMV, 4'd1};
  initial progress = 0;
  always_ff @(posedge clk) begin
    if (task_valid) begin
      progress <= (progress == 0 && rst_n && task_ready && !busy && task_desc == EXAMPLE) ? 1 : 7;
    end else if (task_done || (!rst_n && progress != 0)) begin
      progress <= 7;
    end else if (progress == 1 && compute && ((cmem_a_req && !cmem_a_gnt) || (cmem_b_req && !cmem_b_gnt))) begin
      progress <= 2;
    end else if (progress == 2 && arr_in_valid) begin
      progress <= 3;
    end else if (progress == 3 && out_valid && out_last && !out_ready) begin
      progress <= 4;
    end
  end
  assign witness = rst_n && !task_valid && progress == 4 && task_done;
endmodule
