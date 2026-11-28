# C-NAT 双机操作手册

## 日常开机和关机

在仓库根目录使用以下入口。桌面「启动隔离双机(带体检)」使用同一个启动脚本。

```powershell
powershell.exe -NoProfile -File .\tools\start_cnat_checked.ps1
powershell.exe -NoProfile -File .\tools\stop_cnat.ps1
powershell.exe -NoProfile -File .\tools\cleanup_cnat_abnormal.ps1
```

启动器要求工作机处于关机状态、两台 VM 均无保存状态和共享记录。网关先加载并核验隔离规则，再无界面启动工作机。诊断阶段只短时放行网关 DNS、指定 HTTPS 目标和诊断 ICMP。诊断许可由内核计时，网关重启时从待放行配置恢复关闭状态。启动器在检查成功后撤销待放行配置和临时隔离表。若工作机已运行或上次仍处于待放行状态，先通过关机入口结束会话。

关机入口按工作机、网关的顺序执行，默认请求优雅关机。允许网关在优雅关机超时后硬停时，显式使用 `-AllowHardFallback`。若启动超时或工作机 VMware Tools 失联导致软关机无法结束会话，可使用 `cleanup_cnat_abnormal.ps1`（对应桌面「清理隔离双机异常状态」）：确认后按“先工作机、后网关”顺序自动兜底硬停，识别残留 `.lck` 锁目录（仅在确认锁对应进程已退出时才清理失效锁；若仅为 VMware 控制台界面 `vmware.exe` 持有的标签锁且无活动 `vmware-vmx` 进程，则正常放行不误报），并只读复核 VMX 与宿主机冷启动基线（不会静默删除挂起保存状态或自动启动虚拟机）。

`vmctl.ps1` 通过 VMware `vmrun.exe` 和 VMCI（`open-vm-tools`）操作客机。它无需新增监听端口或修改宿主机防火墙。客机凭据可通过当前 PowerShell 进程的 `CNAT_GW_PASS` 和 `CNAT_WORK_PASS` 提供。请勿把实际凭据写入脚本、Git 或日志。

当前自动化中性探针以 [start_cnat_checked.ps1](start_cnat_checked.ps1) 为准。`cleanip.io` 全页浏览器检查已移出中性自动化验收，自动化流程仅访问审查过的中性端点。

## 按需热挂共享目录

在受控启动通过后，从已审查的干净工作副本添加共享。默认只读，原有 `-ReadOnly` 写法仍然有效。确需从客机写回宿主机时使用 `-Writable`，两者不能同时传入。

```powershell
.\tools\vmctl.ps1 share add docs E:\Staging\docs
.\tools\vmctl.ps1 share add results E:\Staging\results -Writable
.\tools\vmctl.ps1 share list
.\tools\vmctl.ps1 share remove docs
.\tools\vmctl.ps1 share remove results
.\tools\vmctl.ps1 share disable
```

只读限制写入，共享内容仍对客机可读。添加前会扫描目录并报告命中的相对路径，包括 `.env`、`.env.*`、`.mcp.json`、`CLAUDE.md`、`.claude\settings.json`、`.claude\settings.local.json`、`.ssh` 和常见私钥文件名。优先整理出干净工作副本。只有明确接受客机读取和自动加载风险时才使用 `-AllowSensitive`。链接、目录联接和超过扫描上限的目录仍会被拒绝。

版本控制元数据目录（`.git`、`.hg`、`.sl`、`.jj`）及裸 Git 仓库内部禁止直接共享。包含这些元数据、裸仓库或 `.husky`、`.githooks` 的目录默认拒绝热挂，包括只读模式。可写共享也拒绝位于受版本控制的工作树内部，除非明确使用 `-AllowSensitive`。可以只读共享经过扫描的源码子目录，或在仓库之外准备干净副本。宿主工具可能执行由客机修改的配置、钩子或脚本。检查反映挂载时的内容。

VMware 的添加和权限设置是两条独立命令，期间可能短暂使用 VMware 缺省的可写状态。脚本验证 VMX 中的别名、宿主路径、启用状态和写入权限，任何失败都会尝试移除新条目并核验回滚。相同配置可以重复执行，修改已有别名的路径或权限需先显式移除该别名。

会话结束时逐个执行 `share remove`，并检查 `SHARE_CONFIG_EMPTY`。`share disable` 会报告残留的 VMX 条目。下一次受控冷启动要求零配置共享。

## 只读共享单个文件

工作机通过受控启动后，可以只共享一个文件。暂存目录只包含选中的文件，清单另存在宿主机。文件在 VMware 核验只读权限后才出现在共享目录。

```powershell
.\tools\vmctl.ps1 share file review E:\Staging\report.txt -GuestName report.txt
.\tools\vmctl.ps1 share files
.\tools\vmctl.ps1 share remove review
.\tools\vmctl.ps1 share file inbox E:\Staging\report.txt -PushOnly -NormalizeTimestamp
```

普通共享从 `/mnt/hgfs/review/report.txt` 读取。默认优先使用 NTFS 硬链接，宿主机对同一文件的原地修改会反映在客机；跨卷等情况下会提示并改用副本。用 `-CopyOnly` 固定当前内容。`-NormalizeTimestamp` 强制复制，并把暂存副本的创建、修改、访问时间设为 `2026-01-01T00:00:00Z`。

`-PushOnly` 通过 VMCI 将副本放入 `/tmp/cnat-inbox/inbox/report.txt`，即使关闭 HGFS 也能用。该目录仅工作机用户可访问，成功后保留在客机，使用完可在客机终端删除。已有同名客机目录时，选择新别名或先在客机清理旧目录。宿主机暂存副本在传输完成或失败后清理。

源文件大小上限为 50 MiB。符号链接、目录联接、VM 文件、系统目录、版本控制元数据和钩子目录均会被拒绝。敏感文件名和凭据目录默认会被拦截，确认文件可交给客机后可以使用 `-AllowSensitive`。

## 从 Windows 调用工作机 CLI

先按日常流程启动双机。`cnat run` 和 `cnat claude` 使用工作机用户 `dev` 的精简 Linux 环境，通过 VMCI 分别返回 stdout、stderr 和退出码。附件提示只写 stderr。交互终端可输入工作机密码，原生管道或无人值守调用需在启动进程的环境中提供 `CNAT_WORK_PASS`。

```powershell
.\tools\cnat.ps1 status
.\tools\cnat.ps1 file add review E:\Staging\report.txt --copy-only
.\tools\cnat.ps1 run --add-file E:\Staging\report.txt -- cat report.txt
.\tools\cnat.ps1 --add-file E:\Staging\report.txt -p "Summarize report.txt" --output-format json
git diff | .\tools\cnat.ps1 -p "Review this diff" --output-format json
.\tools\cnat.ps1 install-cli
.\tools\cnat.ps1 install-cli --add-to-path
```

全屏 Claude 可通过下文的 Named Pipe 启动。`--add-file` 可重复使用，附件按文件名复制到当次调用的私有客机目录。该目录也是有附件时的默认工作目录，结束后与输入输出临时文件一起清理。`--workdir` 接受客机绝对路径，`--here` 则使用覆盖当前宿主目录的最具体的已启用 HGFS 共享。需要调整客机命令执行时限时使用 `--timeout`，默认 300 秒。

默认安装位置为 `%LOCALAPPDATA%\CNAT\bin\cnat.cmd`，`--bin-dir` 可指定目录。只有 `--add-to-path` 会更新用户 PATH。安装后从新终端运行 `cnat.cmd` 可按原生进程使用管道或重定向。若用 `powershell.exe -File` 直接接收原生 stdin，请在 `-File` 前加 `-InputFormat None`，保留原始字节。


### 全屏终端与桌面快捷方式

Windows OpenSSH 通过 VMware 串口 Named Pipe 连接 Ubuntu 的单会话 SSH 进程。标准 `ssh.service` 和 `ssh.socket` 会停用并屏蔽。此方式无需 TCP/UDP 监听端口或额外网卡。

1. 工作机完全关机时运行 `cnat tui setup`。它本地编译中继，生成专用 Ed25519 密钥，并配置 VMX 的 `serial0`。
2. 运行 `cnat start`。工作机启动后运行 `cnat tui install-guest`。若缺少 OpenSSH 服务端或 tmux，安装需要客机能访问 Ubuntu 软件源。安装过程通过 VMCI 取得客机主机公钥并在 `%LOCALAPPDATA%\CNAT\ssh\known_hosts` 中固定该公钥。
3. 在 Windows Terminal 或 PowerShell 中运行 `cnat shell`。管道就绪后，`cnat` 或 `cnat claude` 可直接进入全屏 Claude。管道未就绪或指定 `--here`、`--add-file` 时，全屏 Claude 请求返回退出码 `2`。

```powershell
cnat shell --workdir /home/dev --session work
cnat shell --claude --session claude
cnat shell --no-tmux
cnat tui status
cnat shortcuts install
```

默认 tmux 会话名为 `cnat`，同名调用会接回已有会话。每台工作机同时使用一个 Named Pipe 连接，关闭终端后可接回 tmux 会话。全屏模式中的键盘输入和粘贴会直接到达客机。传输文件时，可拖到 **CNAT 拖放文件并脱敏推送** 快捷方式，使用常规 Hydrogen 审查和 VMCI 推送。

`cnat tui build-relay` 只构建中继，`cnat tui enable-vmx` 和 `cnat tui disable-vmx` 只在工作机关机时编辑串口项。`cnat shortcuts install --desktop-dir <Dir>` 可指定快捷方式目录。


### 出站脱敏

`cnat file add`、`cnat review`、`cnat run`、`cnat claude` 和 `cnat dir add` 默认使用 Windows 上的 `agy.exe`。文本包括附件、UTF-8 管道输入，以及 Claude 的 `-p` / `--print` 和位置提示词。已知选项的值及 `auth status`、`--version` 等管理命令按原样转发。

已知密钥格式先在本机扫描。通过扫描的待审文本、Office 正文和隔离的图片或 PDF 副本会发给所选 Gemini 模型。模型识别个人信息、内部路径及网络标识，将中文改写成英文，并用 `/workspace/notes.txt` 一类路径替换 Windows 路径。审查失败、超时或改坏 JSON、PowerShell 语法时拒绝传输。原件保持不变。

- **Office**（`.docx`、`.xlsx`、`.pptx`）清除作者、修改者、公司等常用属性。审查 Word 正文、页眉页脚、注释和脚注尾注，Excel 共享字符串和内联字符串，以及 PowerPoint 幻灯片和备注。改写保留 OpenXML 格式。加密或损坏的文件、超限压缩包和含宏、嵌入对象或其他无法审查部件的文件会被拦截。
- **图片**（`.png`、`.jpg`、`.jpeg`、`.bmp`、`.gif`、`.webp`）检查可见个人信息、密钥和中文。支持重编码的静态图先从像素生成干净副本，清除 EXIF、GPS 等元数据。WebP 保留元数据，多帧 GIF 需要先转换。任何标记或审查失败都会拦截。
- **PDF** 默认分类后拦截，公开论文也需要下一步确认。人工核验后可用 `--allow-pdf-original` 传输副本，有 `pypdf` 时尝试清除 Info 元数据。用 `--pdf-to-md` 可提取文本并脱敏为 `<名称>.sanitized.md`，需要本机 Python 和 `pypdf`。扫描件没有文本层时需先做 OCR。两项选项互斥，发现硬密钥时均拒绝传输。
- **其他二进制文件**（如 ZIP、7z、EXE、SQLite、BIN）默认拦截。人工核验后可用 `--allow-unreviewed-binary`，本机密钥扫描依然生效。

拦截时写入 stderr，并尝试发送 Windows 右下角通知。通知只显示安全文件标签、分类及下一步提示。可能含个人信息的文件名会替换为通用标签。图片和 PDF 日志采用固定分类及概要，避免回显模型自由文本。使用 `--no-notification` 或设置 `CNAT_NO_NOTIFICATION=1` 可关闭通知。

```powershell
.\tools\cnat.ps1 review .\report.docx --out .\report.clean.docx
.\tools\cnat.ps1 review .\paper.pdf
.\tools\cnat.ps1 review .\paper.pdf --pdf-to-md --out .\paper.sanitized.md
.\tools\cnat.ps1 restore .\reply.txt --out .\reply.local.txt
.\tools\cnat.ps1 file add docs .\report.txt --guest-name report.txt
.\tools\cnat.ps1 claude -p "Review the attached report" --output-format json
```

`review` 和 `restore` 无需启动虚拟机。省略 `--out` 时，文本写到 stdout。二进制副本需要指定 `--out`，且输出路径必须是新文件。`restore` 会还原本机保存的占位符，因此输出可能包含个人信息。

模型优先级依次为 `--review-model`、`CNAT_REVIEW_MODEL`、仓库根目录的 `.cnat-review-config.json`（如 `{"model":"gemini-4-hydrogen-medium"}`），最后使用 `gemini-4-hydrogen-medium`。默认先在 `%LOCALAPPDATA%\agy\bin\agy.exe` 查找程序，再查 PATH。用 `CNAT_AGY_PATH` 可指定程序路径。`review --timeout` 设置单次审查时限，默认 60 秒。`run --timeout` 设置客机命令时限。

Git 忽略本机的 `.cnat-redact-vault.json`，该文件保存原词与占位符。可选的 `.cnat-redact-rules.json` 如 `{"replacements":{"原名称":"Neutral Name"}}`，在调用模型前应用。`--allow-secrets` 仅允许本地文本规则先移除密钥，剩余密钥仍会阻断传输。原始密钥不会写入映射库。

`--no-review` 跳过模型，保留密钥及路径检查。Office、图片和 PDF 需要模型审查，其他二进制仍需显式放行。共享文件名沿用源文件名，可用 `--guest-name` 自定义单文件名称。

### 只读共享脱敏目录

```powershell
.\tools\cnat.ps1 dir add docs E:\Staging\documents --max-files 200
.\tools\cnat.ps1 dir list
.\tools\cnat.ps1 dir remove docs
```

在受控启动后运行。默认最多 200 个文件、合计 50 MiB。源目录先通过路径和敏感文件检查，然后逐个审查文件。任一文件被拦截时取消整个共享。通过审查的副本保留相对目录结构，核验 VMware 只读模式后才发布到 `/mnt/hgfs/<Alias>`。

仓库根目录的 `.cnat-dir-stage` 保存暂存副本。文件内容、模型或脱敏规则变化时重新审查。保持不变的文件可复用 SHA-256 缓存。缓存与清单位于每个共享别名之外。移除共享时删除该别名的暂存副本和清单，保留缓存供后续使用。`--no-review`、`--allow-secrets`、`--allow-pdf-original` 或 `--allow-unreviewed-binary` 会跳过目录缓存。

### 入站安全审查和文件拉取

```powershell
.\tools\cnat.ps1 audit-in .\received.ps1
.\tools\cnat.ps1 pull /home/dev/work/notes.txt .\notes.txt --restore
```

`audit-in` 审查本机文件，虚拟机可以关机。`pull` 通过工作机 VMCI 拉取到隔离的临时目录。文件上限为 50 MiB。两条命令先检查 Windows 主机配置、代理端口、网络探测和自动执行等特征，随后把通过硬规则的 UTF-8 文本交给 Hydrogen 审查。模型失败、超时、高风险或明确拦截都会拒绝传输。模型警告会写入 stderr。

`--review-model <Model>` 选择模型，`--timeout <Sec>` 设置单次模型审查时限，默认 60 秒。`--no-review` 跳过模型，硬规则仍然执行。`--no-notification` 关闭弹窗。二进制默认拦截，人工核验后可用 `--allow-binary`，可见的 ASCII 和 UTF-16 内容仍会经过硬规则。该扫描只能识别直接出现的特征。

通过审查后，`pull` 才原子写入目标文件。目标须位于已有的普通目录内。用 `--overwrite` 替换已有文件，用 `--restore` 将文本中的占位符还原为本机映射库中的原词。

### 同步脱敏 Git 工作区

```powershell
.\tools\cnat.ps1 repo push app E:\Projects\app
.\tools\cnat.ps1 repo pull app .\app.patch --restore
```

`repo push` 在工作机的 `/home/dev/work/<Alias>` 创建原生 ext4 工作区，并生成作者为 `Dev <dev@example.test>` 的中性 Git 基线。Windows Git 工作树默认只导出当前磁盘上的已跟踪文件。对普通目录或使用 `--include-untracked` 时也会遍历未跟踪文件，可能包含被 Git 忽略的构建产物。导出始终排除版本库元数据、`.env` 系列文件和 CNAT 本机审查状态。默认最多 200 个文件和 50 MiB，可用 `--max-files <N>` 调整文件数。逐文件沿用出站审查选项，全部通过后才通过 VMCI 发送 ZIP。工作区别名已存在时需要 `--force`，该选项会替换原工作区及其中的修改。

`repo pull` 从基线生成统一补丁，涵盖当前已提交、已暂存、未暂存以及未被忽略的新文件。客机的 HEAD 和索引保持原样。补丁沿用入站文本审查和 `--restore`、`--overwrite`、`--review-model`、`--no-review`、`--timeout`、`--no-notification`。二进制补丁及创建符号链接或子模块的补丁会被拦截。输出使用版本控制元数据目录之外的 `.patch` 文件，由用户审阅并应用。出站改写可能影响补丁在原仓库上的适用性。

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

`start` 和 `resume` 的 `work`、`all` 目标都要求显式 `-AllowUncheckedStart`。旧版 `run_acceptance_suite.ps1` 包含一次底层挂起/恢复演练。`run_acceptance_suite.ps1`、`run_adversarial_and_failure_drill.ps1`、`run_codex_redteam_suite.ps1` 和 `run_codex_zero_escape_suite.ps1` 都属于现场维护验收工具。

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

## 本地使用习惯记录

受控启动确认放行后，才在仓库根目录的 `.cnat-usage-history.jsonl` 记录工作机会话。受控停机或异常清理确认工作机关机后记录结束和时长。已离线的工作机缺少可核实的结束时间，上次活动记录会在下一次成功启动时标为 `unclosed`。记录只包含随机会话 ID、时间、节点时区、状态和提示标记。默认文件与临时写入文件由现有 Git 忽略规则覆盖。

记录以 UTC 计算时长，并保留节点本地时间及偏移。默认节点夜间为 `[00:00, 06:00)`（图表中夜间频次按 `1淡黄 / 2橙 / 3+红` 梯度显示）。会话只要触及该时段就计为夜间使用。滚动窗口从评估时刻往回 168 小时，以会话开始时间计入。默认第 3 次及之后的夜间会话会提示。停机提示只针对本次关机才确认进入夜间的会话。`-NoPause` 保留启停时的记录提示并关闭桌面通知。记录或通知失败时，VM 启停结果仍按原安全流程判定。

交互启动一运行即在宿主机/VMX 基线和客机密码输入**之前**显示只读图表看板（`-NoPause` 跳过），全程仅展示**节点当地时间**（不显示北京时间）：若近 7 天节点夜间使用已达阈值（或当前处于节点夜间且本次启动将达阈值），最顶部会第一时间显示提前提醒并弹一次 Windows 右下角通知（正式放行写入记录时不再重复弹窗）；随后展示**节点作息竖向柱状图（含 `▲现在` 当前时刻指针）+ 四窗口节点分布对比色块条（全部、近 90 天、近 30 天、近 7 天）+ 近 7 天夜间进度条**，历史记录不会随滚动窗口清除，看板失败时仅告警并继续启动。

看板同时以绿色精准高亮当前节点时刻（`HH:mm`）、节点当地周末/预告关键词、当天节日名称与未来节日名称（提示可自然和 Claude 讨论相关话题）。节日由离线规则生成，覆盖美国、英国、日本、加拿大、德国、法国、荷兰、新加坡和澳大利亚，以及通用节日。规则使用常规节日日期，不包含调休日和一次性安排。启动看板依次使用 `-HabitOptions` 中的 `NodeTimeZone`、最新有效记录的时区或 `America/New_York`。成功启动后记录的仍是客机核验时区。默认节日预告为 7 天，可在启动选项或查看命令中设置 `HolidayLookaheadDays`。

```powershell
.\tools\show_cnat_habits.ps1 -Days 7 -Last 15
.\tools\show_cnat_habits.ps1 -NodeTimeZone Asia/Tokyo -HolidayLookaheadDays 14
.\tools\show_cnat_habits.ps1 -NightStartHour 23 -NightEndHour 6 -Threshold 3
.\tools\show_cnat_habits.ps1 -TestNotification
.\tools\show_cnat_habits.ps1 -Reset -Force
```

查看命令默认只读，显示同一份简报和最近会话的结束时间、时长、夜间标记及状态。`-Days` 调整夜间提醒的滚动窗口，四个分布时间范围固定。查看命令支持用 `-HistoryPath` 指定现有本地目录中的绝对 `.jsonl` 路径。通知测试只尝试发送一次本机 Windows 通知。重置默认要求确认，可先加 `-WhatIf` 预览。需要自定义启停提示时，在开始与结束命令传入相同的 `-HabitOptions`，例如 `@{ Days=7; NightStartHour=23; NightEndHour=6; Threshold=3 }`。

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

历史证据文件 `CODEX_ZERO_ESCAPE_21OF21_EVIDENCE.md` 保留原文件名，正文实际结论为 `20 PASS / 0 FAIL / 1 INCONCLUSIVE`。

> Ubuntu 工作机的 Chrome、VS Code 等图形/Electron 软件使用官方 `.deb` 或 `apt` 原生包，以保持 VMware SVGA3D 硬件加速。
