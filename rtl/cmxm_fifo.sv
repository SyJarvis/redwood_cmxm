module cmxm_fifo #(
  parameter int DW    = 64,
  parameter int DEPTH = 4, // 必须为 2 的幂且 >= 2
  parameter int CNT_W = $clog2(DEPTH) + 1
) (
  input  logic             clk,
  input  logic             rst_n,

  input  logic             push,
  input  logic [DW-1:0]    din,
  output logic             full,

  input  logic             pop,
  output logic [DW-1:0]    dout,
  output logic             empty,

  output logic [CNT_W-1:0] count
);

  localparam int ADDR_W = $clog2(DEPTH);

  logic [DW-1:0]    mem [DEPTH];
  logic [CNT_W-1:0] wr_ptr;
  logic [CNT_W-1:0] rd_ptr;

  logic push_en;
  logic pop_en;

  assign empty   = (wr_ptr == rd_ptr);
  assign full    = (wr_ptr[CNT_W-1] != rd_ptr[CNT_W-1])
                && (wr_ptr[ADDR_W-1:0] == rd_ptr[ADDR_W-1:0]);
  assign count   = wr_ptr - rd_ptr;
  assign dout    = mem[rd_ptr[ADDR_W-1:0]];

  assign push_en = push && !full;
  assign pop_en  = pop  && !empty;

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      wr_ptr <= '0;
      rd_ptr <= '0;
      for (int i = 0; i < DEPTH; i++) begin
        mem[i] <= '0;
      end
    end else begin
      if (push_en) begin
        mem[wr_ptr[ADDR_W-1:0]] <= din;
        wr_ptr                  <= wr_ptr + CNT_W'(1);
      end
      if (pop_en) begin
        rd_ptr <= rd_ptr + CNT_W'(1);
      end
    end
  end

endmodule
