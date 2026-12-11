//==============================================================================
// fg_defs.vh  家庭大病保障联动引擎 —— 全局宽度与编码定义
// 所有模块统一引用；宽度均为可综合参数化配置。
//==============================================================================
`ifndef FG_DEFS_VH
`define FG_DEFS_VH

// ---- 数据宽度（协议：家庭年度额度为 24 位无符号数）-------------------------
`define FG_AMT_W     24       // 金额/额度位宽
`define FG_FAM_W     8        // 家庭编号位宽（最多 256 个家庭）
`define FG_MEM_W     8        // 成员编号位宽（每家庭最多 256 名成员）
`define FG_YEAR_W    8        // 服务年度位宽
`define FG_GEN_W     8        // 代际（关系版本）位宽
`define FG_FEE_W     8        // 费用项编号位宽
`define FG_KEY_W     64       // 申请/项目编号位宽
`define FG_CODE_W    8        // 响应码位宽

// ---- 表容量 -----------------------------------------------------------------
`define FG_FAM_N     16       // 家庭表条目数
`define FG_MEM_N     32       // 成员表条目数（全局索引）
`define FG_SLOT_N    8        // 未结项目槽位数（协议：未结项目八项）
`define FG_HIST_N    32       // 已结/终结项目历史深度（环形覆盖）
`define FG_RSP_DEPTH 16       // 主机响应 FIFO 深度
`define FG_CDC_DEPTH 16       // 跨时钟域异步 FIFO 深度

// ---- 入口命令类型 -----------------------------------------------------------
`define CMD_REL_UPDATE  8'd1  // 家属关系版本更新
`define CMD_APPLY       8'd2  // 家庭申请（A=家庭）
`define CMD_AUTH_NOTE   8'd3  // 授权确认（外部时钟域回执保留编码）
`define CMD_PAY         8'd4  // 部分结付或拒付（结付时钟域入口）
`define CMD_QFAM        8'd5  // 查询家庭剩余额度
`define CMD_CANCEL      8'd6  // 撤回未结余额
`define CMD_PAUSE       8'd7  // 主机停读/恢复
`define CMD_QMEM        8'd8  // 查询成员名下申请状态
`define CMD_REPORT      8'd9  // 读未结项目报告（最多八项）
`define CMD_FAM_QUOTA   8'd10 // 家庭年度额度配置/改写
`define CMD_CORRECT     8'd11 // 更正原申请费用项

// ---- 结付域子命令（CMD_PAY 的 flags）---------------------------------------
`define PAY_SETTLE      4'd1  // 实际结付（带本次金额）
`define PAY_REJECT      4'd2  // 拒付
`define PAY_MAX_PARTS   8'd2  // 每项授权最多两次部分结付

// ---- 响应码 -----------------------------------------------------------------
`define RSP_OK              8'd0   // 通用成功
`define RSP_OK_AUTH         8'd1   // 授权已接纳并锁定额度
`define RSP_HELD_FULL       8'd2   // 入口暂缓：未结项目已达八项
`define RSP_HELD_QUOTA      8'd3   // 入口暂缓：家庭可付额度不足
`define RSP_ERR_BADTOKEN    8'd4   // 家庭令牌不匹配
`define RSP_ERR_MEMBER      8'd5   // 成员未登记/不属于该家庭
`define RSP_ERR_YEAR        8'd6   // 服务年度与家庭配置不符
`define RSP_ERR_DUP         8'd7   // 项目编号重复授权
`define RSP_ERR_NOTFOUND    8'd8   // 原申请/费用项不存在
`define RSP_ERR_PAID        8'd9   // 已结付项目不可更正/撤回
`define RSP_ERR_OVERPAY     8'd10  // 累计结付超过原授权
`define RSP_ERR_STATE       8'd11  // 项目当前状态不接受该事件
`define RSP_ERR_PARTS       8'd12  // 超过两次部分结付
`define RSP_RPT_END         8'd13  // 成员/报告流式读取结束
`define RSP_SETTLED         8'd14  // 结付回执已入账
`define RSP_REJECTED        8'd15  // 拒付回执已入账
`define RSP_RELEASED        8'd16  // 撤回/拒付释放金额通知
`define RSP_PAUSED          8'd17  // 主机停读/恢复应答

// ---- 历史/项目状态（终结后写入历史 RAM）------------------------------------
`define ST_ACTIVE       3'd0  // 等待结付（未结）
`define ST_PARTIAL      3'd1  // 已部分结付，仍有未结余额
`define ST_FULL_SETTLE  3'd2  // 全额结付终结
`define ST_PART_CANCEL  3'd3  // 部分结付后撤回余额
`define ST_REJECTED     3'd4  // 拒付终结（未结付）
`define ST_CANCELLED    3'd5  // 整项撤回（未结付）

// ---- 应用域 -> 结付域 通知类型 ----------------------------------------------
`define NOTE_AUTH    2'd0     // 新授权
`define NOTE_CANCEL  2'd1     // 撤回（未结余额关闭）
`define NOTE_CORRECT 2'd2     // 授权金额更正

// ---- 结付域 -> 应用域 回执类型 ----------------------------------------------
`define RES_SETTLE 2'd0
`define RES_REJECT 2'd1
`define RES_ERROR  2'd2

`endif
