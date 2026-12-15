// 按出队顺序维护参考队列，读写使能和占用量独立于 DUT 的指针。
module cmxm_fifos #(
  parameter int DW = 269,
  parameter int DEPTH = 4
) (
  input logic clk, rst_n, push, pop,
  input logic [DW-1:0] din,
  output logic witness
);
  localparam int AW = $clog2(DEPTH);
  localparam int CW = AW + 1;
  logic full, empty;
  logic [AW:0] count, used;
  logic [DW-1:0] dout, queue[DEPTH], held_data;
  logic blocked, refused, exchanged, wrapped;

  cmxm_fifo #(.DW(DW), .DEPTH(DEPTH)) dut (
    .clk, .rst_n, .push, .pop, .din, .dout, .full, .empty, .count
  );

  // 仅第一拍要求复位，其后复位、读写请求和数据均任意。
  logic started;
  initial started = 1'b0;
  always @(posedge clk) started <= 1'b1;
  always_comb if (!started) assume (!rst_n);

  wire write_en = push && (used < CW'(DEPTH));
  wire read_en = pop && (used != 0);
  wire [AW:0] retained = used - CW'(read_en);

  // 只比较有效槽。先出队，再把同拍接受的写入追加到队尾。
  always_ff @(posedge clk) begin
    if (read_en)
      for (int i = 0; i < DEPTH-1; i++) queue[i] <= queue[i+1];
    if (write_en) queue[retained[AW-1:0]] <= din;
    held_data <= dout;
  end

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      used <= '0;
      blocked <= 0;
      refused <= 0;
      exchanged <= 0;
      wrapped <= 0;
    end else begin
      used <= retained + CW'(write_en);
      blocked <= !empty && !pop;
      if (full && push && !pop) refused <= 1;
      if (refused && write_en && read_en) exchanged <= 1;
      if (refused && read_en && (&dut.rd_ptr[AW-1:0])) wrapped <= 1;
    end
  end

  always_comb begin
    if (!rst_n) begin
      assert (empty && !full && count == 0);
    end else begin
      assert (count == used && count <= CW'(DEPTH));
      assert (empty == (used == 0) && full == (used == CW'(DEPTH)));
      assert (dut.push_en == write_en && dut.pop_en == read_en);
      if (blocked) assert (!empty && dout == held_data);
      if (!empty) assert (dout == queue[0]);
      // 逐槽对比环形存储与参考队列，保证顺序属性可归纳。
      for (int i = 0; i < DEPTH; i++)
        if (i < used) assert (dut.mem[dut.rd_ptr[AW-1:0] + i[AW-1:0]] == queue[i]);
    end
  end

  // 同一复位区间内经历满拒写、同拍进出和读地址回绕，再排空并拒读。
  assign witness = rst_n && exchanged && wrapped && empty && pop && !push;
endmodule
