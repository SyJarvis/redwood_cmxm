module cmxm_pe
  import cmxm_pkg::*;
(
  input  logic                     clk,
  input  logic                     rst_n,
  input  logic                     pipe_en,    // 全局流水线使能（0 时完全冻结）
  input  logic                     flush,      // Tile/模式切换同步清理控制标志
  input  logic                     mode,       // 0=GEMM, 1=GEMV

  // GEMM 脉动输入（来自左侧与上方邻居）
  input  logic signed [DW_IN-1:0]  a_sys_in,
  input  logic signed [DW_IN-1:0]  b_sys_in,
  input  logic                     valid_in,
  input  logic                     clear_in,   // k==0 首拍覆盖累加器
  input  logic                     last_in,    // k==K-1 末拍标志

  // GEMV 直通输入（已做越界零屏蔽）
  input  logic signed [DW_IN-1:0]  a_bcast_in,
  input  logic signed [DW_IN-1:0]  b_direct_in,

  // GEMM 脉动输出（传往右侧与下方邻居）
  output logic signed [DW_IN-1:0]  a_sys_out,
  output logic signed [DW_IN-1:0]  b_sys_out,
  output logic                     valid_out,
  output logic                     clear_out,
  output logic                     last_out,

  // 结果输出
  output logic signed [DW_ACC-1:0]  acc_out,   // GEMM 本地 32-bit 累加器
  output logic signed [DW_PROD-1:0] prod_out   // GEMV 16-bit 乘积送列加法树
);

  logic signed [DW_IN-1:0]   mul_a;
  logic signed [DW_IN-1:0]   mul_b;
  logic signed [DW_PROD-1:0] mul_a_ext;
  logic signed [DW_PROD-1:0] mul_b_ext;
  logic signed [DW_PROD-1:0] prod_comb;
  logic signed [DW_ACC-1:0]  prod_ext;

  // 双模式复用单个 8x8 有符号乘法器（显式符号扩展消除 Verilator WIDTHEXPAND 告警）
  assign mul_a     = (mode == MODE_GEMV) ? a_bcast_in  : a_sys_in;
  assign mul_b     = (mode == MODE_GEMV) ? b_direct_in : b_sys_in;
  assign mul_a_ext = {{DW_IN{mul_a[DW_IN-1]}}, mul_a};
  assign mul_b_ext = {{DW_IN{mul_b[DW_IN-1]}}, mul_b};
  assign prod_comb = mul_a_ext * mul_b_ext;

  assign prod_ext  = {{(DW_ACC - DW_PROD){prod_comb[DW_PROD-1]}}, prod_comb};
  assign prod_out  = prod_comb;

  // GEMM 脉动接力与本地累加（GEMV 模式下保持静默以省翻转功耗）
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      a_sys_out <= '0;
      b_sys_out <= '0;
      valid_out <= 1'b0;
      clear_out <= 1'b0;
      last_out  <= 1'b0;
      acc_out   <= '0;
    end else if (flush) begin
      valid_out <= 1'b0;
      clear_out <= 1'b0;
      last_out  <= 1'b0;
    end else if (pipe_en && (mode == MODE_GEMM)) begin
      a_sys_out <= a_sys_in;
      b_sys_out <= b_sys_in;
      valid_out <= valid_in;
      clear_out <= clear_in;
      last_out  <= last_in;

      if (valid_in) begin
        // 首拍直接覆盖，否则执行 32-bit 补码回绕累加
        acc_out <= clear_in ? prod_ext : (acc_out + prod_ext);
      end
    end
  end

endmodule
