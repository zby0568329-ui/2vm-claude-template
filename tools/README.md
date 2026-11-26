# C-NAT 双机操作手册

## 日常开机和关机

在仓库根目录使用以下入口。桌面「启动隔离双机(带体检)」使用同一个启动脚本。

```powershell
powershell.exe -NoProfile -File .\tools\start_cnat_checked.ps1
powershell.exe -NoProfile -File .\tools\stop_cnat.ps1
powershell.exe -NoProfile -File .\tools\cleanup_cnat_abnormal.ps1
```

启动器要求工作机处于关机状态、两台 VM 均无保存状态和共享记录。网关先加载并核验隔离规则，再无界面启动工作机。诊断阶段只短时放行网关 DNS、指定 HTTPS 目标和诊断 ICMP。诊断许可由内核计时，网关重启时从待放行配置恢复关闭状态。启动器在检查成功后撤销待放行配置和临时隔离表。若工作机已运行或上次仍处于待放行状态，先通过关机入口结束会话。

关机入口按工作机、网关的顺序执行，默认请求优雅关机。允许网关在优雅关机超时后硬停时，显式使用 `-AllowHardFallback`。若启动超时或工作机 VMware Tools 失联导致软关机无法结束会话，可使用 `cleanup_cnat_abnormal.ps1`（对应桌面「清理隔离双机异常状态」）：确认后按“先工作机、后网关”顺序自动兜底硬停，并只读复核 VMX 与宿主机冷启动基线（不会静默删除挂起保存状态或自动启动虚拟机）。

`vmctl.ps1` 通过 VMware `vmrun.exe` 和 VMCI（`open-vm-tools`）操作客机。它无需新增监听端口或修改宿主机防火墙。客机凭据可通过当前 PowerShell 进程的 `CNAT_GW_PASS` 和 `CNAT_WORK_PASS` 提供。请勿把实际凭据写入脚本、Git 或日志。

当前自动化中性探针以 [start_cnat_checked.ps1](start_cnat_checked.ps1) 为准。`第三方全页指纹站` 全页浏览器检查已移出中性自动化验收，自动化流程仅访问审查过的中性端点。

## 按需热挂共享目录

在受控启动通过后，从已审查的干净工作副本添加共享。默认只读，原有 `-ReadOnly` 写法仍然有效。确需从客机写回宿主机时使用 `-Writable`，两者不能同时传入。

```powershell
.\tools\vmctl.ps1 share add docs <StagingDir>\docs
.\tools\vmctl.ps1 share add results <StagingDir>\results -Writable
.\tools\vmctl.ps1 share list
.\tools\vmctl.ps1 share remove docs
.\tools\vmctl.ps1 share remove results
.\tools\vmctl.ps1 share disable
```

只读限制写入，共享内容仍对客机可读。添加前会扫描目录并报告命中的相对路径，包括 `.env`、`.env.*`、`.mcp.json`、`CLAUDE.md`、`.claude\settings.json`、`.claude\settings.local.json`、`.ssh` 和常见私钥文件名。优先整理出干净工作副本。只有明确接受客机读取和自动加载风险时才使用 `-AllowSensitive`。链接、目录联接和超过扫描上限的目录仍会被拒绝。

版本控制元数据目录（`.git`、`.hg`、`.sl`、`.jj`）及裸 Git 仓库内部禁止直接共享。包含这些元数据、裸仓库或 `.husky`、`.githooks` 的目录默认拒绝热挂，包括只读模式。可写共享也拒绝位于受版本控制的工作树内部，除非明确使用 `-AllowSensitive`。可以只读共享经过扫描的源码子目录，或在仓库之外准备干净副本。宿主工具可能执行由客机修改的配置、钩子或脚本。检查反映挂载时的内容。

VMware 的添加和权限设置是两条独立命令，期间可能短暂使用 VMware 缺省的可写状态。脚本验证 VMX 中的别名、宿主路径、启用状态和写入权限，任何失败都会尝试移除新条目并核验回滚。相同配置可以重复执行，修改已有别名的路径或权限需先显式移除该别名。

会话结束时逐个执行 `share remove`，并检查 `SHARE_CONFIG_EMPTY`。`share disable` 会报告残留的 VMX 条目。下一次受控冷启动要求零配置共享。

## 协同轮换入口 IPv4

使用提供方确认的入口 IPv4。启动器和零逃逸验收从 `gateway_bundle` 的 nftables 与 Mihomo 模板读取同一条审查策略。脚本校验两个文件中的地址和端口一致，轮换工具只更新 IPv4。

```powershell
.\tools\sync_cnat_entry_ip.ps1 -NewEntryIp $newEntryIp -UpdateLiveGateway -WhatIf
.\tools\sync_cnat_entry_ip.ps1 -NewEntryIp $newEntryIp -UpdateLiveGateway
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\tools\test_cnat_gate.ps1
.\tools\vmctl.ps1 exec gw cnat-verify
.\tools\stop_cnat.ps1
.\tools\start_cnat_checked.ps1
```

为实际轮换安排维护窗口并确认网关正在运行。`-WhatIf` 生成并校验候选文件，全程跳过客机调用和提交。`-UpdateLiveGateway` 先通过 VMCI 调用网关的 `cnat-refresh-ip`。网关成功后，工具逐个原子替换本地文件，并在本地提交失败时尝试恢复已替换的文件。若在网关成功后出现本地错误，先核对两边并完成同步，再受控重启。省略 `-UpdateLiveGateway` 只更新本地文件，供已单独完成且已核实网关变更后的同步使用。

旧快照可能恢复旧入口配置或轮换前的 上游代理 和客机凭据。回滚后需重新核对配置和凭据轮换记录。用已确认轮换后的状态创建新快照，快照名称本身无法证明凭据版本。

## 底层维护/排障命令（跳过启动门禁，非日常入口）

`checkpoint.vmState` 表示 VMware 可能恢复挂起的 CPU、内存和设备状态。启动器无法在这种恢复路径上建立冷启动所需的隔离顺序，因此会拒绝启动。遇到挂起状态时，在事先隔离的维护窗口决定如何处理。若需保存客机工作，先在隔离条件下维护恢复，再走正常关机入口。若确认可丢弃挂起会话，通过 VMware 的维护功能处理保存状态。两台 VM 完全关机后再走受控启动。

```powershell
.\tools\vmctl.ps1 status
.\tools\vmctl.ps1 start gw
.\tools\vmctl.ps1 start all -AllowUncheckedStart
.\tools\vmctl.ps1 suspend all
.\tools\vmctl.ps1 resume all -AllowUncheckedStart
.\tools\vmctl.ps1 snap all $reviewedSnapshotName
.\tools\vmctl.ps1 revert all $reviewedSnapshotName
.\tools\vmctl.ps1 exec gw cnat-verify
.\tools\vmctl.ps1 execfile gw .\my_script.sh
.\tools\vmctl.ps1 push work .\test.sh /tmp/test.sh
.\tools\vmctl.ps1 pull work /tmp/result.txt .\result.txt
.\tools\vmctl.ps1 screen work .\work_screen.png
```

`start` 和 `resume` 的 `work`、`all` 目标都要求显式 `-AllowUncheckedStart`。`run_codex_zero_escape_suite.ps1` 属于现场维护与零逃逸验收工具。

## 运行中的按需检查

双机已正常放行时，可在唤醒、切换 Wi-Fi 或排查网络异常后单独执行。沿用当前终端的客机凭据，并填入已审查的出口 IPv4。

```powershell
.\tools\check_cnat_live.ps1 -ExpectedExitIp 93.184.216.35
```

检查包括宿主路由与 VMX、已放行网关的部署文件和实际规则、工作机网络与 HGFS、三方 IPv4 出口、IPPure、网关 UDP/TCP DNS，以及 WAN ICMP 和生产规则计数增量。配置或挂载了共享目录时先处理该状态再检查，允许已核验的空 HGFS 根挂载。计数增量描述采样窗口内的活动。该命令只读取状态和发送诊断探针，失败时返回错误供人工处置。

UDP/STUN 与外部 TCP 53/853 的生产规则验证应在独立验收窗口逐项采证。冷启动隔离表优先丢弃这些流量。日常启动继续使用原有三方出口及 IPPure 核验。

按需核对 Git 基线可在双机关闭时运行：

```powershell
.\tools\check_cnat_live.ps1 -GitOnly
.\tools\check_cnat_live.ps1 -GitOnly -VerifyRemoteOrigin
.\tools\check_cnat_live.ps1 -ExpectedExitIp 93.184.216.35 -VerifyGitBaseline
```

`-VerifyGitBaseline` 仅离线检查 `tools/`、`gateway_bundle/`、`.gitignore` 和 `.gitattributes` 的暂存区、工作区和未忽略文件。忽略规则内的 `gateway_bundle/bin/mihomo` 继续由现场部署哈希核验覆盖。`-GitOnly` 默认执行离线基线核验，可在没有客机凭据时使用。

`-VerifyRemoteOrigin` 隐含本地核验，可与 `-GitOnly` 或现场检查一起运行。远端比对只把 `origin/main` 取到临时裸仓库，要求提交一致。它不会自动拉取合并、签出或执行远端代码，也不会写入本地工作树、分支或 `FETCH_HEAD`。HTTPS 可使用已缓存的 Git Credential Manager 凭据，缺少可用凭据时直接失败。日常冷启动不运行 Git 检查。

## Chrome 本地审计

先通过 VMCI 查看 Ubuntu 工作机的 Chrome 软件包归属、Snap Chromium 是否存在、标准配置目录中的代理和 DoH 项。输出仅含计数、布尔状态与已知模式。Chrome 使用自定义配置目录时，以该配置实际打开的本地页面补充检查。

```powershell
.\tools\check_workstation_browser.ps1
.\tools\check_workstation_browser.ps1 -StagePage
```

`-StagePage` 将审计页放入工作机的私有临时目录。按输出在工作机终端启动仅绑定 `127.0.0.1` 的临时文件服务，再手动用目标 Chrome 配置打开本地页面。页面采集时区、语言、UA 与 Client Hints、WebGL 和 Canvas 像素读回。可选本地 ICE 只记录候选类型计数，使用空服务器列表。页面无外部资源，浏览器使用当前配置。下载 JSON 后停止临时服务并删除临时目录。

```powershell
.\tools\vmctl.ps1 pull work /home/dev/Downloads/cnat-browser-observation.json .\cnat-browser-observation.json
.\tools\check_workstation_browser.ps1 -ObservationPath .\cnat-browser-observation.json
```

结果针对打开页面的配置以及本次像素读回。缺少渲染器或 Client Hints 时报告警告。识别到 SwiftShader 或 llvmpipe 时报告失败。

## Pre-Production Verification Checklist

以下项目需针对本次变更另行现场验收。离线测试覆盖脚本语法、策略和故障分支。

- [ ] 用 `start_cnat_checked.ps1` 执行冷启动，核对网关隔离、策略哈希、工作机拓扑及诊断放行。
- [ ] 验证保存状态会阻断受控启动，并在隔离维护窗口验证挂起、维护恢复和关机后受控重启。
- [ ] 用无敏感内容的工作副本热挂，验证客机可读、拒绝写入、受控失败能回滚，以及卸载后 VMX 为零共享。
- [ ] 登录 Ubuntu GNOME 桌面后复核零逃逸套件 B.1，并查看运行态 WireGuard 和代理模式证据。仅有 GDM 登录界面时，B.1 仍为 `INCONCLUSIVE`。
- [ ] 确认 上游代理 和客机凭据轮换，记录轮换后创建的两台关机快照。

请将每次现场验收记录妥善保存于本地（勿提交包含凭据或宿主机隐私的日志）。

> Ubuntu 工作机的 Chrome、VS Code 等图形/Electron 软件使用官方 `.deb` 或 `apt` 原生包，以保持 VMware SVGA3D 硬件加速。
