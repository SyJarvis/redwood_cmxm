module cmxm_array
  import cmxm_pkg::*;
(
  input  logic                                clk,
  input  logic                                rst_n,
  input  logic                                pipe_en,        // 全局反压冻结（0=冻结）
  input  logic                                flush,          // 清理错拍/控制/GEMV 流水有效位
  input  logic                                mode,           // 0=GEMM, 1=GEMV

  // 阵列输入数据与控制流
  input  logic                                in_valid,       // 当前输入拍有效
  input  logic                                in_clear,       // 新 Tile 首拍（GEMM: k==0; GEMV: k_g==0）
  input  logic                                in_last,        // 当前 Tile 末拍（GEMM: k==K-1; GEMV: k_g==K_G-1）
  input  logic [ARRAY_M-1:0]                  gemv_k_mask,    // GEMV 有效 K 通道掩码（0 位强置输入为 0）
  input  logic [ARRAY_M*DW_IN-1:0]            a_in,           // 64-bit: 8x INT8（小端）
  input  logic [ARRAY_N*DW_IN-1:0]            b_gemm_in,      // 64-bit: GEMM 单行 8x INT8
  input  logic [ARRAY_M*ARRAY_N*DW_IN-1:0]    b_gemv_in,      // 512-bit: GEMV 8x8 权重子块

  // 结果读取与完成指示
  input  logic [2:0]                          drain_row_sel,  // GEMM 排空行选择 (0..7)
  output logic                                tile_done,      // 当前 Tile 全部累加完成（可启动排空/输出）
  output logic [ARRAY_N*DW_ACC-1:0]           result_row_out  // 256-bit: 8x INT32 输出行
);

  // -------------------------------------------------------------------------
  // 1. 输入解包与 GEMV 越界零屏蔽（防止 CMEM 脏数据污染乘法器）
  // -------------------------------------------------------------------------
  logic signed [DW_IN-1:0] a_lane        [ARRAY_M];
  logic signed [DW_IN-1:0] b_gemm_lane   [ARRAY_N];
  logic signed [DW_IN-1:0] a_gemv_masked [ARRAY_M];
  logic signed [DW_IN-1:0] b_gemv_masked [ARRAY_M][ARRAY_N];

  always_comb begin
    for (int i = 0; i < ARRAY_M; i++) begin
      a_lane[i]        = $signed(a_in[i*DW_IN +: DW_IN]);
      a_gemv_masked[i] = gemv_k_mask[i] ? a_lane[i] : '0;
      for (int j = 0; j < ARRAY_N; j++) begin
        // 规格 4.1：子行 i、列 j 位于 [64*i + 8*j +: 8]
        b_gemv_masked[i][j] = gemv_k_mask[i]
                            ? $signed(b_gemv_in[(i*ARRAY_N + j)*DW_IN +: DW_IN])
                            : '0;
      end
    end
    for (int j = 0; j < ARRAY_N; j++) begin
      b_gemm_lane[j] = $signed(b_gemm_in[j*DW_IN +: DW_IN]);
    end
  end

  // -------------------------------------------------------------------------
  // 2. GEMM 三角错拍缓存（Skew FIFOs）：行 i 延迟 i 拍，列 j 延迟 j 拍
  // -------------------------------------------------------------------------
  logic signed [DW_IN-1:0] a_skewed   [ARRAY_M];
  logic                    vld_skewed [ARRAY_M];
  logic                    clr_skewed [ARRAY_M];
  logic                    lst_skewed [ARRAY_M];
  logic signed [DW_IN-1:0] b_skewed   [ARRAY_N];

  genvar gi, gj;
  generate
    // 行向错拍（A + 控制信号同步打拍）
    for (gi = 0; gi < ARRAY_M; gi++) begin : gen_row_skew
      if (gi == 0) begin : gen_row0
        assign a_skewed[0]   = a_lane[0];
        assign vld_skewed[0] = in_valid;
        assign clr_skewed[0] = in_clear;
        assign lst_skewed[0] = in_last;
      end else begin : gen_row_n
        logic signed [DW_IN-1:0] a_sr   [gi];
        logic                    vld_sr [gi];
        logic                    clr_sr [gi];
        logic                    lst_sr [gi];

        always_ff @(posedge clk or negedge rst_n) begin
          if (!rst_n) begin
            for (int s = 0; s < gi; s++) begin
              a_sr[s]   <= '0;
              vld_sr[s] <= 1'b0;
              clr_sr[s] <= 1'b0;
              lst_sr[s] <= 1'b0;
            end
          end else if (flush) begin
            for (int s = 0; s < gi; s++) begin
              vld_sr[s] <= 1'b0;
              clr_sr[s] <= 1'b0;
              lst_sr[s] <= 1'b0;
            end
          end else if (pipe_en && (mode == MODE_GEMM)) begin
            a_sr[0]   <= a_lane[gi];
            vld_sr[0] <= in_valid;
            clr_sr[0] <= in_clear;
            lst_sr[0] <= in_last;
            for (int s = 1; s < gi; s++) begin
              a_sr[s]   <= a_sr[s-1];
              vld_sr[s] <= vld_sr[s-1];
              clr_sr[s] <= clr_sr[s-1];
              lst_sr[s] <= lst_sr[s-1];
            end
          end
        end

        assign a_skewed[gi]   = a_sr[gi-1];
        assign vld_skewed[gi] = vld_sr[gi-1];
        assign clr_skewed[gi] = clr_sr[gi-1];
        assign lst_skewed[gi] = lst_sr[gi-1];
      end
    end

    // 列向错拍（B）
    for (gj = 0; gj < ARRAY_N; gj++) begin : gen_col_skew
      if (gj == 0) begin : gen_col0
        assign b_skewed[0] = b_gemm_lane[0];
      end else begin : gen_col_n
        logic signed [DW_IN-1:0] b_sr [gj];

        always_ff @(posedge clk or negedge rst_n) begin
          if (!rst_n) begin
            for (int s = 0; s < gj; s++) begin
              b_sr[s] <= '0;
            end
          end else if (pipe_en && (mode == MODE_GEMM)) begin
            b_sr[0] <= b_gemm_lane[gj];
            for (int s = 1; s < gj; s++) begin
              b_sr[s] <= b_sr[s-1];
            end
          end
        end

        assign b_skewed[gj] = b_sr[gj-1];
      end
    end
  endgenerate

  // -------------------------------------------------------------------------
  // 3. 8x8 可重构 PE 网格实例化
  // -------------------------------------------------------------------------
  logic signed [DW_IN-1:0]   pe_a_out    [ARRAY_M][ARRAY_N];
  logic signed [DW_IN-1:0]   pe_b_out    [ARRAY_M][ARRAY_N];
  logic                      pe_vld_out  [ARRAY_M][ARRAY_N];
  logic                      pe_clr_out  [ARRAY_M][ARRAY_N];
  logic                      pe_lst_out  [ARRAY_M][ARRAY_N];
  logic signed [DW_ACC-1:0]  pe_acc      [ARRAY_M][ARRAY_N];
  logic signed [DW_PROD-1:0] pe_prod     [ARRAY_M][ARRAY_N];

  generate
    for (gi = 0; gi < ARRAY_M; gi++) begin : gen_pe_row
      for (gj = 0; gj < ARRAY_N; gj++) begin : gen_pe_col
        // 首列/首行直接取 skew 输入，未选中的邻接端口也必须使用合法下标。
        localparam int LEFT  = (gj == 0) ? 0 : gj - 1;
        localparam int ABOVE = (gi == 0) ? 0 : gi - 1;

        cmxm_pe u_pe (
          .clk         (clk),
          .rst_n       (rst_n),
          .pipe_en     (pipe_en),
          .flush       (flush),
          .mode        (mode),
          .a_sys_in    ((gj == 0) ? a_skewed[gi]   : pe_a_out[gi][LEFT]),
          .b_sys_in    ((gi == 0) ? b_skewed[gj]   : pe_b_out[ABOVE][gj]),
          .valid_in    ((gj == 0) ? vld_skewed[gi] : pe_vld_out[gi][LEFT]),
          .clear_in    ((gj == 0) ? clr_skewed[gi] : pe_clr_out[gi][LEFT]),
          .last_in     ((gj == 0) ? lst_skewed[gi] : pe_lst_out[gi][LEFT]),
          .a_bcast_in  (a_gemv_masked[gi]),
          .b_direct_in (b_gemv_masked[gi][gj]),
          .a_sys_out   (pe_a_out[gi][gj]),
          .b_sys_out   (pe_b_out[gi][gj]),
          .valid_out   (pe_vld_out[gi][gj]),
          .clear_out   (pe_clr_out[gi][gj]),
          .last_out    (pe_lst_out[gi][gj]),
          .acc_out     (pe_acc[gi][gj]),
          .prod_out    (pe_prod[gi][gj])
        );
      end
    end
  endgenerate

  // -------------------------------------------------------------------------
  // 4. GEMV 2 级流水 8-to-1 列加法树 + 列累加器（8 路并行）
  //    Stage 1: 8x INT16 -> 4x INT18
  //    Stage 2: 4x INT18 -> 1x INT20
  //    Stage 3: 1x INT20 -> 32-bit col_acc[j]
  // -------------------------------------------------------------------------
  logic signed [17:0]       s1_sum    [ARRAY_N][4];
  logic                     s1_valid, s1_clear, s1_last;

  logic signed [19:0]       s2_sum    [ARRAY_N];
  logic                     s2_valid, s2_clear, s2_last;

  logic signed [DW_ACC-1:0] col_acc   [ARRAY_N];
  logic                     gemv_done_q;

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      s1_valid    <= 1'b0;
      s1_clear    <= 1'b0;
      s1_last     <= 1'b0;
      s2_valid    <= 1'b0;
      s2_clear    <= 1'b0;
      s2_last     <= 1'b0;
      gemv_done_q <= 1'b0;
      for (int j = 0; j < ARRAY_N; j++) begin
        for (int g = 0; g < 4; g++) s1_sum[j][g] <= '0;
        s2_sum[j]  <= '0;
        col_acc[j] <= '0;
      end
    end else if (flush) begin
      s1_valid    <= 1'b0;
      s1_clear    <= 1'b0;
      s1_last     <= 1'b0;
      s2_valid    <= 1'b0;
      s2_clear    <= 1'b0;
      s2_last     <= 1'b0;
      gemv_done_q <= 1'b0;
    end else if (pipe_en && (mode == MODE_GEMV)) begin
      // Stage 1：两两相加
      s1_valid <= in_valid;
      s1_clear <= in_clear;
      s1_last  <= in_last;
      for (int j = 0; j < ARRAY_N; j++) begin
        for (int g = 0; g < 4; g++) begin
          s1_sum[j][g] <= {{2{pe_prod[2*g][j][15]}},     pe_prod[2*g][j]}
                        + {{2{pe_prod[2*g + 1][j][15]}}, pe_prod[2*g + 1][j]};
        end
      end

      // Stage 2：4-to-1 规约
      s2_valid <= s1_valid;
      s2_clear <= s1_clear;
      s2_last  <= s1_last;
      for (int j = 0; j < ARRAY_N; j++) begin
        s2_sum[j] <= {{2{s1_sum[j][0][17]}}, s1_sum[j][0]}
                   + {{2{s1_sum[j][1][17]}}, s1_sum[j][1]}
                   + {{2{s1_sum[j][2][17]}}, s1_sum[j][2]}
                   + {{2{s1_sum[j][3][17]}}, s1_sum[j][3]};
      end

      // Stage 3：32-bit 补码累加（首拍覆盖）
      gemv_done_q <= s2_valid && s2_last;
      if (s2_valid) begin
        for (int j = 0; j < ARRAY_N; j++) begin
          // s2_sum 的元素为有符号 20 位，定宽转换时符号扩展到 DW_ACC 位。
          col_acc[j] <= s2_clear ? DW_ACC'(s2_sum[j])
                                 : (col_acc[j] + DW_ACC'(s2_sum[j]));
        end
      end
    end
  end

  // -------------------------------------------------------------------------
  // 5. 统一完成标志与输出多路选择
  // -------------------------------------------------------------------------
  // GEMM：右下角 PE(7,7) 吞下最后一拍并更新 acc 后的下一拍，pe_vld_out && pe_lst_out 拉高
  assign tile_done = (mode == MODE_GEMV)
                   ? gemv_done_q
                   : (pe_vld_out[ARRAY_M-1][ARRAY_N-1] && pe_lst_out[ARRAY_M-1][ARRAY_N-1]);

  always_comb begin
    for (int j = 0; j < ARRAY_N; j++) begin
      result_row_out[j*DW_ACC +: DW_ACC] = (mode == MODE_GEMV)
                                         ? col_acc[j]
                                         : pe_acc[drain_row_sel][j];
    end
  end

endmodule
