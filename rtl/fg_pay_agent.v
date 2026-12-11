//==============================================================================
// fg_pay_agent.v  结付时钟域代理（另一时钟域，决定某项实际结付或拒付）
//
// 维护授权镜像（最多八项），受理结付域入口事件：
//   - 部分结付：同一编号多次部分结付累计不得超过原授权，最多两次部分结付
//   - 拒付：整项关闭
//   - 授权/撤回/更正通知来自应用域异步 FIFO
// 决策回执经异步 FIFO 回传应用域，由应用域唯一改写家庭额度，保证单一记账点。
//==============================================================================
`timescale 1ns/1ps
`include "fg_defs.vh"
module fg_pay_agent #(
    parameter PAY_W  = 128,
    parameter NOTE_W = 128,
    parameter RES_W  = 128
)(
    input  wire               pclk,
    input  wire               prst_n,

    // ---- 结付入口命令 ------------------------------------------------------
    input  wire               pay_valid,
    output reg                pay_ready,
    input  wire [PAY_W-1:0]   pay,

    // ---- 授权通知 <- 应用域异步 FIFO（读侧，标准一拍延迟）-----------------
    input  wire               n_empty,
    output reg                n_rd_en,
    input  wire [NOTE_W-1:0]  n_rd_data,

    // ---- 结付回执 -> 应用域异步 FIFO（写侧）-------------------------------
    output reg                r_wr_en,
    output reg [RES_W-1:0]    r_wr_data,
    input  wire               r_full
);
    // ---- 字段位置 -----------------------------------------------------------
    localparam P_OP=0, P_FL=8, P_FAM=16, P_MEM=24, P_FEE=32,
               P_KEY=40, P_AMT=104;
    localparam N_TYPE=0, N_FEE=8, N_FAM=16, N_MEM=24, N_KEY=32, N_AMT=96;
    localparam E_TYPE=0, E_CODE=8, E_FAM=16, E_MEM=24, E_KEY=32, E_AMT=96;

    // ---- 授权镜像表 ---------------------------------------------------------
    reg                 g_valid [0:`FG_SLOT_N-1];
    reg [`FG_KEY_W-1:0] g_key   [0:`FG_SLOT_N-1];
    reg [`FG_FAM_W-1:0] g_fam   [0:`FG_SLOT_N-1];
    reg [`FG_MEM_W-1:0] g_mem   [0:`FG_SLOT_N-1];
    reg [`FG_FEE_W-1:0] g_fee   [0:`FG_SLOT_N-1];
    reg [24:0]          g_auth  [0:`FG_SLOT_N-1];
    reg [24:0]          g_paid  [0:`FG_SLOT_N-1];
    reg [7:0]           g_parts [0:`FG_SLOT_N-1];

    // ---- 通知 FSM -----------------------------------------------------------
    // 标准分布式 RAM 异步 FIFO 单周期读延迟：IDLE 拍发起读并推进读指针，
    // 下一拍（DRAIN）rd_data 已为所读字。
    // HOLD：结付受理后强制空一拍，等待主机撤下 pay_valid，避免同命令重复。
    localparam [1:0] P_IDLE=2'd0, P_DRAIN=2'd1, P_HOLD=2'd2;
    reg [1:0] state;

    wire [7:0]  p_op  = pay[P_OP+:8];
    wire [7:0]  p_fl  = pay[P_FL+:8];
    wire [7:0]  p_fam = pay[P_FAM+:8];
    wire [7:0]  p_mem = pay[P_MEM+:8];
    wire [7:0]  p_fee = pay[P_FEE+:8];
    wire [`FG_KEY_W-1:0] p_key = pay[P_KEY+:64];
    wire [`FG_AMT_W-1:0] p_amt = pay[P_AMT+:24];

    wire [1:0]  n_type = n_rd_data[N_TYPE+:2];
    wire [7:0]  n_fee  = n_rd_data[N_FEE+:8];
    wire [7:0]  n_fam  = n_rd_data[N_FAM+:8];
    wire [7:0]  n_mem  = n_rd_data[N_MEM+:8];
    wire [`FG_KEY_W-1:0] n_key = n_rd_data[N_KEY+:64];
    wire [`FG_AMT_W-1:0] n_amt = n_rd_data[N_AMT+:24];

    integer i;
    reg [2:0] hit_idx;
    reg       hit_any;
    reg [2:0] free_idx;
    reg       has_free;

    always @(*) begin
        hit_any  = 1'b0; hit_idx = 3'd0;
        has_free = 1'b0; free_idx = 3'd0;
        for (i=0; i<`FG_SLOT_N; i=i+1) begin
            if (g_valid[i] && g_key[i]==p_key) begin
                hit_any = 1'b1; hit_idx = i[2:0];
            end
            if (!g_valid[i]) begin
                has_free = 1'b1; free_idx = i[2:0];
            end
        end
    end

    function [RES_W-1:0] pack_res;
        input [1:0]  rtype;
        input [7:0]  code;
        input [7:0]  fam;
        input [7:0]  mem;
        input [63:0] key;
        input [23:0] amt;
        reg [RES_W-1:0] w;
        begin
            // 字节对齐：rtype@0 code@8 fam@16 mem@24 key@32 amt@96（共120，高位补0）
            w = {8'h0, amt, key, mem, fam, code, 6'h0, rtype};
            pack_res = w;
        end
    endfunction

    always @(posedge pclk or negedge prst_n) begin
        if (!prst_n) begin
            state     <= P_IDLE;
            pay_ready <= 1'b0;
            n_rd_en   <= 1'b0;
            r_wr_en   <= 1'b0;
            r_wr_data <= 0;
            for (i=0; i<`FG_SLOT_N; i=i+1) begin
                g_valid[i]<=1'b0; g_key[i]<=64'd0; g_fam[i]<=8'd0;
                g_mem[i]<=8'd0; g_fee[i]<=8'd0;
                g_auth[i]<=25'd0; g_paid[i]<=25'd0; g_parts[i]<=8'd0;
            end
        end else begin
            n_rd_en   <= 1'b0;
            r_wr_en   <= 1'b0;
            pay_ready <= 1'b0;

            case (state)
            // --------------------------------------------------------------
            P_IDLE: begin
                if (!n_empty) begin
                    // 优先消费应用域通知：本拍发起读、推进读指针
                    n_rd_en <= 1'b1;
                    state   <= P_DRAIN;
                end else if (pay_valid && !r_full) begin
                    pay_ready <= 1'b1;
                    exec_pay();
                    state     <= P_HOLD;   // 受理后强制空一拍
                end
            end
            // --------------------------------------------------------------
            P_HOLD: begin
                // 等待主机撤下 pay_valid；本拍不响应任何结付命令
                state <= P_IDLE;
            end
            // --------------------------------------------------------------
            P_DRAIN: begin
                // n_rd_data 此刻为所读通知字，稳定有效
                apply_note();
                state <= P_IDLE;
            end
            default: state <= P_IDLE;
            endcase
        end
    end

    // ---- 应用域通知应用到镜像 ----------------------------------------------
    integer ni;
    task apply_note;
        begin
            if (n_type==`NOTE_AUTH) begin
                for (ni=0; ni<`FG_SLOT_N; ni=ni+1) begin
                    if (!g_valid[ni]) begin
                        g_valid[ni]<=1'b1; g_key[ni]<=n_key;
                        g_fam[ni]<=n_fam;   g_mem[ni]<=n_mem;
                        g_fee[ni]<=n_fee;
                        g_auth[ni]<={1'b0,n_amt};
                        g_paid[ni]<=25'd0;  g_parts[ni]<=8'd0;
                        ni = `FG_SLOT_N;   // 跳出
                    end
                end
            end else if (n_type==`NOTE_CANCEL) begin
                for (ni=0; ni<`FG_SLOT_N; ni=ni+1)
                    if (g_valid[ni] && g_key[ni]==n_key)
                        g_valid[ni]<=1'b0;
            end else begin // NOTE_CORRECT：只允许在未结付时改额
                for (ni=0; ni<`FG_SLOT_N; ni=ni+1)
                    if (g_valid[ni] && g_key[ni]==n_key
                                  && g_paid[ni]==25'd0)
                        g_auth[ni] <= {1'b0,n_amt};
            end
        end
    endtask

    // ---- 结付入口决策 -------------------------------------------------------
    task exec_pay;
        reg [24:0] rem;
        begin
            if (p_op != `CMD_PAY) begin
                r_wr_en<=1'b1;
                r_wr_data<=pack_res(`RES_ERROR,`RSP_ERR_STATE,p_fam,p_mem,
                                    p_key,p_amt);
            end else if (!hit_any) begin
                r_wr_en<=1'b1;
                r_wr_data<=pack_res(`RES_ERROR,`RSP_ERR_NOTFOUND,p_fam,p_mem,
                                    p_key,p_amt);
            end else begin
                if (p_fl[3:0]==`PAY_REJECT) begin
                    // 拒付：关闭镜像，回传拒付（应用域释放未结余额）
                    g_valid[hit_idx]<=1'b0;
                    r_wr_en<=1'b1;
                    r_wr_data<=pack_res(`RES_REJECT,`RSP_REJECTED,
                                        g_fam[hit_idx],g_mem[hit_idx],
                                        p_key,p_amt);
                end else if (p_fl[3:0]==`PAY_SETTLE) begin
                    rem = g_auth[hit_idx] - g_paid[hit_idx];
                    if (g_parts[hit_idx] >= `PAY_MAX_PARTS) begin
                        r_wr_en<=1'b1;
                        r_wr_data<=pack_res(`RES_ERROR,`RSP_ERR_PARTS,
                                            g_fam[hit_idx],g_mem[hit_idx],
                                            p_key,p_amt);
                    end else if ({1'b0,p_amt}==25'd0 || {1'b0,p_amt}>rem) begin
                        r_wr_en<=1'b1;
                        r_wr_data<=pack_res(`RES_ERROR,`RSP_ERR_OVERPAY,
                                            g_fam[hit_idx],g_mem[hit_idx],
                                            p_key,p_amt);
                    end else begin
                        g_paid[hit_idx]  <= g_paid[hit_idx] + {1'b0,p_amt};
                        g_parts[hit_idx] <= g_parts[hit_idx] + 1'b1;
                        if ({1'b0,p_amt}==rem)
                            g_valid[hit_idx] <= 1'b0;   // 全额结付，镜像关闭
                        r_wr_en<=1'b1;
                        r_wr_data<=pack_res(`RES_SETTLE,`RSP_SETTLED,
                                            g_fam[hit_idx],g_mem[hit_idx],
                                            p_key,p_amt);
                    end
                end else begin
                    r_wr_en<=1'b1;
                    r_wr_data<=pack_res(`RES_ERROR,`RSP_ERR_STATE,p_fam,
                                        p_mem,p_key,p_amt);
                end
            end
        end
    endtask
endmodule
