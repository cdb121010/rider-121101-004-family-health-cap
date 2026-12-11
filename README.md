# 骑手家庭大病保障的多人申请与分项结付

新型就业形态服务权益终端的数字硬件工程。应用时钟域受理多服务点申请并维护家庭
年度额度，结付时钟域异步确认每项费用的实际结付或拒付，两域经 Gray 指针异步
FIFO 联动。

## 目录结构

| 路径 | 内容 |
|---|---|
| `rtl/fg_defs.vh` | 位宽、容量、命令与响应码全局定义 |
| `rtl/fg_reset_sync.v` | 异步断言、同步释放的各域复位同步器 |
| `rtl/fg_afifo.v` | 双时钟 Gray 指针异步 FIFO（满/空为时序寄存器，无组合环） |
| `rtl/fg_sfifo.v` | 主机响应通道首字直通同步 FIFO（完整背压） |
| `rtl/fg_app_core.v` | 应用域核心：家庭表、成员关系代际、八项未结槽位、历史、额度记账与查询 |
| `rtl/fg_pay_agent.v` | 结付域代理：授权镜像、两次部分结付上限、超付/拒付决策 |
| `rtl/fg_family_guard.v` | 双时钟域顶层，连接两片异步 FIFO 与复位同步器 |
| `tb/fg_family_guard_tb.v` | 自校验测试台：软件记分牌 + 逐拍硬不变量监控 + 响应队列 |
| `tests/scenario*.cfg` | 可改写合成资料（额度/关系代际/结付顺序可变） |
| `fixture/`、`samples/` | 原有中性事件 ROM 与合成来件（保持不变） |

## 核心机制

- **入口校验**：家庭令牌、被保障成员、服务年度、重复授权逐项核对。
- **额度预约**：授权接纳即锁定（locked）额度；只有结付域实际接受的部分才转为
  已结付（paid）。任意观察点满足硬不变量 `locked + paid <= quota`，且
  `locked == Σ 活动槽位(授权额 − 已付额)`，由 `invariant_ok` 组合输出逐拍指示。
- **并发保护**：两名家属同时申请时按剩余可付额度预约，超额申请在入口明确暂缓
  （`RSP_HELD_QUOTA`），不占用任何槽位。
- **授权稳定**：已对外授权不被后续关系更新或额度变化缩减；撤回/拒付只释放对应
  未结付余额。
- **关系代际快照**：每项申请保存接纳时的成员关系代际；旧申请按提交时代际核对，
  新申请使用更新后的关系。
- **部分结付**：每项授权最多两次部分结付，累计不得超过原授权，超付/第三次被拒。
- **更正**：必须引用原申请编号与费用项；已付项目不可被新费用覆盖。
- **八项上限**：未结项目恰好八项，第九项在入口以 `RSP_HELD_FULL` 暂缓；未结
  报告最多返回八项。
- **主机查询**：成员申请状态流（未结槽位 + 终结历史）、家庭剩余额度、未结报告。
- **背压与复位**：主机停读时响应在 FIFO 中保留不丢；异步复位后两域同步恢复。

## 运行

环境需 Icarus Verilog 11.0、Yosys 0.23 和 POSIX shell。

```sh
sh run.sh sim             # 产品级自校验仿真（55 项检查 + 逐拍不变量）
sh run.sh synth           # 综合顶层：无锁存器、无逻辑环、层级检查、写网表 JSON
sh run.sh replay normal   # 原有中性事件 ROM 重放
sh run.sh replay boundary
sh run.sh synth-fixture   # 仅综合输入 ROM，检查工具入口
```

`sh run.sh synth <顶层> <Verilog 源文件...>` 可综合其他层级。波形输出在
`build/fg_sim.vcd`，综合日志在 `build/synth.log`，网表在 `build/netlist.json`。

## 改写复验

编辑 `tests/scenario.cfg`（或 `scenario_boundary.cfg`）中的家庭额度、成员代际、
申请金额与结付顺序，对照调整 `tb/fg_family_guard_tb.v` 主序列后重跑 `sh run.sh sim`
与 `sh run.sh synth`。测试台的软件记分牌会独立核算每个家庭的 locked/paid/quota，
与 DUT 的硬不变量输出双向核对。
