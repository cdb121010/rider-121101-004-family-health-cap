//==============================================================================
// fg_sfifo.v  单时钟首字直通(First-Word-Fall-Through) FIFO
// 主机响应通道使用：empty 有效时 rd_data 已呈现队首，
// 主机停读时完整背压，任何已产生的授权/查询响应都不会丢失。
// 读指针始终指向队首，分布式 RAM 组合读出，无同槽读写冒险。
//==============================================================================
`timescale 1ns/1ps
module fg_sfifo #(
    parameter WIDTH = 32,
    parameter DEPTH = 16,            // 必须为 2 的幂
    parameter AW    = 4
)(
    input  wire             clk,
    input  wire             rst_n,
    input  wire             wr_en,
    input  wire [WIDTH-1:0] wr_data,
    output wire             full,
    input  wire             rd_en,
    output wire [WIDTH-1:0] rd_data,
    output wire             empty,
    output wire [AW:0]      count
);
    reg [WIDTH-1:0] mem [0:DEPTH-1];
    reg [AW:0]      wptr, rptr;

    wire do_wr = wr_en && !full;
    wire do_rd = rd_en && !empty;

    assign full    = (wptr[AW] != rptr[AW]) &&
                     (wptr[AW-1:0] == rptr[AW-1:0]);
    assign empty   = (wptr == rptr);
    assign count   = wptr - rptr;
    assign rd_data = mem[rptr[AW-1:0]];   // 首字直通

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            wptr <= 0;
            rptr <= 0;
        end else begin
            if (do_wr) begin
                mem[wptr[AW-1:0]] <= wr_data;
                wptr <= wptr + 1'b1;
            end
            if (do_rd)
                rptr <= rptr + 1'b1;
        end
    end
endmodule
