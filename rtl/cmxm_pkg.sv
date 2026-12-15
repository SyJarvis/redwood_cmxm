package cmxm_pkg;

  // 阵列与位宽参数（对齐 Redwood Nano 单 Tile 64 MAC）
  localparam int ARRAY_M = 8;
  localparam int ARRAY_N = 8;
  localparam int DW_IN   = 8;
  localparam int DW_PROD = 16;
  localparam int DW_ACC  = 32;
  localparam int ADDR_W  = 19; // 512 KB CMEM

  // 运算模式定义
  localparam logic MODE_GEMM = 1'b0;
  localparam logic MODE_GEMV = 1'b1;

  // 128-bit 任务描述符（packed struct：首成员为 MSB [127:111]，末成员为 LSB [3:0]）
  typedef struct packed {
    logic [16:0] b_tile_stride; // [127:111] 64B 为单位
    logic [16:0] a_tile_stride; // [110:94]  8B 为单位
    logic [18:0] b_base_addr;   // [93:75]   64B 对齐
    logic [18:0] a_base_addr;   // [74:56]   8B 对齐
    logic [15:0] k_dim;         // [55:40]
    logic [15:0] n_dim;         // [39:24]
    logic [15:0] m_dim;         // [23:8]
    logic [2:0]  reserved_0;    // [7:5]
    logic        mode;          // [4]       0=GEMM, 1=GEMV
    logic [3:0]  task_id;       // [3:0]
  } task_desc_t;

endpackage
