# 2vm-claude（Plan C-NAT 双 VM 透明网关隔离模板）

面向 Windows 11 宿主机的 **VMware Workstation Pro + Alpine Linux TProxy 透明网关 + 纯内部 LAN Segment + 干净 Ubuntu 24.04 LTS 工作机** 双机隔离方案（**完全脱敏可复用模板**），配套冷启动安全门禁、实时体检、异常状态清理、热挂只读共享、零外网浏览器本地审计与只读 Git 基线校验工具链。

> **重要提示（占位符默认值）**：本模板仓库不包含任何真实节点信息、凭据或虚拟机磁盘。模板默认写入了无害占位符（入口 `93.184.216.34:8443` / `proxy.example.com`、出口 `93.184.216.35`、参考地区 `US` / `America/New_York` / `en-US`、物理网卡 `WLAN`）。**首次部署前请务必按你自己的实际节点地区、时区、协议和宿主机网卡进行适配**（可全程交给 AI Agent 自动完成）。

---

## 交给 AI Agent 自动部署 / 快速恢复

解压或克隆本仓库后，直接把下面这段话发给任意 AI Coding Agent（Antigravity / Codex / Claude Code 等），并附上你自己的节点非机密信息即可（全程仅 4 个极简人工检查点，其余由 Agent 分阶段自动执行、自检并汇报）：

```text
请严格按照本仓库根目录的 AGENT_DEPLOYMENT_PLAYBOOK.md，为我执行 2vm-claude（Plan C-NAT 双 VM 透明网关隔离架构）的自主部署/恢复：
1. 自动判定 Mode A（全新部署）或 Mode B（断点恢复）。
2. 根据我提供的具体节点地区、时区、语言、协议、入口/出口与宿主机物理网卡，同步适配网关配置、工作机系统和所有门禁校验脚本与离线测试（不要沿用模板占位默认值）。
3. 严格按 Stage 0 -> Stage 5 逐阶段推进：每完成一个阶段必须先跑完自检门禁再向我汇报；仅在指南标注的人工介入点暂停并给出精确指令。
```

---

## 核心隔离架构

```text
[Ubuntu 24.04 LTS 工作机 (C-NAT-Workstation)]
  - 单网卡 vmxnet3 仅接纯内部 LAN Segment (10.10.56.2/24, 禁 IPv6)
  - 默认网关 & 唯一 DNS = 10.10.56.1
  - 零代理软件、零 HTTP_PROXY、原厂 .deb Chrome + VMware SVGA3D 硬件加速
  - 默认禁剪贴板/拖拽/共享；支持按需只读热挂（自动拦截 .git/.env/.ssh/钩子）
                        |
          VMware 纯内部 LAN Segment（宿主机无对应网卡）
                        v
[Alpine Linux 3.24.4 透明网关 (C-NAT-Gateway)]
  - eth1 (LAN): 10.10.56.1/24 (纯内部 LAN Segment)
  - eth0 (WAN): VMware NAT VMnet8 (仅出站, Host Connection 关闭, 零端口转发)
  - net.ipv4.ip_forward = 0, FORWARD drop, 全栈禁 IPv6
  - 非 root 系统用户 _mihomo (仅 CAP_NET_ADMIN + CAP_NET_BIND_SERVICE)
  - 仅接管 IPv4 TCP TProxy + 隧道 DoH DNS; UDP/QUIC/STUN/外部 53/853 强制丢弃
  - nftables OUTPUT drop: eth0 仅放行 _mihomo 访问核准入口 IPv4:Port
  - 故障默认拒绝: 停防火墙先下线 eth0 再清规则，停代理瞬间断网
                        |
            VMware NAT (vmnat.exe, 不改 Windows 防火墙)
                        v
[Windows 11 宿主机物理网卡] ---> 上游代理节点 ---> 目标地区出口
```

---

## 核心文档与工具索引

| 路径 | 说明 |
| :--- | :--- |
| [AGENT_DEPLOYMENT_PLAYBOOK.md](AGENT_DEPLOYMENT_PLAYBOOK.md) | **AI Agent 自主部署、多地区适配、分阶段自检与汇报总手册（推荐入口）** |
| [tools/README.md](tools/README.md) | 日常启停、异常清理、热挂只读共享、入口 IP 轮换、实时体检、Chrome 审计与 Git 校验说明 |
| [gateway_bundle/](gateway_bundle/) | Alpine 网关离线部署包（`nftables`、OpenRC 故障闭锁服务、`mihomo` 配置模板、工具脚本） |
| [tools/test_cnat_gate.ps1](tools/test_cnat_gate.ps1) | 离线回归测试套件（无需开机、无需凭据即可验证所有安全门禁与策略边界） |

---

## 日常四大入口（在仓库根目录执行）

```powershell
# 1. 受控冷启动（含宿主机/VMX/网关隔离/三方出口/DNS/ICMP/声誉/时区全链路体检）
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\tools\start_cnat_checked.ps1

# 2. 标准优雅关机（先工作机、后网关）
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\tools\stop_cnat.ps1

# 3. 异常状态清理（启动超时或工作机 VMware Tools 失联时，确认后先硬停工作机再停网关并复核基线）
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\tools\cleanup_cnat_abnormal.ps1

# 4. 只读核对本机脚本与 Git 存档是否一致（不改本地文件）
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\tools\check_cnat_live.ps1 -GitOnly -VerifyRemoteOrigin
```

> **仓库不包含的大件与敏感文件**：虚拟机磁盘与快照（`vms/`）、OS 安装 ISO（`installers/`）、`gateway_bundle/bin/mihomo` 二进制（官方 `v1.19.34` Linux amd64，SHA-256 见 `.gitignore`）以及任何真实密码/凭据。

---

## 贡献者 / Contributors

- **Project Owner** — 架构方向、需求设计与实机验收
- **Antigravity (Google DeepMind / Gemini)** — 系统架构设计、双向氢脱敏与安全审计、零端口 Named Pipe 方案联调与安全代码审查
- **Codex (OpenAI / GPT)** — 核心模块实现、Win32 重叠 I/O 串口中继、自动化离线回归测试套件与盲测防御审计
