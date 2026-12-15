// 零延时 RTL / 门级共用。+CASE=gemm|gemv|idle，+DUMP 只采集复位后的完整工作窗口。
module cmxm_power_tb #(parameter int PERIOD_PS = 4000);
  timeunit 1ps;
  timeprecision 1ps;

  localparam int HALF = PERIOD_PS / 2;
  localparam int K = 128, GROUPS = K / 8;
  localparam int B_BASE = 'h40000;
  logic clk, rst_n, busy, task_valid, task_ready, task_done;
  logic [127:0] task_desc;
  logic [3:0] task_done_id, out_task_id;
  logic cmem_a_req, cmem_b_req, cmem_a_rvalid, cmem_b_rvalid;
  logic [18:0] cmem_a_addr, cmem_b_addr;
  logic [63:0] cmem_a_rdata;
  logic [511:0] cmem_b_rdata;
  logic out_valid, out_last;
  logic [7:0] out_lane_mask;
  logic [255:0] out_data;
  cmxm_top dut (.cmem_a_gnt(1'b1), .cmem_b_gnt(1'b1), .out_ready(1'b1), .*);

  // A、B 分区连续存放。4 条 GEMM 和 32 条 GEMV 各执行 32768 次有效 MAC。
  logic [63:0] a_mem [512];
  logic [511:0] b_mem [512];
  bit gemv;
  int rows, a_words;

  function automatic logic [127:0] descriptor(input int index);
    return {17'(GROUPS), 17'(K), 19'(B_BASE + index * GROUPS * 64), 19'(index * a_words * 8),
            16'(K), 16'd8, 16'(rows), 3'd0, gemv, 4'(index + 1)};
  endfunction

  // 按逻辑坐标计算有符号点积，与 DUT 的排空和流水线实现无关。
  function automatic int dot(input int index, row, col);
    logic signed [7:0] a, b;
    int sum;
    sum = 0;
    for (int k = 0; k < K; k++) begin
      a = gemv ? a_mem[index*GROUPS + k/8][8*(k%8) +: 8] : a_mem[index*K + k][8*row +: 8];
      b = b_mem[index*GROUPS + k/8][8*(8*(k%8)+col) +: 8];
      sum += a * b;
    end
    return sum;
  endfunction

  initial begin
    string scenario;
    int unsigned seed;
    int jobs, cycles, spacing, first_out;
    int sent, retired, completed, row, beats;
    int a_reads, b_reads, a_returns, b_returns;
    logic req_a, req_b;
    logic [8:0] word_a, word_b;
    time start_ps;

    if (PERIOD_PS < 2 || PERIOD_PS % 2 != 0) $fatal(1, "CMXM_POWER_FAIL PERIOD_PS=%0d", PERIOD_PS);
    if (!$value$plusargs("CASE=%s", scenario)) scenario = "gemm";
    case (scenario)
      "gemm": jobs = 4;
      "gemv": jobs = 32;
      "idle": jobs = 0;
      default: $fatal(1, "CMXM_POWER_FAIL unknown CASE=%s", scenario);
    endcase
    gemv = scenario == "gemv";
    rows = gemv ? 1 : 8;
    a_words = gemv ? GROUPS : K;
    // 无反压单 Tile 的相邻任务间隔与首个输出握手拍，首个任务握手记为第 0 拍。
    spacing = gemv ? GROUPS + 6 : K + 17 + rows;
    first_out = 2 + spacing - (rows - 1);
    cycles = jobs == 0 ? 512 : 4 + jobs * spacing;
    seed = 32'hc0de_2301;
    for (int w = 0; w < 512; w++) begin
      for (int i = 0; i < 72; i++) begin
        logic [7:0] value;
        seed ^= seed << 13;
        seed ^= seed >> 17;
        seed ^= seed << 5;
        value = seed[7:0] == 0 ? 8'd1 : seed[7:0];
        if (i < 8) a_mem[w][8*i +: 8] = value;
        else b_mem[w][8*(i-8) +: 8] = value;
      end
    end

    clk = 0;
    rst_n = 0;
    task_valid = 0;
    task_desc = '0;
    cmem_a_rvalid = 0;
    cmem_b_rvalid = 0;
    cmem_a_rdata = '0;
    cmem_b_rdata = '0;
    sent = 0; retired = 0; completed = 0; row = 0; beats = 0;
    a_reads = 0; b_reads = 0; a_returns = 0; b_returns = 0;
    repeat (4) begin #HALF clk = 1; #HALF clk = 0; end
    rst_n = 1;
    #HALF clk = 1;
    #HALF clk = 0;

    start_ps = $time;
    if ($test$plusargs("DUMP")) begin
      $dumpfile("activity.vcd");
      $dumpvars(0, cmxm_power_tb.dut);
    end
    for (int cycle = 0; cycle < cycles; cycle++) begin
      task_valid = sent < jobs;
      if (task_valid) task_desc = descriptor(sent);

      // 下降沿驱动，上升沿前采样，避免与门级触发器更新竞争。
      #HALF;
      if ($isunknown({busy, task_ready, out_valid, task_done, cmem_a_req, cmem_b_req}) ||
          busy !== (sent != retired) || (!busy && !task_ready))
        $fatal(1, "CMXM_POWER_FAIL control cycle=%0d", cycle);
      if (task_done !== (completed < retired) || (task_done && task_done_id !== 4'(completed + 1)))
        $fatal(1, "CMXM_POWER_FAIL done cycle=%0d id=%0d", cycle, task_done_id);
      if (task_done) completed++;
      if (out_valid !== (retired < jobs && cycle == first_out + retired * spacing + row))
        $fatal(1, "CMXM_POWER_FAIL output timing cycle=%0d", cycle);
      if (out_valid) begin
        if (retired >= sent || {out_task_id, out_last, out_lane_mask} !== {4'(retired+1), row == rows-1, 8'hff})
          $fatal(1, "CMXM_POWER_FAIL output tag cycle=%0d row=%0d", cycle, row);
        for (int j = 0; j < 8; j++) begin
          int expected;
          expected = dot(retired, row, j);
          if (out_data[j*32 +: 32] !== expected)
            $fatal(1, "CMXM_POWER_FAIL data cycle=%0d row=%0d col=%0d got=%h exp=%h",
                   cycle, row, j, out_data[j*32 +: 32], expected);
        end
        beats++;
        row++;
        if (out_last) begin retired++; row = 0; end
      end

      // 每个请求下一拍返回。无效周期保持读数据，避免额外总线翻转。
      if (cmem_a_rvalid !== (a_returns < a_reads) || cmem_b_rvalid !== (b_returns < b_reads))
        $fatal(1, "CMXM_POWER_FAIL response cycle=%0d", cycle);
      if (cmem_a_rvalid) a_returns++;
      if (cmem_b_rvalid) b_returns++;
      req_a = cmem_a_req;
      req_b = cmem_b_req;
      word_a = cmem_a_addr[11:3];
      word_b = cmem_b_addr[14:6];
      if (req_a) begin
        if (a_reads >= sent*a_words || cmem_a_addr !== 19'(a_reads*8))
          $fatal(1, "CMXM_POWER_FAIL A address cycle=%0d addr=%h", cycle, cmem_a_addr);
        a_reads++;
      end
      if (req_b) begin
        if (b_reads >= sent*GROUPS || cmem_b_addr !== 19'(B_BASE + b_reads*64))
          $fatal(1, "CMXM_POWER_FAIL B address cycle=%0d addr=%h", cycle, cmem_b_addr);
        b_reads++;
      end
      if (task_valid && task_ready) sent++;
      clk = 1;
      #HALF clk = 0;
      cmem_a_rvalid = req_a;
      cmem_b_rvalid = req_b;
      if (req_a) cmem_a_rdata = a_mem[word_a];
      if (req_b) cmem_b_rdata = b_mem[word_b];
    end
    if (sent != jobs || retired != jobs || completed != jobs || beats != jobs*rows ||
        a_reads != jobs*a_words || b_reads != jobs*GROUPS || a_returns != a_reads || b_returns != b_reads)
      $fatal(1, "CMXM_POWER_FAIL totals sent=%0d retired=%0d done=%0d beats=%0d", sent, retired, completed, beats);
    $display("CMXM_POWER_PASS case=%s period_ps=%0d start_ps=%0d end_ps=%0d cycles=%0d tasks=%0d beats=%0d a_reads=%0d b_reads=%0d macs=%0d",
             scenario, PERIOD_PS, start_ps, $time, cycles, completed, beats, a_reads, b_reads, beats*8*K);
    $finish;
  end
endmodule
