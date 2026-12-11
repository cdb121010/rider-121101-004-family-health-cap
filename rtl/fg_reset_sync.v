//==============================================================================
// fg_reset_sync.v  异步断言、同步释放的复位同步器
// 每个时钟域各自例化一份，保证域内所有触发器在同一拍离开复位。
//==============================================================================
`timescale 1ns/1ps
module fg_reset_sync #(
    parameter STAGES = 3
)(
    input  wire clk,          // 本域时钟
    input  wire rst_async_n,  // 外部异步低有效复位
    output wire rst_n         // 本域同步释放后的低有效复位
);
    (* ASYNC_REG = "TRUE" *) reg [STAGES-1:0] sync_q;

    always @(posedge clk or negedge rst_async_n) begin
        if (!rst_async_n)
            sync_q <= {STAGES{1'b0}};
        else
            sync_q <= {sync_q[STAGES-2:0], 1'b1};
    end

    assign rst_n = sync_q[STAGES-1];
endmodule
