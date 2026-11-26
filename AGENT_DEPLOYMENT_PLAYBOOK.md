# 2vm-claude（Plan C-NAT）AI Agent 自主部署与分阶段自检指南

> **目标读者**：任意具备宿主机 PowerShell / 文件读写能力的 AI Coding Agent（如 Antigravity、Codex、Claude Code 等）。  
> **设计目标**：**人类最小化参与**（全程仅 4 个不可替代的人工检查点，累计人工操作 < 10 分钟），其余环境侦察、下载验签、多地区适配、VMX 加固、VMCI 自动化装机、门禁回归测试、快捷方式创建与验收汇报，**全部由 Agent 自主执行、自主检查、按阶段向用户汇报**。
>
> **模板占位符说明（必读）**：本模板仓库内置的 `gateway_bundle/` 与 `tools/` 脚本使用无害占位默认值（入口 `93.184.216.34:8443` / `proxy.example.com`、出口 `93.184.216.35`、可选本地禁旁路 DNS `198.51.100.53`、参考地区 `US` / `America/New_York` / `en_US.UTF-8` / `en-US`、物理网卡 `WLAN`）。**不要假设用户节点是美国或美东——Agent 必须根据用户提供的具体节点信息（或 Stage 3/4 实测出口地区与时区），同步适配仓库内全部相关文件并跑通离线测试。**

---

## 一、给用户的「一键派单 Prompt」（直接复制给 Agent）

```text
请严格按照本仓库根目录的 AGENT_DEPLOYMENT_PLAYBOOK.md，为我执行 2vm-claude（Plan C-NAT 双 VM 透明网关隔离架构）的自主部署/恢复。
执行要求：
1. 先执行 Stage 0 环境侦察，自动判断是「全新部署（Mode A）」还是「断点恢复（Mode B）」。
2. 不要沿用模板里的占位 IP 或美国默认地区——请根据我提供的具体节点信息（或网关连通后的实测出口地区/时区），同步适配网关配置、工作机时区/语言以及所有门禁校验脚本与离线测试。
3. 严守指南中的 7 条安全红线（不碰 Windows 防火墙、不关 HVCI/WSL2、不泄露密码、验收不访问目标业务域名）。
4. 严格按 Stage 0 -> Stage 5 逐阶段推进：每个阶段必须由你先完成本阶段的全部自检门禁，再用标准汇报模板向我汇报结果；只有在确实需要我介入（UAC/OS 安装向导/隐藏输入节点密码/打开本地审计页）时才暂停并给出精确的一句话指令。
```

---

## 二、Agent 必须遵守的 7 条硬红线（Hard Guardrails）

1. **零凭据落盘与回显**：客机密码（`CNAT_GW_PASS` / `CNAT_WORK_PASS`）、上游代理节点密码/密钥、订阅链接、API Key **严禁**写入任何脚本、Git 提交、日志、截图或聊天汇报正文。节点凭据必须由人类在网关内运行 `cnat-set-secret`（或本地交互式编辑器）隐藏录入。
2. **不改宿主机防火墙、不关 HVCI/WSL2**：隔离边界由 VMware NAT（`VMnet8` 无宿主机虚拟网卡、零入站映射）+ 纯内部 `LAN Segment` + Alpine 网关 `nftables`（`ip_forward=0`）保证。**禁止**手工修改 Windows Defender 防火墙规则或关闭 VBS/HVCI/WSL2。
3. **宿主机网络解耦**：绝不在宿主机开启全局 TUN/VPN；绝不让 VM 寄生在宿主机日常代理端口上。
4. **验收阶段禁碰目标业务域名**：自动化门禁与压测仅访问 [tools/start_cnat_checked.ps1](tools/start_cnat_checked.ps1) 中核准的中性端点（`1.1.1.1/cdn-cgi/trace`、`ifconfig.me`、`api.ipify.org`、`my.ippure.com`），绝不提前请求 Claude / Anthropic 域名。
5. **编码与换行符红线**：
   - 凡包含非 ASCII（中文）字符的 `.ps1` 脚本，**必须保存为 UTF-8 with BOM**（适配 Windows PowerShell 5.1）。
   - `gateway_bundle/` 与 `tools/cnat_browser_audit.html` 必须保持 **LF** 换行符（仓库 `.gitattributes` 已设 `* -text`，严禁覆盖为 CRLF，否则会破坏 SHA-256 策略哈希与 CSP 哈希）。
6. **最小化人类打扰**：凡可通过命令下载、哈希校验、脚本修改、VMCI（[tools/vmctl.ps1](tools/vmctl.ps1)）自动完成的工作，一律 Agent 自己完成；确需人类操作时，合并成清晰清单，人类完成后由 Agent 先跑门禁再继续。
7. **门禁不过绝不跳阶段**：每一阶段末尾的「自检门禁」必须真实执行并拿到命令行实证；任何失败必须原地修复或上报阻塞，严禁跳过或口头宣称通过。

---

## 三、人机分工总览（全程仅 4 个极简人工点）

| 阶段 | 阶段名称 | Agent 自主工作（约 90%） | 人类唯一介入点（最小化） | 过关门禁 |
| :--- | :--- | :--- | :--- | :--- |
| **Stage 0** | 侦察、下载验签与离线回归 | 侦察 OS/磁盘/网卡/路由/VMware、校验仓库、跑离线回归、自动下载公开大件并校验 SHA-256 | **介入 #0**：一次性确认本机网卡与节点非机密档案 | 宿主机满足条件 + `test_cnat_gate.ps1` 全绿 + 安装介质哈希通过 |
| **Stage 1** | 宿主机底座、多地区适配与 VMnet8 校准 | 导出防火墙基线、修复非管理员目录 ACL、按目标节点地区/协议同步适配 7 个文件与离线测试 | **介入 #1**：确认 VMware 安装 UAC 并在 Virtual Network Editor 核对 `VMnet8`（无宿主网卡、零转发） | `vmrun.exe` 可用 + 防火墙对比完成 + `Test-HostBoundary` 与离线测试全绿 |
| **Stage 2** | 双机建机、VMX 固化与系统安装 | 生成标准硬件/VMX 安全项（`vmxnet3`/`rtc.diffFromUTC=0`/3D 加速/PVN）、准备离线交付介质 | **介入 #2**：完成 Alpine 与 Ubuntu 桌面安装向导，并在本地会话注入临时客机密码环境变量 | `Test-VmxBoundary` 全绿 + 双机 `checkToolsState = running` |
| **Stage 3** | Alpine 网关自动化装配与闭锁校验 | 通过 VMCI 推送 `gateway_bundle/`、执行离线安装脚本、核验非 root 能力与 `nftables` 闭锁 | **介入 #3**：在 Alpine 控制台运行 `cnat-set-secret` 隐藏输入节点凭据 | `cnat-verify` 全绿 + 三大监听就绪 + 网关本机直连 `1.1.1.1` 被拒 |
| **Stage 4** | Ubuntu 工作机全自动配置 | **100% Agent 通过 VMCI 完成**：静态内网、禁 IPv6、按目标节点实测地区对齐时区与 Locale、装原生 `.deb` Chrome 与工具 | **无（0 人工）** | `check_workstation_browser.ps1` 资产全绿 + 透明出口与地区一致 |
| **Stage 5** | 全链路门禁、桌面三快捷方式与快照 | 跑受控冷启动门禁、实时深度体检、零逃逸压测、自动创建桌面 3 个快捷方式、布置本地 Chrome 审计页 | **介入 #4**：登录 Ubuntu 桌面在原生 Chrome 点开 `127.0.0.1` 审计页下载 JSON | 浏览器本地审计 `PASS (SVGA3D)` + 双机打 `Production-Ready` 快照 |
| **Stage 6** | 运维自愈与灾备速查 | 持续值守、处理 `open-vm-tools` 超时清理、入口 IP 协同轮换、Git 漂移核验 | 仅在日常双击桌面快捷方式或换入口时触发 | 随时可复跑 `-GitOnly` 与 `check_cnat_live.ps1` |

---

## 四、分阶段执行与自检协议（State Machine）

> **模式自动分流（Agent 在 Stage 0 自动判定）**：
> - **Mode A（全新宿主机从零部署）**：完整执行 Stage 0 → Stage 5。
> - **Mode B（灾备恢复 / 仅宿主机脚本损坏 / 已有干净 VM 磁盘）**：检测现有 VMware、`vms/*.vmx`、`gateway_bundle/bin/mihomo` 后，仅执行缺失或未通过自检的阶段，无需重建健康虚拟机。

---

### Stage 0：环境侦察、大件自取与仓库基线自检

#### 1. Agent 自动执行
1. 确认部署根目录 `<RepoRoot>`（如 `D:\2vm-claude` 或 `E:\2vm-claude`）及 Git 换行符保护：
   ```powershell
   git -C "<RepoRoot>" config core.autocrlf false
   git -C "<RepoRoot>" status --short
   ```
2. 执行宿主机环境侦察（只读）：
   - 检查可用磁盘空间（目标盘建议 ≥ 80 GB）；
   - 检查 HVCI / VBS 与 WSL2 状态（记录留档，绝不改动）；
   - 列出当前启用的物理网卡（`Get-NetAdapter -Physical | Where Status -eq Up`）与默认路由，确认无全局 TUN/VPN 劫持；
   - 检查是否已安装 `C:\Program Files\VMware\VMware Workstation\vmrun.exe`；
   - 检查是否已有 `vms\C-NAT-Gateway.vmx` 与 `vms\C-NAT-Workstation\C-NAT-Workstation.vmx`（决定 Mode A 或 Mode B）。
3. 运行离线回归测试套件（无需开机、无需密码）：
   ```powershell
   powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\tools\test_cnat_gate.ps1
   ```
4. 检查并自动获取非 Git 追踪的大件介质（放于 `installers/` 和 `gateway_bundle/bin/`）：
   - **Mihomo 核心（必选，约 59 MB）**：目标路径 `gateway_bundle\bin\mihomo`（Linux amd64，官方 `v1.19.34`），**必须严格校验 SHA-256**：
     `0a68807c7c93963bb66d07717fe0f3ac3945b422b525f8a1e19438d278d7ae11`
   - **Mode A 所需镜像（如本地尚无）**：
     - `installers\alpine-extended-3.24.4-x86_64.iso`（校验官方 SHA-256）
     - `installers\ubuntu-24.04.5.1-desktop-amd64.iso`（校验官方 SHA-256）
     - VMware Workstation Pro `26H1u1`（校验 Broadcom 数字签名 `Valid`）

#### 2. 人类最小介入点 #0（一次性确认本机与节点档案，切勿写任何密码）
Agent 必须先向用户采集以下**非机密**参数，建立本次部署的 `Node & Locale Profile`（**绝不默认套用美国/美东**）：
1. **部署目录与宿主机物理网卡**：部署根目录 `<RepoRoot>`、宿主机上网物理网卡名 `<HOST_NIC>`（如 `WLAN`、`Ethernet`、`以太网` 等，由 Agent 侦察后让用户确认）。
2. **上游节点连接参数（不含密码）**：
   - 协议类型（如 `anytls` / `vless` / `trojan` / `ss` 等 `mihomo` 支持协议；若非 AnyTLS，Agent 按协议语法适配 `config.yaml.template`）
   - 入口主机名/SNI `<ENTRY_SNI>`、当前核准入口 IPv4 `<ENTRY_IP>`、入口端口 `<ENTRY_PORT>`
   - 上游是否支持 UDP（若禁 UDP 则保持本方案默认的纯 TCP TProxy + 隧道 DoH；即使支持 UDP，默认仍建议在网关 `nftables` 阻断工作机出站 UDP 以防 WebRTC/QUIC 泄漏）
3. **目标出口地区与语言画像（必须按实际节点来）**：
   - 预期出口 IPv4 `<EXIT_IP>`、预期国家/地区代码 `<COUNTRY_CODE>`（ISO-3166-1 alpha-2，如 `US` / `JP` / `GB` / `SG` / `DE` / `CA` / `AU` 等）、预期 IANA 时区 `<TIMEZONE>`（如 `Asia/Tokyo`、`Europe/London`、`Asia/Singapore`、`America/Los_Angeles`、`America/New_York` 等）
   - 工作机系统 Locale `<OS_LOCALE>` 与浏览器首选语言 `<BROWSER_LANG>`（按节点所在国与使用习惯确认，例如英国 `en_GB.UTF-8` / `en-GB`、日本 `ja_JP.UTF-8` / `ja-JP` 或 `en_US.UTF-8` / `en-US`、新加坡 `en_SG.UTF-8` / `en-SG` 或 `en-US`、德国 `de_DE.UTF-8` / `de-DE` 等；**硬原则：工作机时区必须与出口 IP 的 IANA 时区精确一致，且避免混入与目标地区无关的字体/语言痕迹**）
   - *免手工查表技巧*：如果用户只知道节点接入信息，不清楚精确 `<EXIT_IP>` / `<COUNTRY_CODE>` / `<TIMEZONE>`，可先填“待 Stage 3 实测自动识别”——网关通网后由 Agent 通过中性探针 `1.1.1.1/cdn-cgi/trace` 与 `my.ippure.com/v1/info` 实测出真实出口地区与时区，再自动回填配置与门禁！
4. **本地禁旁路 DNS `<LOCAL_BLOCKED_DNS>`（可选）**：如有必须封堵的本地运营商/内网公网 DNS IPv4 则填入；若无特殊需要可移除模板中的占位项 `198.51.100.53`。

#### 3. Stage 0 自检门禁（全部满足方可进入 Stage 1）
- [ ] 已明确判定 `Mode A` 或 `Mode B`
- [ ] `tools\test_cnat_gate.ps1` 全部 `[PASS]`（exit `0`）
- [ ] `gateway_bundle\bin\mihomo` 存在且 SHA-256 与预期完全一致
- [ ] 宿主机未开启全局 TUN，目标磁盘空间充足

---

### Stage 1：宿主机底座、多地区适配与 VMware NAT 校准

#### 1. Agent 自动执行
1. **目录非管理员权限加固**（规避非管理员运行 `vmrun` 报 `Access is denied (5)` 锁文件错误）：
   - 检查 `<RepoRoot>` ACL 是否授予当前用户 `(OI)(CI)(M)`；如缺失，生成精准 `icacls "<RepoRoot>" /grant "$env:USERDOMAIN\$env:USERNAME:(OI)(CI)M" /T` 供用户授权或自动验证。
2. **防火墙基线存档（Mode A 安装 VMware 前）**：
   - 在本地临时目录或忽略目录导出安装前 Windows 防火墙规则（只读采集，**绝不增删任何防火墙规则**，且勿提交到公开 Git 仓库）。
3. **按用户节点档案适配仓库配置与门禁（首次部署必做！）**：
   - Agent 必须将模板占位默认值逐一替换为 Stage 0 确认的实际节点与地区档案，并同步更新 `tools\test_cnat_gate.ps1` 重跑全绿：

   | 需适配文件 | 模板当前占位默认值 | Agent 适配要求 |
   | :--- | :--- | :--- |
   | [gateway_bundle/etc/cnat/nftables.nft](gateway_bundle/etc/cnat/nftables.nft) | `ANYTLS_PORT = 8443`、`allowed_anytls_v4 = { 93.184.216.34 }`、`blocked_bypass_v4 = { 198.51.100.53 }` | 替换为 `<ENTRY_PORT>`、`<ENTRY_IP>` 及可选 `<LOCAL_BLOCKED_DNS>`（保持 LF 换行） |
   | [gateway_bundle/etc/mihomo/config.yaml.template](gateway_bundle/etc/mihomo/config.yaml.template) | `type: anytls`、`server: 93.184.216.34`、`port: 8443`、`sni: proxy.example.com`、`198.51.100.53/32` | 替换为用户的节点协议字段、`server`/`port`/`sni` 与可选本地禁旁路规则（保留 `password: "__SET_BY_CNAT_SET_SECRET__"` 占位符与 LF 换行） |
   | [tools/start_cnat_checked.ps1](tools/start_cnat_checked.ps1) | `$ExpectedExitIp = '93.184.216.35'`、`COUNTRY -ceq 'US'`、`countryCode -ceq 'US'`、`America/New_York` | 替换为 `<EXIT_IP>`、`<COUNTRY_CODE>`、`<TIMEZONE>`（保留 UTF-8 with BOM） |
   | [tools/check_cnat_live.ps1](tools/check_cnat_live.ps1) | `COUNTRY -cne 'US'`、`countryCode -cne 'US'`、`America/New_York`、`Country='US'` | 替换为 `<COUNTRY_CODE>`、`<TIMEZONE>` |
   | [tools/cnat_boundary_checks.ps1](tools/cnat_boundary_checks.ps1) | `InterfaceAlias -ne 'WLAN'`、`LANG=en_US.UTF-8` | 替换为实测物理网卡名 `<HOST_NIC>` 与目标工作机 `<OS_LOCALE>` |
   | [tools/check_workstation_browser.ps1](tools/check_workstation_browser.ps1) | `timeZone -cne 'America/New_York'`、`language -cne 'en-US'` | 替换为目标 `<TIMEZONE>` 与浏览器语言 `<BROWSER_LANG>` |
   | [tools/cnat_launch_common.ps1](tools/cnat_launch_common.ps1) | `Test-PublicIp`（标准公网校验） | 如用户配置了公网 `<LOCAL_BLOCKED_DNS>`，在此将其排除于合法入口列表外（并同步 `cnat-refresh-ip`） |

   - *(注：如果 Stage 0 中 `<EXIT_IP>` / `<COUNTRY_CODE>` / `<TIMEZONE>` 标记为“待 Stage 3 实测自动识别”，则先完成入口和网卡适配，待 Stage 4 实测拿到真实出口画像后立即回填其余 4 个脚本并重跑 `test_cnat_gate.ps1`。)*

#### 2. 人类最小介入点 #1
- 若尚未安装 VMware Workstation Pro：运行 Agent 已验签的安装器完成安装（仅点 UAC 与下一步）。
- 打开 VMware **Virtual Network Editor**：确认 `VMnet8 (NAT)` **取消勾选** `Connect a host virtual adapter to this network`（即 `Host Connection: -`）、NAT 端口转发列表为空，并告知实际分配的 NAT 子网与网关（默认示例 `192.168.68.0/24`，网关 `192.168.68.2`）。

#### 3. Stage 1 自检门禁
- [ ] `Test-Path 'C:\Program Files\VMware\VMware Workstation\vmrun.exe'` 为 `True`
- [ ] 比对安装前后 Windows 防火墙规则，确认除 VMware 安装器自带 `vmware-authd.exe` 规则外无异常改动
- [ ] 适配后的 `tools\test_cnat_gate.ps1` 全绿通过
- [ ] 宿主机只读边界自检通过：
  - `Find-NetRoute -RemoteIPAddress <ENTRY_IP>` 唯一命中物理网卡 `<HOST_NIC>` 且非 `0.0.0.0`
  - 宿主机无启用的 `VMnet8` 网卡，无 VMnet8 网段宿主 IPv4
  - `C:\ProgramData\VMware\vmnetnat.conf` 中 `incomingtcp + incomingudp` 映射数 `= 0`

---

### Stage 2：双机创建、VMX 安全固化与系统底座安装

#### 1. Agent 自动执行
1. 若 Stage 1 实测 `VMnet8` 子网与 `192.168.68.0/24` 不同，先同步调整 `gateway_bundle\etc\init.d\cnat-firewall` 中的 `WAN_IP` / `WAN_GW`（保持 LF 换行）及 `tools\cnat_boundary_checks.ps1` / `tools\run_codex_zero_escape_suite.ps1` 中对应的 VMnet8 子网检查，然后重跑 `test_cnat_gate.ps1`。
2. 在两台 VM 创建后（关机态），由 Agent 自动检查/补全两份 `.vmx` 的强制安全与实测避坑项：

| 参数项 | 网关 `C-NAT-Gateway.vmx` | 工作机 `C-NAT-Workstation.vmx` | 工程原因 |
| :--- | :--- | :--- | :--- |
| CPU / 内存 / 磁盘 | 1 vCPU / `512 MB` / 4 GB | 4 vCPU / `6144 MB` / 50 GB | 防止 `mihomo` OOM；工作机流畅跑 Chrome/IDE |
| 网卡拓扑 | `ethernet0`: `nat`（装完前先断开）<br>`ethernet1`: `pvn`（内部 LAN Segment） | **仅单网卡** `ethernet0`: `pvn`（与网关 `ethernet1.pvnID` 严格一致） | 物理零直连公网，无宿主对应网卡 |
| 网卡驱动 | `e1000` | **`vmxnet3`**（强制！） | 规避 Linux 7.0 + Win11 WHP 下 `e1000` `TX=0` 断流坑 |
| 3D 硬件加速 | 关闭 | `mks.enable3d = "TRUE"`<br>`svga.graphicsMemoryKB = "2097152"` | 消除 `SwiftShader/llvmpipe` 软渲染 |
| 时钟对齐 | `rtc.diffFromUTC = "0"`<br>`tools.syncTime = "TRUE"` | `rtc.diffFromUTC = "0"`<br>`tools.syncTime = "TRUE"` | 消除 Windows 本地时钟导致的 BIOS 时钟偏移 |
| 隔离与外设 | `dnd/copy/paste/hgfs.disable = "TRUE"`<br>`sound/usb/ehci.present = "FALSE"` | `dnd/copy/paste.disable = "TRUE"`<br>`hgfs.disable = "FALSE"` + **零 `sharedFolder`**<br>`ehci.present = "FALSE"`、`usb.generic.autoconnect = "FALSE"` | 禁剪贴板/拖拽；网关禁声卡防控制台卡顿；工作机支持按需只读热挂 |

#### 2. 人类最小介入点 #2
1. 在 VMware 中挂载 ISO 完成两次极简 OS 安装：
   - **Alpine `3.24.4` 网关**：执行 `setup-alpine` 写入磁盘；仅配置 `eth1 = 10.10.56.1/24`（**`eth0` 不写入 `/etc/network/interfaces`**）；安装并启用 `open-vm-tools`（`rc-update add open-vm-tools default`）。
   - **Ubuntu `24.04.5.1 LTS` 工作机**：按目标 `<OS_LOCALE>` 与 `<TIMEZONE>` 安装（英文地区选对应 English 变体，其他地区按节点语言/用户确认的 `<OS_LOCALE>`，避免混入无关本地化语言包）、用户名 `dev`；装完后安装 `open-vm-tools-desktop`。
2. 在当前终端进程内存中注入客机密码（仅当前会话有效，绝不落盘）以便 Agent 通过 VMCI 接管后续全部装机：
   ```powershell
   $env:CNAT_GW_PASS   = Read-Host '输入网关 root 密码' -AsSecureString | ForEach-Object { [Net.NetworkCredential]::new('',$_).Password }
   $env:CNAT_WORK_PASS = Read-Host '输入工作机 dev 密码' -AsSecureString | ForEach-Object { [Net.NetworkCredential]::new('',$_).Password }
   ```
   *(严禁把明文密码发到聊天框。)*

#### 3. Stage 2 自检门禁
- [ ] 两台 VM 关机态通过 `Test-VmxBoundary` 校验（无 `checkpoint.vmState`、无共享记录、PVN 一致、隔离项全开）
- [ ] 启动后 `vmrun checkToolsState` 两台均返回 `running`
- [ ] `.\tools\vmctl.ps1 exec gw "uname -a"` 与 `.\tools\vmctl.ps1 exec work "uname -a"` 均返回成功

---

### Stage 3：Alpine 网关全自动装配、最小权限加固与凭据注入

#### 1. Agent 自动执行（全程通过 VMCI，零直连外网）
1. 确认网关 `eth0`（WAN）处于断开状态，把本地 `gateway_bundle/` 推送到 Alpine `/tmp/cnat-bundle/`。
2. 在网关内通过 `vmctl.ps1 exec gw` 执行离线安装：
   ```sh
   sh /tmp/cnat-bundle/install-gateway.sh
   install -m 755 -o root -g root /tmp/cnat-bundle/etc/periodic/hourly/cnat-logcap /etc/periodic/hourly/cnat-logcap
   rm -rf /tmp/cnat-bundle
   ```
3. 自动核对：
   - `/etc/network/interfaces` 中**不含 `eth0`**，仅含 `lo` 与 `eth1 (10.10.56.1/24)`；
   - `/etc/cnat/nftables.nft` 末尾包含 `include "/etc/cnat/launcher.d/*.nft"`，且与仓库 `gateway_bundle/etc/cnat/nftables.nft` SHA-256 逐字节一致；
   - 未设置密码前 `rc-service cnat-mihomo start` 必须拒绝启动（验证 placeholder 防呆生效）。

#### 2. 人类最小介入点 #3（唯一 1 次代理凭据录入）
- 在 VMware 控制台登录 Alpine `root`，运行：
  ```sh
  cnat-set-secret
  ```
- 隐藏输入上游代理节点密码/密钥并确认校验通过；随后通知 Agent 继续（**勿将凭据发给 Agent**）。（若使用非密码字段的协议如 VLESS `uuid`，同样在网关本地交互式填入 `/etc/mihomo/config.yaml` 并保持权限 `640 root:_mihomo`。）

#### 3. Agent 自检门禁（接通网关 WAN `ethernet0` 后执行）
- [ ] 启动 `rc-service cnat-firewall start && rc-service cnat-mihomo start`，执行 `.\tools\vmctl.ps1 exec gw "cnat-verify"` 全绿
- [ ] `net.ipv4.ip_forward = 0` 且所有 IPv6 `disable_ipv6 = 1`
- [ ] `mihomo` 运行用户为 `_mihomo`（非 root），`CapEff` / `CapAmb` 精确等于 `0000000000001400`
- [ ] `ss -tunlp` 确认 `10.10.56.1:7893 (TCP)`、`10.10.56.1:53 (TCP)`、`10.10.56.1:53 (UDP)` 全部监听
- [ ] 反向阻断自检：网关内执行 `curl -m 5 https://1.1.1.1` **必须超时失败**（证明 `OUTPUT policy drop` 生效，仅 `_mihomo` 能访问核准入口 `IPv4:<ENTRY_PORT>`）

---

### Stage 4：Ubuntu 工作机全自动配置（100% Agent，零人类参与）

#### 1. Agent 自动执行（全程经 `vmctl.ps1 exec work`）
1. **锁定静态纯内网与禁 IPv6**：
   - 网卡 `ens192` 静态配置 `10.10.56.2/24`，默认网关 `10.10.56.1`，唯一 DNS `10.10.56.1`（无备用 DNS、无 DHCP 覆盖）；
   - 持久化禁用 IPv6（`net.ipv6.conf.all.disable_ipv6=1`、`default=1`、`lo=1`）；
   - 清理所有 `HTTP_PROXY` / `HTTPS_PROXY` / `ALL_PROXY` 环境变量。
2. **按目标节点实测画像锁定工作机时区与语言**：
   - 先用中性探针实测验证当前出口真实画像（如果 Stage 0 未提前指定 `<EXIT_IP>` / `<COUNTRY_CODE>` / `<TIMEZONE>`，直接以此次实测值为准回填 Stage 1 的检测脚本并重跑 `test_cnat_gate.ps1`）：
     ```sh
     curl -4 -sS -m 10 https://1.1.1.1/cdn-cgi/trace
     curl -4 -sS -m 10 https://my.ippure.com/v1/info
     ```
   - 将工作机时区精确锁定为出口对应的 `<TIMEZONE>`：`sudo timedatectl set-timezone <TIMEZONE>`；
   - 将系统 Locale 锁定为 `<OS_LOCALE>`（`sudo localectl set-locale LANG=<OS_LOCALE>`），确认与浏览器 `<BROWSER_LANG>` 自洽，且无与目标地区不符的无关字体/本地化残留。
3. **验证透明联网与安装原生 `.deb` 套件**：
   - 验证 `curl -4 -sS -m 10 https://1.1.1.1/cdn-cgi/trace` 返回 `<EXIT_IP>` 且 `loc=<COUNTRY_CODE>`；
   - 执行 `sudo apt update` 并安装基础工具（`curl`、`git`、`ca-certificates`、`open-vm-tools-desktop`）；
   - **卸载/避开 Snap 版 Chromium**，下载并安装官方 **`.deb` 版 Google Chrome**（确保吃满 VMware `SVGA3D` 3D 硬件加速）；
   - 按用户需求通过官方 `.deb` / `apt` 安装开发工具（如 VS Code、Node.js）。

#### 2. Stage 4 自检门禁
- [ ] `.\tools\check_workstation_browser.ps1` 返回：`StableDeb = True`、`SnapChromium = False`、`ProxySettings = 0`、`DohSettings = 0`
- [ ] 工作机内 `ps aux` 无任何代理软件进程，无代理环境变量
- [ ] 工作机仅存在 `lo` 与 `ens192 (10.10.56.2/24)`，默认路由唯一指向 `10.10.56.1`，DNS 唯一指向 `10.10.56.1`，无全局 IPv6
- [ ] `ping -c 2 -W 2 1.1.1.1` **100% 丢包**（外网 ICMP 阻断），但 `curl -4 https://api.ipify.org` 稳定返回 `<EXIT_IP>`

---

### Stage 5：全链路门禁、桌面三快捷方式、浏览器本地审计与黄金快照

#### 1. Agent 自动执行
1. 先按顺序关闭双机并确认零运行：
   ```powershell
   powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\tools\stop_cnat.ps1 -NoPause
   ```
2. **跑通完整受控冷启动主门禁**：
   ```powershell
   powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\tools\start_cnat_checked.ps1 -NoPause
   ```
   确认全部核心门禁 `[PASS]` 且最终放行。
3. **跑通按需实时深度体检 + Git 基线校验**：
   ```powershell
   powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\tools\check_cnat_live.ps1 -ExpectedExitIp <EXIT_IP> -VerifyGitBaseline
   ```
4. **（Mode A 首次部署必跑）零逃逸反向压测**：
   - 运行 `.\tools\run_codex_zero_escape_suite.ps1` 验证：停 `mihomo` 断网、停 `cnat-firewall` 先下 `eth0`、错误凭据闭锁、连续出站抓包 0 逃逸。
5. **自动创建 Windows 桌面 3 个标准快捷方式**（**避坑技巧**：英文系统区域下 `WScript.Shell.Save()` 直接写中文路径会乱码报错，**必须先保存到 ASCII 临时 `.lnk`，再用 `[IO.File]::Move()` 重命名为中文名**，且工作目录固定 `<RepoRoot>`、脚本使用绝对路径，方便用户拖进任意文件夹）：
   - `启动隔离双机(带体检).lnk` → `-NoProfile -ExecutionPolicy Bypass -File "<RepoRoot>\tools\start_cnat_checked.ps1"`
   - `关闭隔离双机.lnk` → `-NoProfile -ExecutionPolicy Bypass -File "<RepoRoot>\tools\stop_cnat.ps1"`
   - `清理隔离双机异常状态.lnk` → `-NoProfile -ExecutionPolicy Bypass -File "<RepoRoot>\tools\cleanup_cnat_abnormal.ps1"`
   创建后使用 `Shell.Application` 的 `GetLink` 逐一核对 `Path`、`Arguments`、`WorkingDirectory`。
6. **布置零外网 Chrome 本地指纹审计页**：
   ```powershell
   .\tools\check_workstation_browser.ps1 -StagePage
   ```

#### 2. 人类最小介入点 #4（约 1 分钟，最后一次人工操作）
- 在已自动弹出的 `C-NAT-Workstation` 窗口登录 Ubuntu GNOME 桌面；
- 按终端输出启动仅绑定 `127.0.0.1` 的临时本地服务，用原生 Chrome 打开本地审计页，点击下载 `cnat-browser-observation.json` 后停止临时服务并告知 Agent。

#### 3. Agent 最终验收门禁与封板
- [ ] 拉回并校验浏览器观测结果：
  ```powershell
  .\tools\vmctl.ps1 pull work /home/dev/Downloads/cnat-browser-observation.json .\cnat-browser-observation.json
  .\tools\check_workstation_browser.ps1 -ObservationPath .\cnat-browser-observation.json
  ```
  要求返回 `Status = PASS`、`Renderer = VMware`（绝不允许 `SwiftShader` / `llvmpipe`），验完删除本地与客机临时 JSON。
- [ ] 在桌面已登录状态下复核工作机代理盘点（消除仅停在 GDM 锁屏时的 `INCONCLUSIVE`）。
- [ ] 优雅关机双机并打干净基线快照：
  ```powershell
  .\tools\stop_cnat.ps1 -NoPause
  .\tools\vmctl.ps1 snap all Production-Ready
  ```
- [ ] 若用户已绑定自己的私人 Git 备份仓库，执行只读基线对齐核验：
  ```powershell
  .\tools\check_cnat_live.ps1 -GitOnly -VerifyRemoteOrigin
  ```

---

### Stage 6：长期运维、常见故障自愈与快速灾备 SOP

| 常见场景 | Agent 标准处置命令 |
| :--- | :--- |
| **启动报 `VMCI work readiness timed out`**（Ubuntu `open-vm-tools` 偶发启动竞态，导致软关机失效） | 引导用户双击桌面「清理隔离双机异常状态」或执行 `.\tools\cleanup_cnat_abnormal.ps1`（先硬停工作机，确认退出后再停网关并复核基线），随后重新冷启动；开机成功后可用 `.\tools\vmctl.ps1 exec work "journalctl -b -1 -u open-vm-tools -u vgauth --no-pager"` 排查上次失败日志。 |
| **入口 IPv4 维护/变更** | `.\tools\sync_cnat_entry_ip.ps1 -NewEntryIp <NEW_IP> -UpdateLiveGateway -WhatIf` → 确认无误去掉 `-WhatIf` 执行 → `.\tools\test_cnat_gate.ps1` → `.\tools\stop_cnat.ps1` → `.\tools\start_cnat_checked.ps1`。 |
| **随时核对本机脚本/配置是否偏离个人 Git 存档** | `.\tools\check_cnat_live.ps1 -GitOnly -VerifyRemoteOrigin`（纯只读临时裸仓库比对，绝不覆盖本地文件）。 |
| **按需热挂项目代码目录给工作机** | 默认只读且自动拦截 `.git`/`.env`/`.ssh`/`CLAUDE.md`/钩子：`.\tools\vmctl.ps1 share add proj <StagingDir>\proj`；用完必须 `.\tools\vmctl.ps1 share remove proj` 确认 `SHARE_CONFIG_EMPTY`。 |
| **宿主机系统损坏 / 换新电脑快速恢复（Mode B）** | 克隆个人备份仓库到 `<RepoRoot>` → 按本指南启动 Agent，自动跳过已达标项、补齐 `mihomo` 与 VM、一键重建 3 个桌面快捷方式并复跑门禁。 |

---

## 五、Agent 每阶段必须输出的标准汇报模板

每完成一个 Stage（或遇到必须人类介入的节点），Agent **必须**按以下精简结构向用户汇报，不得遗漏实测证据：

```markdown
### [Stage X / 5] <阶段名称> — 状态：<PASS / 等待人类介入 #N / BLOCKED>
- **已完成动作**：（1-3 条简明事实）
- **自检门禁实证**：（贴关键命令结果，如 `164 passed`、`VMnet8=0`、`Renderer=VMware`，绝不贴密码）
- **风险或异常项**：无 / 具体说明与修复方案
- **下一步**：
  - 若 PASS：自动进入 Stage X+1（或等待用户确认）
  - 若需人类介入：仅列出精确到命令/按钮的最小操作步骤（控制在 1 分钟内）
```
