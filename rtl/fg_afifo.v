//==============================================================================
// fg_afifo.v  双时钟异步 FIFO（Gray 码指针 + 双触发同步）
// 标准可综合结构（Cummings 风格）：写域在 wclk，读域在 rclk；深度为 2 的幂。
// 满/空标志为时序寄存器，由本域 Gray 指针与跨域同步后的对端 Gray 指针比较
// 产生，避免组合逻辑环。用于应用域<->结付域之间的通知与回执传递。
//==============================================================================
`timescale 1ns/1ps
module fg_afifo #(
    parameter WIDTH = 32,
    parameter DEPTH = 16,           // 必须为 2 的幂
    parameter AW    = 4             // log2(DEPTH)
)(
    // 写域
    input  wire             wclk,
    input  wire             wrst_n,
    input  wire             wr_en,
    input  wire [WIDTH-1:0] wr_data,
    output reg              full,
    // 读域
    input  wire             rclk,
    input  wire             rrst_n,
    input  wire             rd_en,
    output wire [WIDTH-1:0] rd_data,
    output reg              empty
);
    // ---- 存储体 -------------------------------------------------------------
    reg [WIDTH-1:0] mem [0:DEPTH-1];

    // ---- 指针（二进制 + Gray），多一位作回绕标志 ----------------------------
    reg [AW:0] wbin,  wgray;
    reg [AW:0] rbin,  rgray;
    reg [AW:0] wq2_rgray, rq2_wgray;
    reg [AW:0] wq1_rgray, rq1_wgray;

    wire [AW:0] wbin_next  = wbin  + (wr_en & ~full);
    wire [AW:0] wgray_next = (wbin_next >> 1) ^ wbin_next;
    wire [AW:0] rbin_next  = rbin  + (rd_en & ~empty);
    wire [AW:0] rgray_next = (rbin_next >> 1) ^ rbin_next;

    // 满/空的“下一拍”判定值（纯组合，输入均为寄存器输出，无环）
    wire wfull_next = (wgray_next ==
                       {~wq2_rgray[AW:AW-1], wq2_rgray[AW-2:0]});
    wire rempty_next = (rgray_next == rq2_wgray);

    // ---- 写域指针与满标志 ---------------------------------------------------
    always @(posedge wclk or negedge wrst_n) begin
        if (!wrst_n) begin
            wbin  <= 0;
            wgray <= 0;
            full  <= 1'b0;
        end else begin
            wbin  <= wbin_next;
            wgray <= wgray_next;
            full  <= wfull_next;
        end
    end

    always @(posedge wclk) begin
        if (wr_en && !full)
            mem[wbin[AW-1:0]] <= wr_data;
    end

    // ---- 读域指针与空标志 ---------------------------------------------------
    always @(posedge rclk or negedge rrst_n) begin
        if (!rrst_n) begin
            rbin  <= 0;
            rgray <= 0;
            empty <= 1'b1;
        end else begin
            rbin  <= rbin_next;
            rgray <= rgray_next;
            empty <= rempty_next;
        end
    end

    assign rd_data = mem[rbin[AW-1:0]];

    // ---- 跨域指针双触发同步 -------------------------------------------------
    always @(posedge wclk or negedge wrst_n) begin
        if (!wrst_n) {wq2_rgray, wq1_rgray} <= 0;
        else         {wq2_rgray, wq1_rgray} <= {wq1_rgray, rgray};
    end

    always @(posedge rclk or negedge rrst_n) begin
        if (!rrst_n) {rq2_wgray, rq1_wgray} <= 0;
        else         {rq2_wgray, rq1_wgray} <= {rq1_wgray, wgray};
    end
endmodule
