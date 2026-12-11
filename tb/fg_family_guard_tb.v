//==============================================================================
// fg_family_guard_tb.v  双时钟域自校验测试台
//
// 设计要点：独立响应监控器在每个 (rsp_valid & rsp_ready) 上升沿把响应压入
// 软件队列，检查任务只从队列取头部 —— 命令节奏与响应捕获完全解耦，杜绝
// 时钟沿竞争。两个发送任务在沿间用 NBA 驱动、握手成立即撤销。
//
// 覆盖：双家属并发预约、入口暂缓（额度/八项）、两次部分结付与超限、
// 部分结付后取消、关系代际快照与授权保留、更正与已付保护、拒付释放、
// 成员/家庭/未结报告查询、主机停读背压、复位恢复；逐拍硬不变量监控。
//==============================================================================
`timescale 1ns/1ps
`include "fg_defs.vh"
module fg_family_guard_tb;
    localparam CMD_W=144, RSP_W=192, PAY_W=128, NOTE_W=128, RES_W=128;

    reg clk_a=0, clk_p=0, rst_n=1;
    always #4 clk_a=~clk_a;
    always #7 clk_p=~clk_p;

    reg                app_valid=0;
    wire               app_ready;
    reg  [CMD_W-1:0]   app_cmd=0;
    wire               rsp_valid;
    reg                rsp_ready=1;   // 主机可读，停读测试时拉低
    wire [RSP_W-1:0]   rsp;
    reg                pay_valid=0;
    wire               pay_ready;
    reg  [PAY_W-1:0]   pay_cmd=0;
    wire               invariant_ok;

    integer errors=0, checks=0;

    fg_family_guard #(.CMD_W(CMD_W),.RSP_W(RSP_W),.PAY_W(PAY_W),
                      .NOTE_W(NOTE_W),.RES_W(RES_W)) dut (
        .clk_a(clk_a),.clk_p(clk_p),.rst_n(rst_n),
        .app_valid(app_valid),.app_ready(app_ready),.app_cmd(app_cmd),
        .rsp_valid(rsp_valid),.rsp_ready(rsp_ready),.rsp(rsp),
        .pay_valid(pay_valid),.pay_ready(pay_ready),.pay_cmd(pay_cmd),
        .invariant_ok(invariant_ok)
    );
    // 主机可读由 rsp_ready 寄存器控制；停读测试拉低即可背压

    // ---- 响应字段拆解 -------------------------------------------------------
    wire [7:0]  r_code = rsp[7:0];
    wire [7:0]  r_fl   = rsp[15:8];
    wire [7:0]  r_fam  = rsp[23:16];
    wire [7:0]  r_mem  = rsp[31:24];
    wire [7:0]  r_year = rsp[39:32];
    wire [7:0]  r_fee  = rsp[47:40];
    wire [7:0]  r_gen  = rsp[55:48];
    wire [63:0] r_key  = rsp[119:56];
    wire [23:0] r_amt  = rsp[143:120];
    wire [23:0] r_amt2 = rsp[167:144];
    wire [23:0] r_amt3 = rsp[191:168];

    // ---- 响应监控队列（深度足够容纳一次测试全部响应）-----------------------
    localparam QN=128;
    reg [7:0]  q_code[0:QN-1];
    reg [7:0]  q_fam [0:QN-1];
    reg [7:0]  q_mem [0:QN-1];
    reg [63:0] q_key [0:QN-1];
    reg [23:0] q_amt [0:QN-1];
    reg [23:0] q_amt2[0:QN-1];
    reg [23:0] q_amt3[0:QN-1];
    integer q_head=0, q_tail=0;

    integer qi;
    initial for (qi=0; qi<QN; qi=qi+1) q_code[qi]=8'hFF;

    // 监控器：FWFT 每个响应字恰在一个 (valid&ready) 周期有效，故每握手沿
    // 入队一条。用阻塞赋值在该沿立即捕获当前组合输出，避免 NBA 读到下一字。
    always @(posedge clk_a) begin
        if (rst_n && rsp_valid && rsp_ready) begin
            q_code[q_tail] = r_code; q_fam[q_tail] = r_fam;
            q_mem[q_tail]  = r_mem;  q_key[q_tail] = r_key;
            q_amt[q_tail]  = r_amt;  q_amt2[q_tail] = r_amt2;
            q_amt3[q_tail] = r_amt3;
            q_tail = q_tail+1;
        end
    end

    // 等待队首入队；监控器用阻塞赋值，条件解除当拍数据已可读
    task do_read;
        integer guard;
        begin
            guard=0;
            while (q_tail==q_head && guard<100000) begin
                @(posedge clk_a); guard=guard+1;
            end
            #1;
            if (guard>=100000) begin $display("FAIL 等待响应超时"); errors=errors+1; end
        end
    endtask

    task expect_rsp;
        input [7:0] expect_code;
        begin
            do_read;
            checks=checks+1;
            if (q_code[q_head] !== expect_code) begin
                $display("FAIL [%0t] 期望响应=%0d 实际=%0d key=%0d (head=%0d)",
                         $time, expect_code, q_code[q_head], q_key[q_head], q_head);
                errors=errors+1;
            end else begin
                $display("ok   [%0t] 响应=%0d key=%0d a=%0d b=%0d c=%0d",
                         $time, q_code[q_head], q_key[q_head],
                         q_amt[q_head], q_amt2[q_head], q_amt3[q_head]);
            end
            q_head=q_head+1;
        end
    endtask

    integer stream_cnt;
    task drain_stream;
        input [7:0] end_code;
        begin
            stream_cnt=0;
            forever begin
                do_read;
                if (q_code[q_head]==end_code) begin
                    q_head=q_head+1; disable drain_stream;
                end
                stream_cnt=stream_cnt+1;
                q_head=q_head+1;
            end
        end
    endtask

    // ---- 软件参考记分牌 -----------------------------------------------------
    reg [24:0] sb_quota[0:15], sb_lock[0:15], sb_paid[0:15];
    reg        sb_fvalid[0:15];
    reg [63:0] sb_key[0:31];
    reg        sb_used[0:31];
    reg [7:0]  sb_kfam[0:31];
    reg [24:0] sb_kauth[0:31], sb_kpaid[0:31];
    reg [2:0]  sb_kstate[0:31];

    integer si;
    initial begin
        for (si=0;si<16;si=si+1) begin
            sb_quota[si]=0; sb_lock[si]=0; sb_paid[si]=0; sb_fvalid[si]=1'b0;
        end
        for (si=0;si<32;si=si+1) begin
            sb_used[si]=1'b0; sb_key[si]=0; sb_kfam[si]=0;
            sb_kauth[si]=0; sb_kpaid[si]=0; sb_kstate[si]=`ST_CANCELLED;
        end
    end

    function [7:0] key_find;
        input [63:0] key; integer jf;
        begin
            key_find=8'hFF;
            for (jf=0;jf<32;jf=jf+1)
                if (sb_used[jf] && sb_key[jf]==key) key_find=jf[7:0];
        end
    endfunction

    task sb_apply;
        input [7:0] fam; input [63:0] key; input [23:0] amt;
        integer sa;
        begin
            sa=-1;
            for (si=0;si<32;si=si+1) if (!sb_used[si] && sa==-1) sa=si;
            sb_used[sa]=1'b1; sb_key[sa]=key; sb_kfam[sa]=fam;
            sb_kauth[sa]={1'b0,amt}; sb_kpaid[sa]=0;
            sb_kstate[sa]=`ST_ACTIVE;
            sb_lock[fam]=sb_lock[fam]+{1'b0,amt};
        end
    endtask

    task sb_settle;
        input [63:0] key; input [23:0] amt; integer ss;
        begin
            ss=key_find(key);
            sb_lock[sb_kfam[ss]]=sb_lock[sb_kfam[ss]]-{1'b0,amt};
            sb_paid[sb_kfam[ss]]=sb_paid[sb_kfam[ss]]+{1'b0,amt};
            sb_kpaid[ss]=sb_kpaid[ss]+{1'b0,amt};
            sb_kstate[ss]=(sb_kpaid[ss]==sb_kauth[ss])?`ST_FULL_SETTLE:`ST_PARTIAL;
        end
    endtask

    task sb_release;
        input [63:0] key; integer sr; reg [24:0] remr;
        begin
            sr=key_find(key);
            remr=sb_kauth[sr]-sb_kpaid[sr];
            sb_lock[sb_kfam[sr]]=sb_lock[sb_kfam[sr]]-remr;
            sb_kstate[sr]=(sb_kpaid[sr]!=0)?`ST_PART_CANCEL:`ST_CANCELLED;
        end
    endtask

    // ---- 逐拍硬不变量 + 记分牌一致性 ---------------------------------------
    integer f; reg [24:0] sb_commit;
    always @(posedge clk_a) begin
        if (rst_n) begin
            #1;
            if (invariant_ok !== 1'b1) begin
                $display("FAIL [%0t] DUT 硬不变量破坏",$time); errors=errors+1;
            end
            for (f=0;f<16;f=f+1) if (sb_fvalid[f]) begin
                sb_commit=sb_lock[f]+sb_paid[f];
                if (sb_commit>sb_quota[f]) begin
                    $display("FAIL [%0t] 记分牌不变量破坏 fam=%0d",$time,f);
                    errors=errors+1;
                end
            end
        end
    end

    // ---- 发送任务（沿间 NBA 驱动；检测到握手的同一沿立即撤销）--------------
    task send_app;
        input [7:0] op; input [7:0] fl; input [7:0] fam; input [7:0] mem;
        input [7:0] yr; input [7:0] fee; input [7:0] gen;
        input [63:0] key; input [23:0] amt;
        begin
            app_cmd <= {amt,key,gen,fee,yr,mem,fam,fl,op};
            app_valid <= 1'b1;
            @(posedge clk_a);
            while (app_ready !== 1'b1) @(posedge clk_a);
            // 当前沿已握手：NBA 撤销在下一沿生效，配合 DUT 的单拍 cmd_ready
            app_valid <= 1'b0; app_cmd <= 0;
            @(posedge clk_a);
        end
    endtask

    task wait_notice;
        integer g;
        begin
            g=0;
            while (dut.u_fifo_notice.empty !== 1'b1 && g<100) begin
                @(posedge clk_p); g=g+1;
            end
            @(posedge clk_p); @(posedge clk_p);
        end
    endtask

    task send_pay;
        input [7:0] fl; input [7:0] fam; input [7:0] mem; input [7:0] fee;
        input [63:0] key; input [23:0] amt;
        begin
            pay_cmd <= {amt,key,fee,mem,fam,fl,8'd4};
            pay_valid <= 1'b1;
            @(posedge clk_p);
            while (pay_ready !== 1'b1) @(posedge clk_p);
            pay_valid <= 1'b0; pay_cmd <= 0;
        end
    endtask

    // ======================================================================
    integer n;
    initial begin
        $dumpfile("build/fg_sim.vcd"); $dumpvars(0,fg_family_guard_tb);

        // ---- 复位 ----
        rst_n=0; repeat(5) @(posedge clk_a); rst_n=1; repeat(3) @(posedge clk_a);
        if (!invariant_ok) begin $display("FAIL 复位后不变量不为真"); errors++; end

        // ---- 配置家庭9 额度1000 年度5；成员1/2 代际1 ----
        send_app(`CMD_FAM_QUOTA,0,9,0,5,0,0,64'd0,24'd1000); expect_rsp(`RSP_OK);
        sb_fvalid[9]=1'b1; sb_quota[9]=25'd1000;
        send_app(`CMD_REL_UPDATE,8'h01,9,1,0,0,1,64'd0,24'd0); expect_rsp(`RSP_OK);
        send_app(`CMD_REL_UPDATE,8'h01,9,2,0,0,1,64'd0,24'd0); expect_rsp(`RSP_OK);

        // ---- 入口校验 ----
        send_app(`CMD_APPLY,0,8,1,5,10,0,64'd1001,24'd100); expect_rsp(`RSP_ERR_BADTOKEN);
        send_app(`CMD_APPLY,0,9,3,5,10,0,64'd1002,24'd100); expect_rsp(`RSP_ERR_MEMBER);
        send_app(`CMD_APPLY,0,9,1,6,10,0,64'd1003,24'd100); expect_rsp(`RSP_ERR_YEAR);

        // ---- 双家属并发 600+400=1000 ----
        send_app(`CMD_APPLY,0,9,1,5,10,0,64'd91,24'd600); expect_rsp(`RSP_OK_AUTH); sb_apply(9,64'd91,24'd600);
        send_app(`CMD_APPLY,0,9,2,5,11,0,64'd92,24'd400); expect_rsp(`RSP_OK_AUTH); sb_apply(9,64'd92,24'd400);
        send_app(`CMD_APPLY,0,9,1,5,12,0,64'd93,24'd1);   expect_rsp(`RSP_HELD_QUOTA);

        send_app(`CMD_QFAM,0,9,0,0,0,0,64'd0,24'd0); expect_rsp(`RSP_OK);
        if (q_amt[q_head-1]!==24'd1000 || q_amt2[q_head-1]!==24'd0 || q_amt3[q_head-1]!==24'd0)
            begin $display("FAIL 家庭查询 a/b/c=%0d/%0d/%0d",q_amt[q_head-1],q_amt2[q_head-1],q_amt3[q_head-1]);errors++;end
        else checks++;

        send_app(`CMD_APPLY,0,9,1,5,10,0,64'd91,24'd600); expect_rsp(`RSP_ERR_DUP);

        // ---- 两次部分结付 ----
        wait_notice;
        send_pay(`PAY_SETTLE,9,1,10,64'd91,24'd250); expect_rsp(`RSP_SETTLED); sb_settle(64'd91,24'd250);
        send_pay(`PAY_SETTLE,9,1,10,64'd91,24'd350); expect_rsp(`RSP_SETTLED); sb_settle(64'd91,24'd350);
        send_pay(`PAY_SETTLE,9,1,10,64'd91,24'd1);   expect_rsp(`RSP_ERR_NOTFOUND);
        send_pay(`PAY_SETTLE,9,2,11,64'd92,24'd401); expect_rsp(`RSP_ERR_OVERPAY);

        // ---- 部分结付后取消 ----
        send_pay(`PAY_SETTLE,9,2,11,64'd92,24'd100); expect_rsp(`RSP_SETTLED); sb_settle(64'd92,24'd100);
        send_app(`CMD_QFAM,0,9,0,0,0,0,64'd0,24'd0); expect_rsp(`RSP_OK);
        if (q_amt[q_head-1]!==24'd300 || q_amt2[q_head-1]!==24'd700)
            begin $display("FAIL 部分结付后查询");errors++;end else checks++;

        send_app(`CMD_CANCEL,0,9,2,5,11,0,64'd92,24'd0); expect_rsp(`RSP_RELEASED);
        if (q_amt[q_head-1]!==24'd100 || q_amt2[q_head-1]!==24'd300)
            begin $display("FAIL 撤回 已付/释放=%0d/%0d",q_amt[q_head-1],q_amt2[q_head-1]);errors++;end
        else checks++;
        sb_release(64'd92);

        send_app(`CMD_QFAM,0,9,0,0,0,0,64'd0,24'd0); expect_rsp(`RSP_OK);
        if (q_amt[q_head-1]!==24'd0 || q_amt2[q_head-1]!==24'd700 || q_amt3[q_head-1]!==24'd300)
            begin $display("FAIL 撤回后查询");errors++;end else checks++;
        send_app(`CMD_CANCEL,0,9,2,5,11,0,64'd92,24'd0); expect_rsp(`RSP_ERR_PAID);

        // ---- 关系代际快照：旧授权不被抹去 ----
        send_app(`CMD_APPLY,0,9,1,5,13,0,64'd94,24'd300); expect_rsp(`RSP_OK_AUTH); sb_apply(9,64'd94,24'd300);
        send_app(`CMD_REL_UPDATE,8'h01,9,1,0,0,2,64'd0,24'd0); expect_rsp(`RSP_OK);
        wait_notice;
        send_pay(`PAY_SETTLE,9,1,13,64'd94,24'd300); expect_rsp(`RSP_SETTLED); sb_settle(64'd94,24'd300);
        send_app(`CMD_REL_UPDATE,8'h00,9,1,0,0,2,64'd0,24'd0); expect_rsp(`RSP_OK);
        send_app(`CMD_APPLY,0,9,1,5,14,0,64'd95,24'd50); expect_rsp(`RSP_ERR_MEMBER);

        // ---- 更正与已付保护 ----
        // 此时已付1000、可用0；先合法上调年度额度（不低于已承诺额）以续测
        send_app(`CMD_FAM_QUOTA,0,9,0,5,0,0,64'd0,24'd2000); expect_rsp(`RSP_OK);
        sb_quota[9]=25'd2000;
        send_app(`CMD_REL_UPDATE,8'h01,9,2,0,0,2,64'd0,24'd0); expect_rsp(`RSP_OK);
        send_app(`CMD_APPLY,0,9,2,5,20,0,64'd96,24'd200); expect_rsp(`RSP_OK_AUTH); sb_apply(9,64'd96,24'd200);
        send_app(`CMD_CORRECT,0,9,2,5,21,0,64'd96,24'd150); expect_rsp(`RSP_ERR_NOTFOUND);
        wait_notice;
        send_pay(`PAY_SETTLE,9,2,20,64'd96,24'd50); expect_rsp(`RSP_SETTLED); sb_settle(64'd96,24'd50);
        send_app(`CMD_CORRECT,0,9,2,5,20,0,64'd96,24'd150); expect_rsp(`RSP_ERR_PAID);
        send_app(`CMD_APPLY,0,9,2,5,22,0,64'd97,24'd200); expect_rsp(`RSP_OK_AUTH); sb_apply(9,64'd97,24'd200);
        send_app(`CMD_CORRECT,0,9,2,5,22,0,64'd97,24'd120); expect_rsp(`RSP_OK);
        sb_lock[9]=sb_lock[9]-25'd80; sb_kauth[key_find(64'd97)]=25'd120;

        // ---- 拒付释放 ----
        wait_notice;
        send_pay(`PAY_REJECT,9,2,22,64'd97,24'd0); expect_rsp(`RSP_REJECTED); sb_release(64'd97);

        // ---- 八项槽位上限（当前仅键96 未结，再补 7 项到 8，第9项暂缓）----
        for (n=0;n<7;n=n+1) begin
            send_app(`CMD_APPLY,0,9,2,5,30+n[7:0],0,64'd200+n,24'd20);
            expect_rsp(`RSP_OK_AUTH); sb_apply(9,64'd200+n,24'd20);
        end
        send_app(`CMD_APPLY,0,9,2,5,40,0,64'd300,24'd10); expect_rsp(`RSP_HELD_FULL);

        // ---- 查询：成员状态流 ----
        send_app(`CMD_QMEM,0,9,2,0,0,0,64'd0,24'd0);
        drain_stream(`RSP_RPT_END);
        $display("ok   成员2 流式条目=%0d", stream_cnt);
        if (stream_cnt<1) begin $display("FAIL 成员查询无条目"); errors++; end else checks++;

        // ---- 未结报告（恰八项）----
        send_app(`CMD_REPORT,0,9,0,0,0,0,64'd0,24'd0);
        drain_stream(`RSP_RPT_END);
        $display("ok   未结报告条目=%0d (期望8)", stream_cnt);
        if (stream_cnt!==8) begin $display("FAIL 未结报告=%0d",stream_cnt); errors++; end else checks++;

        // ---- 主机停读背压：拉低 ready，响应须在 FIFO 中保留不丢 ----
        rsp_ready=0;
        send_app(`CMD_QFAM,0,9,0,0,0,0,64'd0,24'd0);
        repeat (6) @(posedge clk_a);
        if (rsp_valid!==1'b1) begin $display("FAIL 停读期间响应未保留");errors++;end
        else checks++;
        rsp_ready=1;   // 恢复读取，监控器随后入队
        expect_rsp(`RSP_OK);

        // ---- 复位恢复 ----
        rst_n=0; repeat(6) @(posedge clk_a); rst_n=1; repeat(4) @(posedge clk_a);
        if (!invariant_ok) begin $display("FAIL 恢复后不变量不为真");errors++;end else checks++;
        q_head=0; q_tail=0;   // 清空监控队列（响应 FIFO 已随复位清空）
        send_app(`CMD_CANCEL,0,9,2,5,30,0,64'd200,24'd0); expect_rsp(`RSP_ERR_NOTFOUND);
        send_app(`CMD_FAM_QUOTA,0,9,0,5,0,0,64'd0,24'd500); expect_rsp(`RSP_OK);
        send_app(`CMD_REL_UPDATE,8'h01,9,2,0,0,3,64'd0,24'd0); expect_rsp(`RSP_OK);
        send_app(`CMD_APPLY,0,9,2,5,50,0,64'd400,24'd120); expect_rsp(`RSP_OK_AUTH);

        $display("========================================");
        if (errors==0) $display("PASS  全部检查通过 checks=%0d",checks);
        else           $display("FAIL  错误 %0d 个, checks=%0d",errors,checks);
        $display("========================================");
        $finish;
    end

    initial begin #2000000; $display("FAIL 测试超时"); $finish_and_return(1); end
endmodule
