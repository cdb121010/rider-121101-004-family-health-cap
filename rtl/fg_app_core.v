//==============================================================================
// fg_app_core.v  应用时钟域核心：家庭限额、成员关系代际、未结项目预约与联动
//
// 职责：
//   - 申请入口校验：家庭令牌、被保障成员、服务年度、重复授权、未结槽位、额度
//   - 已接纳授权立即“预约/锁定”额度；只有结付域实际接受的部分转为已结付
//   - 已对外授权不因后续资料变化缩减；撤回/拒付只释放未结付余额
//   - 更正引用原申请+费用项；已付项目不可覆盖
//   - 成员关系代际快照：旧申请按接纳时代际保留，新申请使用更新后关系
//   - 主机查询：成员申请状态、家庭剩余额度、未结项目报告（最多八项）
//
// 不变量（组合输出 invariant_ok，每个时钟沿均可观察）：
//   对任一有效家庭： locked + paid <= quota
//   对任一有效家庭： locked == Σ 活动槽位(授权额 - 已付额)
//==============================================================================
`timescale 1ns/1ps
`include "fg_defs.vh"
module fg_app_core #(
    parameter CMD_W  = 144,
    parameter RSP_W  = 192,
    parameter NOTE_W = 128,
    parameter RES_W  = 128
)(
    input  wire               aclk,
    input  wire               arst_n,

    // ---- 入口命令（应用域）-----------------------------------------------
    input  wire               cmd_valid,
    output reg                cmd_ready,
    input  wire [CMD_W-1:0]   cmd,

    // ---- 主机响应（内部同步 FIFO，首字直通 + 完整背压）--------------------
    output wire               rsp_valid,
    input  wire               rsp_ready,
    output wire [RSP_W-1:0]   rsp,

    // ---- 授权通知 -> 结付域异步 FIFO（写侧）------------------------------
    output reg                n_wr_en,
    output reg [NOTE_W-1:0]   n_wr_data,
    input  wire               n_full,

    // ---- 结付回执 <- 结付域异步 FIFO（读侧，标准一拍延迟）----------------
    input  wire               r_empty,
    output reg                r_rd_en,
    input  wire [RES_W-1:0]   r_rd_data,

    // ---- 硬不变量指示（可综合，供外部/测试台随时观察）---------------------
    output reg                invariant_ok
);
    // ---- 命令/响应/跨域包字段位置 -----------------------------------------
    localparam C_OP=0, C_FL=8, C_FAM=16, C_MEM=24, C_YEAR=32,
               C_FEE=40, C_GEN=48, C_KEY=56, C_AMT=120;
    localparam R_CODE=0, R_FL=8, R_FAM=16, R_MEM=24, R_YEAR=32,
               R_FEE=40, R_GEN=48, R_KEY=56, R_AMT=120,
               R_AMT2=144;
    localparam N_TYPE=0, N_FEE=8, N_FAM=16, N_MEM=24, N_KEY=32, N_AMT=96;
    localparam E_TYPE=0, E_CODE=8, E_FAM=16, E_MEM=24, E_KEY=32, E_AMT=96;

    localparam [2:0] ST_IDLE=3'd0, ST_STREAM=3'd1, ST_DRAIN=3'd2,
                     ST_HOLD=3'd3;
    localparam [1:0] PHASE_SLOT=2'd0, PHASE_HIST=2'd1, PHASE_END=2'd2;

    // ---- 家庭表 -------------------------------------------------------------
    reg                 f_valid [0:`FG_FAM_N-1];
    reg [`FG_FAM_W-1:0] f_token [0:`FG_FAM_N-1];
    reg [`FG_YEAR_W-1:0] f_year  [0:`FG_FAM_N-1];
    reg [24:0]          f_quota [0:`FG_FAM_N-1];
    reg [24:0]          f_locked[0:`FG_FAM_N-1];
    reg [24:0]          f_paid  [0:`FG_FAM_N-1];

    // ---- 成员表（成员号即索引，含当前绑定令牌与代际）-----------------------
    reg                 m_valid [0:`FG_MEM_N-1];
    reg [`FG_FAM_W-1:0] m_fam   [0:`FG_MEM_N-1];
    reg [`FG_FAM_W-1:0] m_token [0:`FG_MEM_N-1];
    reg [`FG_GEN_W-1:0] m_gen   [0:`FG_MEM_N-1];

    // ---- 未结项目槽位（恰好八项）-------------------------------------------
    reg                 s_valid [0:`FG_SLOT_N-1];
    reg [`FG_KEY_W-1:0] s_key   [0:`FG_SLOT_N-1];
    reg [`FG_FAM_W-1:0] s_fam   [0:`FG_SLOT_N-1];
    reg [`FG_MEM_W-1:0] s_mem   [0:`FG_SLOT_N-1];
    reg [`FG_YEAR_W-1:0] s_year [0:`FG_SLOT_N-1];
    reg [`FG_FEE_W-1:0] s_fee   [0:`FG_SLOT_N-1];
    reg [`FG_GEN_W-1:0] s_gen   [0:`FG_SLOT_N-1];
    reg [`FG_AMT_W-1:0] s_auth  [0:`FG_SLOT_N-1];
    reg [24:0]          s_paid  [0:`FG_SLOT_N-1];
    reg [7:0]           s_parts [0:`FG_SLOT_N-1];
    reg [2:0]           s_state [0:`FG_SLOT_N-1];

    // ---- 终结历史环形 RAM ---------------------------------------------------
    reg                 h_valid [0:`FG_HIST_N-1];
    reg [2:0]           h_state [0:`FG_HIST_N-1];
    reg [`FG_KEY_W-1:0] h_key   [0:`FG_HIST_N-1];
    reg [`FG_FAM_W-1:0] h_fam   [0:`FG_HIST_N-1];
    reg [`FG_MEM_W-1:0] h_mem   [0:`FG_HIST_N-1];
    reg [`FG_YEAR_W-1:0] h_year [0:`FG_HIST_N-1];
    reg [`FG_FEE_W-1:0] h_fee   [0:`FG_HIST_N-1];
    reg [`FG_GEN_W-1:0] h_gen   [0:`FG_HIST_N-1];
    reg [`FG_AMT_W-1:0] h_auth  [0:`FG_HIST_N-1];
    reg [24:0]          h_paid  [0:`FG_HIST_N-1];
    reg [4:0]           h_wptr;

    // ---- 命令字段拆解 -------------------------------------------------------
    wire [7:0]  c_op    = cmd[C_OP+:8];
    wire [7:0]  c_fl    = cmd[C_FL+:8];
    wire [7:0]  c_fam   = cmd[C_FAM+:8];
    wire [7:0]  c_mem   = cmd[C_MEM+:8];
    wire [7:0]  c_year  = cmd[C_YEAR+:8];
    wire [7:0]  c_fee   = cmd[C_FEE+:8];
    wire [7:0]  c_gen   = cmd[C_GEN+:8];
    wire [`FG_KEY_W-1:0] c_key  = cmd[C_KEY+:64];
    wire [`FG_AMT_W-1:0] c_amt  = cmd[C_AMT+:24];
    wire [24:0] c_amt25 = {1'b0, c_amt};

    // ---- 匹配向量（并行查找，纯组合）---------------------------------------
    wire slot_key_hit [0:`FG_SLOT_N-1];
    wire slot_mem_hit [0:`FG_SLOT_N-1];
    wire hist_key_hit [0:`FG_HIST_N-1];
    wire hist_mem_hit [0:`FG_HIST_N-1];
    genvar gi;
    generate
        for (gi=0; gi<`FG_SLOT_N; gi=gi+1) begin : g_slotmatch
            assign slot_key_hit[gi] = s_valid[gi] && (s_key[gi]==c_key);
            assign slot_mem_hit[gi] = s_valid[gi] && (s_mem[gi]==c_mem);
        end
        for (gi=0; gi<`FG_HIST_N; gi=gi+1) begin : g_histmatch
            assign hist_key_hit[gi] = h_valid[gi] && (h_key[gi]==c_key);
            assign hist_mem_hit[gi] = h_valid[gi] && (h_mem[gi]==c_mem);
        end
    endgenerate

    integer k;
    reg slot_key_any, hist_key_any;
    reg [`FG_SLOT_N-1:0] slot_mem_vec;
    reg [`FG_HIST_N-1:0] hist_mem_vec;
    always @(*) begin
        slot_key_any = 1'b0; hist_key_any = 1'b0;
        for (k=0; k<`FG_SLOT_N; k=k+1) begin
            slot_key_any = slot_key_any | slot_key_hit[k];
            slot_mem_vec[k] = slot_mem_hit[k];
        end
        for (k=0; k<`FG_HIST_N; k=k+1) begin
            hist_key_any = hist_key_any | hist_key_hit[k];
            hist_mem_vec[k] = hist_mem_hit[k];
        end
    end

    // ---- 空闲槽位优先编码 ---------------------------------------------------
    reg [2:0] free_slot;
    reg       has_free;
    always @(*) begin
        free_slot = 3'd0; has_free = 1'b0;
        for (k=`FG_SLOT_N-1; k>=0; k=k-1) begin
            if (!s_valid[k]) begin
                free_slot = k[2:0]; has_free = 1'b1;
            end
        end
    end

    // ---- 键命中槽位编号（任一命中时有效）-----------------------------------
    reg [2:0] key_slot;
    always @(*) begin
        key_slot = 3'd0;
        for (k=0; k<`FG_SLOT_N; k=k+1)
            if (slot_key_hit[k]) key_slot = k[2:0];
    end

    // ---- 家庭额度运算 -------------------------------------------------------
    wire [24:0] fam_avail = f_quota[c_fam] - f_locked[c_fam] - f_paid[c_fam];
    wire        fam_ok    = f_valid[c_fam] && (f_token[c_fam]==c_fam);
    wire        mem_ok    = m_valid[c_mem] && (m_fam[c_mem]==c_fam)
                                                 && (m_token[c_mem]==c_fam);
    wire        year_ok   = (f_year[c_fam]==c_year);

    // ---- 主机响应 FIFO ------------------------------------------------------
    wire              rsp_full;
    wire              rsp_empty;
    reg               rsp_wr_en;
    reg [RSP_W-1:0]   rsp_wr_data;
    fg_sfifo #(.WIDTH(RSP_W), .DEPTH(`FG_RSP_DEPTH), .AW(4)) u_rsp_fifo (
        .clk(aclk), .rst_n(arst_n),
        .wr_en(rsp_wr_en), .wr_data(rsp_wr_data), .full(rsp_full),
        .rd_en(rsp_ready), .rd_data(rsp), .empty(rsp_empty),
        .count(/* 未使用 */)
    );
    assign rsp_valid = !rsp_empty;

    // ---- 响应/通知打包辅助 --------------------------------------------------
    function [RSP_W-1:0] pack_rsp;
        input [7:0]  code;
        input [7:0]  flags;
        input [7:0]  fam;
        input [7:0]  mem;
        input [7:0]  year;
        input [7:0]  fee;
        input [7:0]  gen;
        input [63:0] key;
        input [23:0] amt;
        input [23:0] amt2;
        input [23:0] amt3;
        reg [RSP_W-1:0] w;
        begin
            w = {amt3, amt2, amt, key, gen, fee, year, mem, fam, flags, code};
            pack_rsp = w;
        end
    endfunction

    function [NOTE_W-1:0] pack_note;
        input [1:0]  ntype;
        input [7:0]  fee;
        input [7:0]  fam;
        input [7:0]  mem;
        input [63:0] key;
        input [23:0] amt;
        reg [NOTE_W-1:0] w;
        begin
            w = {8'h0, amt, key, mem, fam, fee, {6'h0, ntype}};
            pack_note = w;
        end
    endfunction

    // ---- 主 FSM -------------------------------------------------------------
    reg [2:0]  state;
    reg [1:0]  phase;
    reg [5:0]  scan_idx;
    reg [7:0]  held_code;           // DRAIN 等待 FIFO 空间时暂存响应码
    reg [7:0]  stream_op;           // STREAM 期间锁存的命令操作码
    reg [7:0]  stream_fam;          // STREAM 期间锁存的家庭/成员参数
    reg [7:0]  stream_mem;

    // 结付回执字段
    wire [1:0]  e_type = r_rd_data[E_TYPE+:2];
    wire [7:0]  e_code = r_rd_data[E_CODE+:8];
    wire [7:0]  e_fam  = r_rd_data[E_FAM+:8];
    wire [7:0]  e_mem  = r_rd_data[E_MEM+:8];
    wire [63:0] e_key  = r_rd_data[E_KEY+:64];
    wire [23:0] e_amt  = r_rd_data[E_AMT+:24];

    // 单响应命令是否可在本拍接纳（响应空间 + 通知空间）
    wire need_notice = (c_op==`CMD_APPLY) || (c_op==`CMD_CANCEL)
                     || (c_op==`CMD_CORRECT);
    wire can_take = !rsp_full && (!need_notice || !n_full);

    // 终结槽位并写入历史（在顺序块内调用）
    task slot_terminate;
        input [2:0]  idx;
        input [2:0]  st;
        begin
            h_valid[h_wptr] <= 1'b1;
            h_state[h_wptr] <= st;
            h_key[h_wptr]   <= s_key[idx];
            h_fam[h_wptr]   <= s_fam[idx];
            h_mem[h_wptr]   <= s_mem[idx];
            h_year[h_wptr]  <= s_year[idx];
            h_fee[h_wptr]   <= s_fee[idx];
            h_gen[h_wptr]   <= s_gen[idx];
            h_auth[h_wptr]  <= s_auth[idx];
            h_paid[h_wptr]  <= s_paid[idx];
            h_wptr          <= h_wptr + 1'b1;
            s_valid[idx]    <= 1'b0;
        end
    endtask

    integer fi, si;
    always @(posedge aclk or negedge arst_n) begin
        if (!arst_n) begin
            state      <= ST_IDLE;
            phase      <= PHASE_SLOT;
            scan_idx   <= 6'd0;
            held_code  <= `RSP_OK;
            stream_op  <= 8'd0;
            stream_fam <= 8'd0;
            stream_mem <= 8'd0;
            cmd_ready  <= 1'b0;
            r_rd_en    <= 1'b0;
            n_wr_en    <= 1'b0;
            n_wr_data  <= 0;
            rsp_wr_en  <= 1'b0;
            rsp_wr_data<= 0;
            h_wptr     <= 5'd0;
            for (fi=0; fi<`FG_FAM_N; fi=fi+1) begin
                f_valid[fi]<=1'b0; f_token[fi]<=8'd0; f_year[fi]<=8'd0;
                f_quota[fi]<=25'd0; f_locked[fi]<=25'd0; f_paid[fi]<=25'd0;
            end
            for (fi=0; fi<`FG_MEM_N; fi=fi+1) begin
                m_valid[fi]<=1'b0; m_fam[fi]<=8'd0;
                m_token[fi]<=8'd0; m_gen[fi]<=8'd0;
            end
            for (fi=0; fi<`FG_SLOT_N; fi=fi+1) begin
                s_valid[fi]<=1'b0; s_key[fi]<=64'd0; s_fam[fi]<=8'd0;
                s_mem[fi]<=8'd0; s_year[fi]<=8'd0; s_fee[fi]<=8'd0;
                s_gen[fi]<=8'd0; s_auth[fi]<=24'd0; s_paid[fi]<=25'd0;
                s_parts[fi]<=8'd0; s_state[fi]<=`ST_ACTIVE;
            end
            for (fi=0; fi<`FG_HIST_N; fi=fi+1) begin
                h_valid[fi]<=1'b0; h_state[fi]<=`ST_CANCELLED;
                h_key[fi]<=64'd0; h_fam[fi]<=8'd0; h_mem[fi]<=8'd0;
                h_year[fi]<=8'd0; h_fee[fi]<=8'd0; h_gen[fi]<=8'd0;
                h_auth[fi]<=24'd0; h_paid[fi]<=25'd0;
            end
        end else begin
            // 默认脉冲信号
            r_rd_en   <= 1'b0;
            n_wr_en   <= 1'b0;
            rsp_wr_en <= 1'b0;
            cmd_ready <= 1'b0;

            case (state)
            // ==============================================================
            // ST_IDLE：优先排空结付回执，其次接纳入口命令
            // ==============================================================
            ST_IDLE: begin
                if (!r_empty) begin
                    // 发起读并推进读指针；下一拍 ST_DRAIN 取得有效回执字
                    r_rd_en <= 1'b1;
                    state   <= ST_DRAIN;
                end else if (cmd_valid && can_take
                             && (c_op==`CMD_QMEM || c_op==`CMD_REPORT)) begin
                    // 流式查询进入多拍状态，本拍完成命令握手；锁存命令参数
                    cmd_ready <= 1'b1;
                    stream_op  <= c_op;
                    stream_fam <= c_fam;
                    stream_mem <= c_mem;
                    state    <= ST_STREAM;
                    phase    <= PHASE_SLOT;
                    scan_idx <= 6'd0;
                end else if (cmd_valid && can_take) begin
                    cmd_ready <= 1'b1;   // 本拍握手并执行
                    exec_one();
                    state     <= ST_HOLD; // 强制空一拍，等主机撤销 cmd_valid
                end
            end

            // ==============================================================
            // ST_HOLD：单拍命令已接纳，本拍不再采样任何入口命令
            // ==============================================================
            ST_HOLD: begin
                state <= ST_IDLE;
            end

            // ==============================================================
            // ST_DRAIN：r_rd_data 为有效回执字，处理一笔结付/拒付/错误
            // ==============================================================
            ST_DRAIN: begin
                if (rsp_full) begin
                    // 响应 FIFO 满：保持回执数据，等待主机读走，绝不丢弃
                    state <= ST_DRAIN;
                end else begin
                    drain_one();
                    state <= ST_IDLE;
                end
            end

            // ==============================================================
            // ST_STREAM：成员状态 / 未结报告流式输出
            // ==============================================================
            ST_STREAM: begin
                if (!rsp_full) begin
                    if (phase==PHASE_SLOT) begin
                        if (scan_idx < `FG_SLOT_N) begin
                            if (s_valid[scan_idx[2:0]] &&
                                (stream_op==`CMD_REPORT ||
                                 s_mem[scan_idx[2:0]]==stream_mem)) begin
                                rsp_wr_en   <= 1'b1;
                                rsp_wr_data <= pack_rsp(
                                    `RSP_OK,
                                    {5'd0, s_state[scan_idx[2:0]]},
                                    s_fam[scan_idx[2:0]],
                                    s_mem[scan_idx[2:0]],
                                    s_year[scan_idx[2:0]],
                                    s_fee[scan_idx[2:0]],
                                    s_gen[scan_idx[2:0]],
                                    s_key[scan_idx[2:0]],
                                    s_auth[scan_idx[2:0]],
                                    s_paid[scan_idx[2:0]][23:0],
                                    {18'd0, scan_idx});
                            end
                            scan_idx <= scan_idx + 1'b1;
                        end else begin
                            scan_idx <= 6'd0;
                            phase    <= (stream_op==`CMD_QMEM) ? PHASE_HIST
                                                              : PHASE_END;
                        end
                    end else if (phase==PHASE_HIST) begin
                        if (scan_idx < `FG_HIST_N) begin
                            if (h_valid[scan_idx[4:0]] &&
                                h_mem[scan_idx[4:0]]==stream_mem) begin
                                rsp_wr_en   <= 1'b1;
                                rsp_wr_data <= pack_rsp(
                                    `RSP_OK,
                                    {4'd0, 1'b1, h_state[scan_idx[4:0]]},
                                    h_fam[scan_idx[4:0]],
                                    h_mem[scan_idx[4:0]],
                                    h_year[scan_idx[4:0]],
                                    h_fee[scan_idx[4:0]],
                                    h_gen[scan_idx[4:0]],
                                    h_key[scan_idx[4:0]],
                                    h_auth[scan_idx[4:0]],
                                    h_paid[scan_idx[4:0]][23:0],
                                    {18'd0, scan_idx});
                            end
                            scan_idx <= scan_idx + 1'b1;
                        end else begin
                            phase <= PHASE_END;
                        end
                    end else begin
                        rsp_wr_en   <= 1'b1;
                        rsp_wr_data <= pack_rsp(`RSP_RPT_END, 8'd0, stream_fam,
                                                stream_mem, 8'd0, 8'd0, 8'd0,
                                                64'd0, 24'd0, 24'd0, 24'd0);
                        state <= ST_IDLE;
                    end
                end
            end

            default: state <= ST_IDLE;
            endcase
        end
    end

    // ---- 单笔命令执行（IDLE 同拍完成表更新）--------------------------------
    integer di;
    reg [24:0] new_rem;
    reg [24:0] delta25;
    reg [2:0]  term_state;
    reg [24:0] release_amt;
    reg [24:0] committed25;      // locked + paid 临时量
    reg [24:0] avail25;          // quota - locked - paid 临时量
    reg [24:0] settle_rem;       // 结付后剩余临时量

    task exec_one;
        begin
            case (c_op)
            // ---------- 家属关系版本更新（可绑定/解绑，代际递增）----------
            `CMD_REL_UPDATE: begin
                if (c_fl[0]) begin
                    m_valid[c_mem] <= 1'b1;
                    m_fam[c_mem]   <= c_fam;
                    m_token[c_mem] <= c_fam;
                    m_gen[c_mem]   <= c_gen;
                end else begin
                    m_valid[c_mem] <= 1'b0;
                end
                rsp_wr_en   <= 1'b1;
                rsp_wr_data <= pack_rsp(`RSP_OK, c_fl, c_fam, c_mem, 8'd0,
                                        8'd0, c_gen, c_key, 24'd0, 24'd0,
                                        24'd0);
            end

            // ---------- 家庭年度额度配置/改写 ------------------------------
            `CMD_FAM_QUOTA: begin
                committed25 = f_locked[c_fam] + f_paid[c_fam];
                if (f_valid[c_fam] && ({1'b0,c_amt} < committed25)) begin
                    // 不得把额度降到已承诺额度以下，否则破坏硬不变量
                    rsp_wr_en   <= 1'b1;
                    rsp_wr_data <= pack_rsp(`RSP_HELD_QUOTA, 8'd0, c_fam,
                                            8'd0, f_year[c_fam], 8'd0, 8'd0,
                                            64'd0, f_quota[c_fam][23:0],
                                            committed25[23:0],
                                            24'd0);
                end else begin
                    f_valid[c_fam] <= 1'b1;
                    f_token[c_fam] <= c_fam;
                    f_quota[c_fam] <= {1'b0, c_amt};
                    if (c_year != 8'd0) f_year[c_fam] <= c_year;
                    rsp_wr_en   <= 1'b1;
                    rsp_wr_data <= pack_rsp(`RSP_OK, 8'd0, c_fam, 8'd0,
                                            f_year[c_fam], 8'd0, 8'd0, 64'd0,
                                            c_amt, 24'd0,
                                            fam_avail[23:0]);
                end
            end

            // ---------- 家庭申请 --------------------------------------------
            `CMD_APPLY: begin
                if (c_amt==24'd0) begin
                    rsp_wr_en<=1'b1;
                    rsp_wr_data<=pack_rsp(`RSP_HELD_QUOTA,c_fl,c_fam,c_mem,
                                          c_year,c_fee,c_gen,c_key,c_amt,
                                          24'd0,24'd0);
                end else if (!fam_ok) begin
                    rsp_wr_en<=1'b1;
                    rsp_wr_data<=pack_rsp(`RSP_ERR_BADTOKEN,c_fl,c_fam,c_mem,
                                          c_year,c_fee,c_gen,c_key,c_amt,
                                          24'd0,24'd0);
                end else if (!year_ok) begin
                    rsp_wr_en<=1'b1;
                    rsp_wr_data<=pack_rsp(`RSP_ERR_YEAR,c_fl,c_fam,c_mem,
                                          c_year,c_fee,c_gen,c_key,c_amt,
                                          f_year[c_fam],24'd0);
                end else if (!mem_ok) begin
                    rsp_wr_en<=1'b1;
                    rsp_wr_data<=pack_rsp(`RSP_ERR_MEMBER,c_fl,c_fam,c_mem,
                                          c_year,c_fee,c_gen,c_key,c_amt,
                                          24'd0,24'd0);
                end else if (slot_key_any || hist_key_any) begin
                    rsp_wr_en<=1'b1;
                    rsp_wr_data<=pack_rsp(`RSP_ERR_DUP,c_fl,c_fam,c_mem,
                                          c_year,c_fee,c_gen,c_key,c_amt,
                                          24'd0,24'd0);
                end else if (!has_free) begin
                    // 入口明确暂缓：未结项目八项已满
                    rsp_wr_en<=1'b1;
                    rsp_wr_data<=pack_rsp(`RSP_HELD_FULL,c_fl,c_fam,c_mem,
                                          c_year,c_fee,c_gen,c_key,c_amt,
                                          24'd0,24'd0);
                end else if (c_amt25 > fam_avail) begin
                    // 入口明确暂缓：可付额度不足，不占用任何槽位
                    rsp_wr_en<=1'b1;
                    rsp_wr_data<=pack_rsp(`RSP_HELD_QUOTA,c_fl,c_fam,c_mem,
                                          c_year,c_fee,c_gen,c_key,c_amt,
                                          fam_avail[23:0],
                                          committed25[23:0]);
                end else begin
                    // ---- 接纳：写入槽位并预约（锁定）额度，保存代际快照 ----
                    s_valid[free_slot] <= 1'b1;
                    s_key[free_slot]   <= c_key;
                    s_fam[free_slot]   <= c_fam;
                    s_mem[free_slot]   <= c_mem;
                    s_year[free_slot]  <= c_year;
                    s_fee[free_slot]   <= c_fee;
                    s_gen[free_slot]   <= m_gen[c_mem];
                    s_auth[free_slot]  <= c_amt;
                    s_paid[free_slot]  <= 25'd0;
                    s_parts[free_slot] <= 8'd0;
                    s_state[free_slot] <= `ST_ACTIVE;
                    f_locked[c_fam]    <= f_locked[c_fam] + c_amt25;
                    n_wr_en            <= 1'b1;
                    n_wr_data          <= pack_note(`NOTE_AUTH, c_fee,
                                                    c_fam, c_mem, c_key, c_amt);
                    rsp_wr_en   <= 1'b1;
                    rsp_wr_data <= pack_rsp(`RSP_OK_AUTH, c_fl, c_fam, c_mem,
                                            c_year, c_fee, m_gen[c_mem],
                                            c_key, c_amt, 24'd0,
                                            fam_avail[23:0]);
                end
            end

            // ---------- 撤回未结余额（只释放未结付部分）--------------------
            `CMD_CANCEL: begin
                if (!slot_key_any) begin
                    rsp_wr_en<=1'b1;
                    rsp_wr_data<=pack_rsp(hist_key_any ? `RSP_ERR_PAID
                                                       : `RSP_ERR_NOTFOUND,
                                          c_fl,c_fam,c_mem,c_year,c_fee,c_gen,
                                          c_key,24'd0,24'd0,24'd0);
                end else begin
                    new_rem = {1'b0,s_auth[key_slot]} - s_paid[key_slot];
                    if (new_rem==25'd0) begin
                        rsp_wr_en<=1'b1;
                        rsp_wr_data<=pack_rsp(`RSP_ERR_PAID,c_fl,c_fam,c_mem,
                                              c_year,c_fee,c_gen,c_key,
                                              s_auth[key_slot],
                                              s_paid[key_slot][23:0],24'd0);
                    end else begin
                        release_amt = new_rem;
                        f_locked[s_fam[key_slot]] <=
                            f_locked[s_fam[key_slot]] - release_amt;
                        term_state = (s_paid[key_slot]!=25'd0)
                                   ? `ST_PART_CANCEL : `ST_CANCELLED;
                        slot_terminate(key_slot, term_state);
                        n_wr_en   <= 1'b1;
                        n_wr_data <= pack_note(`NOTE_CANCEL,
                                                s_fee[key_slot],
                                                s_fam[key_slot],
                                                s_mem[key_slot],
                                                s_key[key_slot],
                                                release_amt[23:0]);
                        rsp_wr_en<=1'b1;
                        rsp_wr_data<=pack_rsp(`RSP_RELEASED,c_fl,
                                              s_fam[key_slot],s_mem[key_slot],
                                              s_year[key_slot],s_fee[key_slot],
                                              s_gen[key_slot],s_key[key_slot],
                                              s_paid[key_slot][23:0],
                                              release_amt[23:0],24'd0);
                    end
                end
            end

            // ---------- 更正原申请费用项 ------------------------------------
            `CMD_CORRECT: begin
                if (!slot_key_any) begin
                    rsp_wr_en<=1'b1;
                    rsp_wr_data<=pack_rsp(hist_key_any ? `RSP_ERR_PAID
                                                       : `RSP_ERR_NOTFOUND,
                                          c_fl,c_fam,c_mem,c_year,c_fee,c_gen,
                                          c_key,24'd0,24'd0,24'd0);
                end else if (s_fee[key_slot] != c_fee) begin
                    rsp_wr_en<=1'b1;
                    rsp_wr_data<=pack_rsp(`RSP_ERR_NOTFOUND,c_fl,c_fam,c_mem,
                                          c_year,c_fee,c_gen,c_key,c_amt,
                                          24'd0,24'd0);
                end else if (s_paid[key_slot] != 25'd0) begin
                    // 已付项目不可被新来费用覆盖
                    rsp_wr_en<=1'b1;
                    rsp_wr_data<=pack_rsp(`RSP_ERR_PAID,c_fl,c_fam,c_mem,
                                          c_year,c_fee,c_gen,c_key,
                                          s_auth[key_slot],
                                          s_paid[key_slot][23:0],24'd0);
                end else if (!fam_ok || !mem_ok || !year_ok) begin
                    rsp_wr_en<=1'b1;
                    rsp_wr_data<=pack_rsp(!fam_ok ? `RSP_ERR_BADTOKEN
                                         : (!year_ok ? `RSP_ERR_YEAR
                                                     : `RSP_ERR_MEMBER),
                                          c_fl,c_fam,c_mem,c_year,c_fee,c_gen,
                                          c_key,c_amt,24'd0,24'd0);
                end else begin
                    avail25 = f_quota[c_fam] - f_locked[c_fam] - f_paid[c_fam];
                    delta25 = (c_amt25 >= {1'b0,s_auth[key_slot]})
                            ? (c_amt25 - {1'b0,s_auth[key_slot]}) : 25'd0;
                    if ((c_amt25 > {1'b0,s_auth[key_slot]}) &&
                        (delta25 > avail25)) begin
                        rsp_wr_en<=1'b1;
                        rsp_wr_data<=pack_rsp(`RSP_HELD_QUOTA,c_fl,c_fam,
                                              c_mem,c_year,c_fee,c_gen,c_key,
                                              c_amt,
                                              avail25[23:0],24'd0);
                    end else begin
                        // 调额（含下调）并刷新成员/年度/代际快照
                        f_locked[c_fam] <= f_locked[c_fam]
                                         + c_amt25
                                         - {1'b0,s_auth[key_slot]};
                        s_auth[key_slot]  <= c_amt;
                        s_mem[key_slot]   <= c_mem;
                        s_year[key_slot]  <= c_year;
                        s_gen[key_slot]   <= m_gen[c_mem];
                        n_wr_en   <= 1'b1;
                        n_wr_data <= pack_note(`NOTE_CORRECT, c_fee, c_fam,
                                                c_mem, c_key, c_amt);
                        rsp_wr_en<=1'b1;
                        rsp_wr_data<=pack_rsp(`RSP_OK,c_fl,c_fam,c_mem,
                                              c_year,c_fee,m_gen[c_mem],c_key,
                                              c_amt,24'd0,24'd0);
                    end
                end
            end

            // ---------- 查询家庭剩余额度 ------------------------------------
            `CMD_QFAM: begin
                if (!fam_ok) begin
                    rsp_wr_en<=1'b1;
                    rsp_wr_data<=pack_rsp(`RSP_ERR_BADTOKEN,c_fl,c_fam,c_mem,
                                          c_year,c_fee,c_gen,c_key,24'd0,
                                          24'd0,24'd0);
                end else begin
                    rsp_wr_en<=1'b1;
                    rsp_wr_data<=pack_rsp(`RSP_OK,c_fl,c_fam,c_mem,
                                          f_year[c_fam],8'd0,8'd0,c_key,
                                          f_locked[c_fam][23:0],
                                          f_paid[c_fam][23:0],
                                          fam_avail[23:0]);
                end
            end

            // ---------- 主机停读/恢复应答 -----------------------------------
            `CMD_PAUSE: begin
                rsp_wr_en<=1'b1;
                rsp_wr_data<=pack_rsp(`RSP_PAUSED,c_fl,c_fam,c_mem,c_year,
                                      c_fee,c_gen,c_key,24'd0,24'd0,24'd0);
            end

            default: begin
                rsp_wr_en<=1'b1;
                rsp_wr_data<=pack_rsp(`RSP_ERR_STATE,c_fl,c_fam,c_mem,c_year,
                                      c_fee,c_gen,c_key,c_amt,24'd0,24'd0);
            end
            endcase
        end
    endtask

    // ---- 结付回执处理 -------------------------------------------------------
    task drain_one;
        reg [24:0] rem;
        reg [2:0]  st;
        begin
            if (e_type==`RES_ERROR) begin
                // 结付域拒绝受理（超付/状态错等）：仅回报，额度结构不变
                rsp_wr_en   <= 1'b1;
                rsp_wr_data <= pack_rsp(e_code, 8'd0, e_fam, e_mem, 8'd0,
                                        8'd0, 8'd0, e_key, e_amt, 24'd0, 24'd0);
            end else if (!slot_key_any_l(e_key)) begin
                // 回执迟到（项目已撤回/终结）：安全忽略，不动任何额度
                rsp_wr_en   <= 1'b1;
                rsp_wr_data <= pack_rsp(`RSP_ERR_NOTFOUND, 8'd0, e_fam,
                                        e_mem, 8'd0, 8'd0, 8'd0, e_key, e_amt,
                                        24'd0, 24'd0);
            end else begin
                di = slot_find_l(e_key);
                if (e_type==`RES_SETTLE) begin
                    rem = {1'b0,s_auth[di]} - s_paid[di];
                    if ({1'b0,e_amt} > rem) begin
                        rsp_wr_en<=1'b1;
                        rsp_wr_data<=pack_rsp(`RSP_ERR_OVERPAY,8'd0,e_fam,
                                              e_mem,s_year[di],s_fee[di],
                                              s_gen[di],e_key,e_amt,
                                              rem[23:0],24'd0);
                    end else begin
                        // 实际结付：锁定 -> 已结付，剩余仍保留锁定
                        f_locked[s_fam[di]] <= f_locked[s_fam[di]] - {1'b0,e_amt};
                        f_paid[s_fam[di]]   <= f_paid[s_fam[di]]   + {1'b0,e_amt};
                        s_paid[di]          <= s_paid[di] + {1'b0,e_amt};
                        s_parts[di]         <= s_parts[di] + 1'b1;
                        s_state[di]         <= `ST_PARTIAL;
                        settle_rem          = rem - {1'b0,e_amt};
                        rsp_wr_en<=1'b1;
                        rsp_wr_data<=pack_rsp(`RSP_SETTLED,8'd0,s_fam[di],
                                              s_mem[di],s_year[di],s_fee[di],
                                              s_gen[di],e_key,e_amt,
                                              settle_rem[23:0],24'd0);
                        if (e_amt == rem[23:0])
                            slot_terminate(di, `ST_FULL_SETTLE);
                    end
                end else begin
                    // 拒付：释放全部未结付余额
                    rem = {1'b0,s_auth[di]} - s_paid[di];
                    f_locked[s_fam[di]] <= f_locked[s_fam[di]] - rem;
                    st = (s_paid[di]!=25'd0) ? `ST_PART_CANCEL : `ST_REJECTED;
                    slot_terminate(di, st);
                    rsp_wr_en<=1'b1;
                    rsp_wr_data<=pack_rsp(`RSP_REJECTED,8'd0,s_fam[di],
                                          s_mem[di],s_year[di],s_fee[di],
                                          s_gen[di],e_key,s_paid[di][23:0],
                                          rem[23:0],24'd0);
                end
            end
        end
    endtask

    // 回执专用键查找（避开命令键的组合向量，函数可综合）
    function slot_key_any_l;
        input [`FG_KEY_W-1:0] key;
        integer j;
        begin
            slot_key_any_l = 1'b0;
            for (j=0; j<`FG_SLOT_N; j=j+1)
                if (s_valid[j] && s_key[j]==key)
                    slot_key_any_l = 1'b1;
        end
    endfunction

    function [2:0] slot_find_l;
        input [`FG_KEY_W-1:0] key;
        integer j;
        begin
            slot_find_l = 3'd0;
            for (j=0; j<`FG_SLOT_N; j=j+1)
                if (s_valid[j] && s_key[j]==key)
                    slot_find_l = j[2:0];
        end
    endfunction

    // ---- 硬不变量组合监控 ---------------------------------------------------
    reg [24:0] slot_sum [0:`FG_FAM_N-1];
    integer ii, jj;
    always @(*) begin
        for (ii=0; ii<`FG_FAM_N; ii=ii+1) begin
            slot_sum[ii] = 25'd0;
            for (jj=0; jj<`FG_SLOT_N; jj=jj+1)
                if (s_valid[jj] && s_fam[jj]==ii[7:0])
                    slot_sum[ii] = slot_sum[ii]
                                 + {1'b0,s_auth[jj]} - s_paid[jj];
        end
        invariant_ok = 1'b1;
        for (ii=0; ii<`FG_FAM_N; ii=ii+1) begin
            if (f_valid[ii]) begin
                if ((f_locked[ii] + f_paid[ii]) > f_quota[ii])
                    invariant_ok = 1'b0;
                if (f_locked[ii] != slot_sum[ii])
                    invariant_ok = 1'b0;
            end
        end
    end
endmodule
