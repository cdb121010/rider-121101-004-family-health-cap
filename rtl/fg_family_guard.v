//==============================================================================
// fg_family_guard.v  家庭限额与结付联动 —— 双时钟域顶层
//
//   aclk  应用/申请时钟域：申请入口、家庭与成员表、额度记账、主机查询
//   pclk  结付时钟域    ：实际结付/拒付决策（协议要求与查询异步）
//
// 跨域只经两片参数化 Gray 指针异步 FIFO：
//   notice FIFO：授权/撤回/更正  aclk -> pclk
//   result FIFO：结付/拒付回执   pclk -> aclk
// 家庭额度仅由 aclk 域单点记账，杜绝跨域同时改写。
//==============================================================================
`timescale 1ns/1ps
`include "fg_defs.vh"
module fg_family_guard #(
    parameter CMD_W  = 144,
    parameter RSP_W  = 192,
    parameter PAY_W  = 128,
    parameter NOTE_W = 128,
    parameter RES_W  = 128
)(
    input  wire               clk_a,
    input  wire               clk_p,
    input  wire               rst_n,        // 异步低有效

    // 应用域入口命令
    input  wire               app_valid,
    output wire               app_ready,
    input  wire [CMD_W-1:0]   app_cmd,

    // 主机响应（应用域，背压）
    output wire               rsp_valid,
    input  wire               rsp_ready,
    output wire [RSP_W-1:0]   rsp,

    // 结付域入口命令
    input  wire               pay_valid,
    output wire               pay_ready,
    input  wire [PAY_W-1:0]   pay_cmd,

    // 硬不变量观察点（locked+paid<=quota，逐拍成立）
    output wire               invariant_ok
);
    wire arst_n, prst_n;

    fg_reset_sync u_rst_a (.clk(clk_a), .rst_async_n(rst_n), .rst_n(arst_n));
    fg_reset_sync u_rst_p (.clk(clk_p), .rst_async_n(rst_n), .rst_n(prst_n));

    // ---- 通知 FIFO：aclk -> pclk -------------------------------------------
    wire              notice_full, notice_empty;
    wire              notice_wr_en, notice_rd_en;
    wire [NOTE_W-1:0] notice_wr_data, notice_rd_data;

    fg_afifo #(.WIDTH(NOTE_W), .DEPTH(`FG_CDC_DEPTH), .AW(4)) u_fifo_notice (
        .wclk(clk_a), .wrst_n(arst_n),
        .wr_en(notice_wr_en), .wr_data(notice_wr_data), .full(notice_full),
        .rclk(clk_p), .rrst_n(prst_n),
        .rd_en(notice_rd_en), .rd_data(notice_rd_data), .empty(notice_empty)
    );

    // ---- 回执 FIFO：pclk -> aclk -------------------------------------------
    wire              result_full, result_empty;
    wire              result_wr_en, result_rd_en;
    wire [RES_W-1:0]  result_wr_data, result_rd_data;

    fg_afifo #(.WIDTH(RES_W), .DEPTH(`FG_CDC_DEPTH), .AW(4)) u_fifo_result (
        .wclk(clk_p), .wrst_n(prst_n),
        .wr_en(result_wr_en), .wr_data(result_wr_data), .full(result_full),
        .rclk(clk_a), .rrst_n(arst_n),
        .rd_en(result_rd_en), .rd_data(result_rd_data), .empty(result_empty)
    );

    // ---- 应用域核心 ---------------------------------------------------------
    fg_app_core #(.CMD_W(CMD_W), .RSP_W(RSP_W), .NOTE_W(NOTE_W), .RES_W(RES_W))
    u_app (
        .aclk(clk_a), .arst_n(arst_n),
        .cmd_valid(app_valid), .cmd_ready(app_ready), .cmd(app_cmd),
        .rsp_valid(rsp_valid), .rsp_ready(rsp_ready), .rsp(rsp),
        .n_wr_en(notice_wr_en), .n_wr_data(notice_wr_data), .n_full(notice_full),
        .r_empty(result_empty), .r_rd_en(result_rd_en), .r_rd_data(result_rd_data),
        .invariant_ok(invariant_ok)
    );

    // ---- 结付域代理 ---------------------------------------------------------
    fg_pay_agent #(.PAY_W(PAY_W), .NOTE_W(NOTE_W), .RES_W(RES_W))
    u_pay (
        .pclk(clk_p), .prst_n(prst_n),
        .pay_valid(pay_valid), .pay_ready(pay_ready), .pay(pay_cmd),
        .n_empty(notice_empty), .n_rd_en(notice_rd_en), .n_rd_data(notice_rd_data),
        .r_wr_en(result_wr_en), .r_wr_data(result_wr_data), .r_full(result_full)
    );
endmodule
