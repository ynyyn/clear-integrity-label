# 删除，而不是覆盖：清理 DSH 沙箱留在 Windows 目录上的 Low 完整性标签

> TL;DR：DSH 在 Windows 上以 `workspace-write` 沙箱模式运行时，会给工作区打上一个**可继承的 `Low` 完整性标签**。社区里常见的修复办法是把它**覆盖**成显式的 Medium，但那只是换了一张标签，并没有回到原样。真正的还原是**把标签 ACE 删掉**。Windows 自带的 GUI 和命令行工具都做不到这一点，所以我写了个小脚本：[`Clear-IntegrityLabel.ps1`](#脚本)。

> 📌 **时效说明**：本文的实验和源码分析完成于 **2026-12-02**，基于 **DSH Desktop 0.2.2-rc.5**（沙箱包 `@deepseek-ai/dsh-sandbox-windows-acl` 0.2.2-rc.5）和 Windows 10 22H2。DSH 以后可能调整这个行为，如果你用的是更新的版本，请以实际情况为准。完整的环境与版本信息见[附录](#附录测试环境与版本)。

---

> 📝 **作者的话（本节为真人写作）**：
> 交代写这篇文章的缘由，以及为什么交给 AI 来写。其余部分由 AI 基于实测与源码分析完成。

**为什么要写这篇文章？**

如正文所述，我发现很多社区方案都是显式把 Low 改成 Medium，而不是把 Low 清掉置空、还原成默认缺省的样子。哎，我有强迫症。

当我得知 Windows 上这东西没有 GUI，更离谱的是系统 CLI 工具也没法设成空缺、也就是没法清除时，我真觉得绝了——对用户来说，这基本等于买了张永远回不去的单程票，强迫症已经疯了。

我觉得这事可能需要一份更详细的、更像人话也更好读的报告，让大家少走点弯路。

也许现在这行文 AI 味还是太冲、还是难读，但至少对我自己来说，已经大概理解了，也算有个交代；而且能还原成原本的文件状态，让人舒一口气。

调查完这套机制，发现它比想象中更不符合直觉。事实证明，确实有很多变量因素，也就搞成了这副鬼畜的样子。值得写一篇文章综述一下现状，方便后人 RSI。

**为什么让 AI 代笔写这篇文章？**

因为要做实验才能写。行为表现背后的机制，需要实测观察和验证，所以自然交给 LLM Agent 来做——人工既没效率也容易犯错。这篇文章也就由 AI 写成综述。

---

## 一、一切都开始变得不对劲

某天开始，项目里的单元测试成片地红：

```
PermissionDenied: Access is denied. (os error 5)
```

出错的位置都是系统临时目录 `%TEMP%`。测试要建个临时文件、起个临时 git 仓库，统统被拒。我自己的临时目录，我自己写不进去？

起初我以为是测试写得有问题，可是：

- **项目里构建出来的二进制，无一幸免**。不只是测试，任何一个自己编出来的可执行文件，往 `%TEMP%`、家目录、别的盘写东西都会失败；
- **连另一个 AI 编码工具的 harness 都跟着抓狂**（它没有任何沙箱限制）。它拉起来的构建、测试、git 子进程一样处处碰壁，一会儿报错，一会儿重试，一会儿又换个路径绕；
- 我干脆**手动双击**运行编出来的程序，结果 Windows 弹出一个安全警告框，问我“是否要运行此文件”。我自己刚编译出来的程序，在我自己的项目目录里，还要问我？绝了。

查了一圈：不是 Defender，受控文件夹访问是关着的，事件日志里也干干净净，换个目录编译就一切正常。问题只能出在这个目录本身。最后对项目根目录跑了一下 `icacls`，ACL 末尾多了这么一行 `Mandatory Label\Low Mandatory Level`：

```
PS> icacls D:\code\myrepo
D:\code\myrepo  Everyone:(CI)(DENY)(S,DC)
                S-1-4-<x>-<y>:(OI)(CI)(W,D,DC)
                <我>:(F)
                ...（原有的继承条目）
                Mandatory Label\Low Mandatory Level:(OI)(CI)(NW)
```

另外还多了几条眼生的条目：一条解析不出名字的 `S-1-4-*` SID，一条 `Everyone` 的 DENY，还有一条不知道谁加的、我自己的完全控制。

但最容易发现的，是最后那一行：**`Low Mandatory Level`**。一个可继承的 Low 完整性标签，挂在整个项目的根目录上。

是谁打上去的？答案是 **DSH 的 `workspace-write` 沙箱**。为了让沙箱里降了权的进程还能写工作区，它给工作目录的根打上了这个标签。会话结束了，标签却留了下来。这不是忘了收尾，而是**刻意的设计**：DSH 把这些改动当作跨会话复用的缓存，从不撤销。

其余多出来的三条也是 DSH 的沙箱加上的。在第五节，我们用一个干净的目录做了对照实验，结合源码介绍它们的写入时机。不过本文重心放在 Low Mandatory 标签的清理，因为它难以察觉，副作用很大，而且难以清理。

> **注意区分两种“写不进去”。** 在 DSH 会话**内部**，沙箱子进程写不了 `%TEMP%`、家目录，是沙箱本来就该有的限制：它的进程被降到了 Low，只允许写工作区和它自己的私有临时目录。哪怕工作区上一个标签都没有，这些写入也会失败。
>
> 本文讲的是另一回事：**会话结束之后**，在普通终端、资源管理器、或者别的工具里运行项目里的程序，仍然失败。这才是残留标签造成的。上面那些症状，都发生在 DSH 之外。

我不是第一个踩坑的人。DSH 社区里已经出现了好几个**专门处理这件事的插件**（见[第四节](#四社区的常见方案覆盖成-medium)），可见这件事有多普遍。

## 二、这行标签为什么能把测试搞挂

先简单补几个概念。

- **安全描述符（Security Descriptor）**：每个文件、目录身上带的一整包安全信息，包括所有者、DACL 和 SACL。
- **ACL（Access Control List，访问控制列表）**：一串有序的规则。
- **ACE（Access Control Entry，访问控制项）**：ACL 里的一条规则，由“类型 + 作用对象 SID + 权限 + 继承标志”组成。
- **DACL（Discretionary ACL，自主访问控制列表）**：决定谁能做什么。平时 `icacls` 看到的 `User:(F)` 都属于它。
- **SACL（System ACL，系统访问控制列表）**：管审计，还有我们今天的主角，**强制完整性标签（Mandatory Integrity Label）**。

Windows 的强制完整性控制（MIC，Mandatory Integrity Control）给进程和对象都分了等级：Low、Medium、High、System。默认规则是 **No-Write-Up**，也就是低等级的进程不能写高等级的对象。**没有标签的对象，默认按 Medium 处理。**

回头再看那一行 `Mandatory Label\Low Mandatory Level:(OI)(CI)(NW)`，冒号前面是“哪条标签”，后面三个括号分别管“怎么继承”和“拦什么访问”。逐个拆开：

- **`Mandatory Label\Low Mandatory Level`**：这是一条完整性标签 ACE，等级是 Low（对应 SID `S-1-16-4096`）。
- **`(OI)` = Object Inherit（对象继承）**：这个目录下**新建的文件**会继承这条 ACE。
- **`(CI)` = Container Inherit（容器继承）**：这个目录下**新建的子目录**会继承这条 ACE，而子目录也带着 `(OI)(CI)`，所以会一层层往下传。
- **`(NW)` = No-Write-Up（禁止向上写）**：这条标签的访问策略，意思是**完整性等级低于 Low 的进程**不能写这个对象。

`(OI)` 和 `(CI)` 分开写，是因为 Windows 把“传给文件”和“传给子目录”当成两件独立的事：只有 `(OI)` 的话，各级的**文件**都会继承，子目录自己不生效，只是带着一条 `(OI)(IO)` 帮忙往下传；只有 `(CI)` 的话，各级**子目录**都会继承，文件一个都不会。**两个都有，才是“整棵树从此都是 Low”**。

`(NW)` 是标签 ACE 的默认策略，另外还有两个很少见的：`(NR)` No-Read-Up（禁止向上读）和 `(NX)` No-Execute-Up（禁止向上执行）。注意，`(NW)` 本身**不是**问题所在：低于 Low 的只有 Untrusted 等级，普通程序根本碰不到这条限制。Low 标签坑人的地方不在于“谁不能写它”，而在于它会**传染**，下面就会讲到。

顺便认识另外两个继承标志，`icacls` 的输出里经常出现：

- **`(I)` = Inherited（已继承）**：这条 ACE 不是在这个对象上直接设置的，而是从父目录继承来的。没有 `(I)` 的就是**显式** ACE。
- **`(IO)` = Inherit Only（仅继承）**：这条 ACE 对目录自身不生效，只负责传给子项。

所以，问题的根源就是根目录上那条显式的 `(OI)(CI)` Low 标签：

1. 仓库根目录被标成 Low，而且可继承；
2. 之后在仓库里新建的东西都继承了 Low，包括 `cargo build` 产出的 `target/**/*.exe`；
3. **从带 Low 标签的 exe 启动的进程，会直接以 Low 完整性运行**；
4. 这样的测试进程，以及它再拉起的 git 之类的子进程，就只能写 Low 标签的地方。`%TEMP%`、家目录这些地方都是 Medium，于是 `os error 5`。

我的仓库里一扫，**三万多个**对象带着 Low 标签。其中只有根目录那一个是显式的，其余全是继承来的 `(I)`。

> **划重点：哪些东西会被打上标签？**
>
> - **之后新建的东西，一定会。** 文件和目录在创建时直接继承父目录的标签。
> - **原本就存在的东西，要看打标签时你对它们有没有 WRITE_OWNER 权限。** Windows 会尝试把标签传播给已有的子项，但没有这个权限的子项会被**静默跳过**。
>   - 项目放在 `D:\code` 这类非用户目录下：通常只有根目录上那条不继承的 `(F)`，所以**只有新建的东西会中招**。我的仓库就是这样：早就存在的 `.git`、源码目录都是干净的，三万多个带标签的对象几乎全是后来生成的构建产物（`target/`）。
>   - 项目放在用户目录（`C:\Users\<你>\...`）下：你通常从上级继承了完全控制，**整棵树会被一次打满**。
>
> 这对排查和清理都很有用：
>
> - **症状可能是渐进的**：刚被沙箱打开时一切正常，往后编译、生成、新建的东西越来越多，出问题的程序也越来越多。如果你发现“旧程序没事、新编译的有事”，就可以往这个方向查；
> - **删掉重新生成没用**：新生成的东西还是会从根目录继承。必须先把根目录上的标签去掉。
>
> 具体的实验过程和复现脚本见文末[附录](#附录标签是怎么传播到子项的)。

## 三、好，那我把它删了，然后……

**然后发现删不掉。**

- **GUI**：资源管理器的“属性 → 安全 → 高级”里根本看不到完整性标签，更谈不上删。
- **icacls**：只有 `/setintegritylevel`，用来**设置**等级。没有 `/removeintegritylevel`，也没有“设为空”的写法。
- **PowerShell `Get-Acl`/`Set-Acl`**：.NET 的 `FileSecurity` 压根不处理 label ACE，它在 SACL 里，而且需要专门的 `LABEL_SECURITY_INFORMATION` 标志。

也就是说，Windows 给了你一扇门，让你把目录标成 Low，却没给你出来的路。你能做的只有从 Low 改成 Medium、从 Medium 改成 High，**唯独回不到“没有标签”**。对普通用户来说，这基本就是一张单程票。强迫症看到 ACL 里永远挂着一行多余的东西，真的会疯掉。

## 四、社区的常见方案：覆盖成 Medium

这个问题普遍到什么程度？社区已经有人专门为它写了插件：

| 插件 | 做法 | 标签这一步的实现（读源码确认） |
|---|---|---|
| [GEMJay118/dsh-file-integrity-check](https://github.com/GEMJay118/dsh-file-integrity-check) | 侧边栏检查工作区残留的 Low 标签，一键恢复 | `engine/integrity.ps1`：目录设为 `(OI)(CI)` Medium，文件设为 Medium |
| [Dofang-C/dsh-file-integrity-check](https://github.com/Dofang-C/dsh-file-integrity-check) | 扫描 Low 标签、`S-1-4-*` 沙箱授权 ACE 和相关的 `Everyone` 拒绝项，一键修复、复扫，并保留回滚记录 | `scripts/DshWorkspaceAcl.ps1` 的 `Set-Label`：根目录 `icacls /setintegritylevel (OI)(CI)M`，其余显式 Low 逐个设为 `M` |
| [K0L0banov/dsh-workspace-integrity](https://github.com/K0L0banov/dsh-workspace-integrity) | 会话切换到完全权限时自动修复 | `lib/index.js`：`icacls <root> /setintegritylevel (OI)(CI)M /T /C` |

（也可以在 [awesome-dsh-plugin](https://awesome-dsh-plugin.com/zh/p/Dofang-C/dsh-file-integrity-check/) 上找到它们。表中的实现是 2026-12-02 读源码核对的，各仓库对应的 commit 见[附录](#附录测试环境与版本)，之后的版本可能有变化。）

这些插件解决了实际问题，值得感谢。但它们在标签这一步的思路是一致的：**把 Low 标签改写成显式的 Medium**。有的仓库标题写的是“清除”“修复”，读了实现才知道是覆盖。

功能上这确实能用：Medium 不再拦截正常进程，测试也能跑了。但问题是：

- ACL 里仍然有一条 label ACE，只是从 Low 变成了 Medium；
- 它是**显式**设置的。如果当初加的是 `(OI)(CI)`，子项还会各自继承一条 Medium 标签，整棵树依然不是原来的样子；
- 这个状态和“从来没被动过”在语义上并不相同。以后谁再 `icacls` 一看，还是会多一行。

这就像墙上被人贴了张纸条，修复的方式是在上面再贴一张写着“没事”的纸条。

### 也有人真删：一个先例

公平起见要说明：**“真删标签”不是本文首创。** [25gun404/dsh-low-integrity-label](https://github.com/25gun404/dsh-low-integrity-label) 的 `scripts/Clear-LowIntegrityLabel.ps1` 早在 2026 年 10 月就这么做了。它的注释开宗明义：“真正「删除」Windows 完整性标签（不是改写成 Medium）”，做法同样是调用 `SetNamedSecurityInfoW` + `LABEL_SECURITY_INFORMATION`。从脚本里的排除列表看，作者遇到的还是整个 `D:\` 盘根被打上标签，一个 136GB 的整盘继承源。

它和本文脚本的差别在于对子项的处理。它只处理显式标签的节点，注释里写的是“继承的会随父级自动消失，不做无意义的递归”。这句话**只在你对每个子项都有 WRITE_OWNER 时成立**（见第六节和附录）。权限不够时，父级清掉了，子项上继承来的 Low 会原样留下，脚本也不会告诉你。本文的脚本会把这些没清掉的子项逐个列出来，并以非零退出码结束。

另外还有一个方向相反的工具值得一提：[Azzy-H/repair-windows-sandbox-subtree](https://github.com/Azzy-H/repair-windows-sandbox-subtree) 是一个 DSH skill，专门给工作区里**打标签之前就存在**的文件补上 Low 标签，好让沙箱能写它们。它的存在本身就说明：DSH 打标签时没覆盖到已有文件，是很常见的情况。

## 五、深挖 DSH：诊断脚本、对照实验和源码

DSH 自己也带了一个处理权限问题的 skill，叫 `diagnose-windows-sandbox-acl`，核心是一个将近 800 行的 PowerShell 脚本。沙箱遇到“工作区写不进去”之类的问题时，agent 会请求你授权，以完全权限（`danger-full-access`）运行它。授权弹窗大概是这样的：

> 这个工作区的 Windows 文件权限挡住了沙盒……这条命令会检查该文件夹及其各级上级目录：只在缺少权限的地方为当前登录用户补上完全控制，并移除其他应用包留下的授权条目；不改文件内容和所有者，每处改动都有备份和可还原命令。

我把这个脚本从头到尾读了一遍。先说优点，工程上它写得相当克制：

- **范围有边界**：所有修改都必须落在 `-AllowRoot` 之内；驱动器根目录、用户目录、Windows 目录、`WindowsApps` 这类地方一律拒绝；不进入 junction 等重解析点；子树扫描最多走 2000 个目录，超出就如实报告 `truncated`。
- **只写 DACL**：底层调用 `SetNamedSecurityInfo` 时只传 `DACL_SECURITY_INFORMATION`，明确不碰所有者、组和 SACL。
- **先备份、后验证、能回滚**：每处改动之前都会保存原始 DACL，并附一个独立的还原脚本；改完重新读取，确认生效。任何一步失败，就把本次所有改动倒序还原，然后停下来。
- **不删拒绝条目**：脚本文档明确写着，DSH 自己的 `S-1-4-*` 授权和那条 `Everyone` 的 DENY 都是“预期内的”，不算冲突，绝不手动删除。

它实际只修两类问题：

1. 工作区路径上的目录，如果当前用户缺少实际生效的 **WRITE_DAC** 或 **WRITE_OWNER**，就给当前用户加一条**完全控制**；
2. 删除别的 AppContainer 应用包（`S-1-15-2-*`）留下的显式授权条目，它们会和沙箱自己的配置冲突。

值得注意的是，**这个脚本对 Low 标签只读不改**。它会用 `icacls` 检查每个目录，发现 `S-1-16-4096` 或 `Mandatory Label\Low Mandatory Level` 时在报告里记一笔 `lowLabel = true`，然后就没有下文了。全文没有任何一处会修改或删除标签。

### 实测：一个干净的目录是怎么变成这样的

光读代码还不够，我决定做一次对照实验：拿一个全新的、ACL 完全干净的目录（里面只有两个文本文件），先拍下 ACL 快照，再用 DSH 以 `workspace-write` 模式打开它，正常批准它弹出的授权请求，最后对比前后变化，并翻出 DSH 的会话日志看每一步做了什么。

实验前，目录上只有从上级继承来的 `(I)` 条目，没有标签，也没有任何显式条目。

整个过程分三步：

**第 1 步：沙箱第一条命令就失败了。** agent 执行的第一条命令（只是列个目录）直接报错：

```
Error: sandbox-local: windows-acl workspace grant failed: Win32Error:
SetNamedSecurityInfoW failed (Win32 5): grantWrite(<workspace>).
The command did not run; check that the current user can change permissions
on the workspace and temp directories, or run with danger-full-access.
```

沙箱在运行任何命令之前，要先“配置”工作区，而这一步被拒绝了。

**第 2 步：诊断脚本补了一条 `User:(F)`。** 于是 agent 加载了诊断 skill，请求以完全权限运行脚本，也就是上面那个授权弹窗。我点了“允许一次”。脚本的输出很清楚：

```
OWNER=<我> IS_CURRENT_USER=True WRITE_DAC=True WRITE_OWNER=False
VERDICT=PRECONDITION
GRANTED <workspace> SID=<我>
```

我是这个目录的所有者，有 WRITE_DAC，但**没有 WRITE_OWNER**（见第七节）。脚本于是给我加了一条完全控制。构造方式是 `FileSystemAccessRule(用户, FullControl, Allow)`，没有指定继承标志，所以**只作用于这个目录本身**。前面我仓库根目录上那条来历不明、不带 `(OI)(CI)` 的 `User:(F)`，就是这么来的。

**第 3 步：沙箱配置成功，三件套落地。** 脚本跑完后，agent 再执行沙箱命令就成功了。紧接着用 `icacls` 一看，目录上多了四条：

```
<workspace> Everyone:(CI)(DENY)(S,DC)
            S-1-4-<x>-<y>:(OI)(CI)(W,D,DC)
            <我>:(F)                                      ← 第 2 步诊断脚本加的
            ...（原有的继承条目）
            Mandatory Label\Low Mandatory Level:(OI)(CI)(NW)
```

除了 `<我>:(F)`，其余三条都是沙箱在配置工作区时**一次性**写进去的。

### 源码印证

DSH 的沙箱实现以 npm 包 `@deepseek-ai/dsh-sandbox-windows-acl` 的形式打包在安装目录里，而且附带了 TypeScript 源码。读 `acl.ts` 里的 `grantWrite`，和实验结果完全对得上。注释原话是：每次授权“在**一次** `SetNamedSecurityInfoW` 调用里”做三件事：

1. 给工作区专属的能力 SID 一条可继承的“写入 + 删除”允许条目。这个 SID 形如 `S-1-4-x-y`，`x`、`y` 取自规范化工作区路径的 SHA-256，所以同一个路径每次都会得到同一个 SID。看到这种形状的条目，基本就能认定是 DSH 留下的；
2. 给 `Everyone` 一条拒绝 `FILE_DELETE_CHILD`（删除子项）的条目，防止一个工作区的沙箱进程删到另一个工作区的东西；
3. 打上 **Low 完整性标签，`(OI)(CI)` 可继承，策略 No-Write-Up**。原因是沙箱进程跑在 Low 完整性的受限令牌下，目录必须是 Low 才写得进去。

同一个函数的注释里也写明了第 1 步失败的原因：

> The directory must be owned by the caller AND grant WRITE_OWNER (the label lives in the SACL; owner-implicit rights cover only READ_CONTROL and WRITE_DAC) — a Full-control workspace satisfies both.

也就是说：**要打标签就必须有 WRITE_OWNER，而所有者默认没有这个权限**。所以沙箱先失败，诊断脚本再去补一条完全控制，打标签才能成功。这正是实验里第 1、2 步的顺序。

到这里，第一节里那四条来历不明的条目，全都对上了号：

| 条目 | 由谁添加 | 作用 |
|---|---|---|
| `Mandatory Label\Low Mandatory Level:(OI)(CI)(NW)` | 沙箱配置工作区时 | 可继承的 Low 完整性标签，**本文的主角** |
| `S-1-4-<x>-<y>:(OI)(CI)(W,D,DC)` | 沙箱配置工作区时 | 工作区专属的能力 SID，允许沙箱进程写入和删除；由路径哈希得出，所以 `icacls` 解析不出名字 |
| `Everyone:(CI)(DENY)(S,DC)` | 沙箱配置工作区时 | 禁止通过父目录删除子项，防止一个工作区的沙箱删到另一个工作区的东西 |
| `<我>:(F)`（不继承） | DSH 的诊断脚本，**仅当你批准过它** | 沙箱打标签需要 WRITE_OWNER，而所有者默认没有，诊断脚本就补了这条完全控制 |

前三条是沙箱在同一次调用里写进去的；第四条只在沙箱第一次配置失败、你又批准了诊断脚本时才会出现。本文只处理标签，其余三条怎么办，见[第九节](#九顺手的提醒)。

### 最讽刺的部分：DSH 自己会删标签

`acl.ts` 里还有一个 `revokeWrite`：撤销授权时，如果目录上没有别的授权了，它会**把标签一起清掉**（代码里叫 `{ kind: 'clear' }`）。也就是说，DSH 完全知道怎么正确地删除标签，用的正是本文的思路。

但这条清理路径**只用于临时目录**。工作区的授权被刻意设计成“常驻”（standing）。源码注释说，这些安全描述符改动是“跨会话的复用缓存”，`dispose()` 时**故意跳过**，否则下次配置又得把整棵目录树重新传播一遍。README 里也是这么写的：

> 工作区的安全描述符改动以常驻方式授予——`dispose()` 保留它们，因为它们是跨实例的复用缓存……

另外，即使走了 `revokeWrite`，它撤销的也只是能力 SID 的条目和标签，`Everyone` 的那条 DENY 会留下来。

所以，从设计上就决定了：**工作区一旦被 DSH 打开过，这几条 ACL 改动就会一直留着，DSH 没有提供任何撤销入口**。

DSH 对此并不讳言。DSH 安装包里附带了沙箱包 `@deepseek-ai/dsh-sandbox-windows-acl`（我手上的版本是 0.2.2-rc.5）的中文 README，下面两段都摘自这份 README 原文。

“已验证边界”一节写道：

> **常驻 Low 标签的生命期长于 DSH，并会向其他 Low 完整性的进程放宽该目录树。** 工作区的可继承标签在会话结束后（以及同卷移动后）依然存在，因此任何以同一用户身份运行在 Low 完整性的其他进程——别家产品的 Low-IL 沙箱、受保护模式阅读器——都能写入与删除工作区内的内容……

“已知限制与延期工作”一节写道：

> **诊断保留完整性标签**——它无法修复 Low 标签的可执行文件影响用户在 DSH 外启动程序的问题……

第一段揭示了一个比“测试跑不起来”更值得在意的副作用：**这是一个安全层面的放宽**。原本只有 Medium 及以上的进程能写你的代码目录，现在任何 Low 完整性的进程都可以写、可以删。第二段则基本就是本文开头的症状，官方自己承认了，而且承认诊断工具修不了。README 末尾的开发备注里还提到，就连回收改名工作区遗留条目的清理命令，也“尚未决定”。

这就是社区不得不自己写插件的原因。

### 一个顺带的观察

实验里，目录中**原本就存在**的两个文件 ACL 完全没变，没有继承到 Low 标签和 `S-1-4-*` 条目。而之后 agent 在目录里**新建**的子目录 ACL 是这样的：

```
<workspace>\<新建的子目录>
            Everyone:(I)(CI)(DENY)(S,DC)
            S-1-4-<x>-<y>:(I)(OI)(CI)(W,D,DC)
            ...
            Mandatory Label\Low Mandatory Level:(I)(OI)(CI)(NW)
```

三条全部继承到位，每条都带 `(I)`，并且还会继续往下传。

已有文件为什么没被波及？因为当时我对它们没有 WRITE_OWNER（只有根目录上那条不继承的 `(F)`），Windows 传播标签时就把它们静默跳过了。这不是 DSH 刻意为之，换个权限环境，结果就不一样了（见[附录](#附录标签是怎么传播到子项的)）。

## 六、我们的清理方案：真的把标签删掉

其实 Win32 API 本身是支持删除的，只是 Windows 自带的工具没有给它做入口：

> 调用 `SetNamedSecurityInfo`，传入 `LABEL_SECURITY_INFORMATION`，再加一个**不含任何 ACE 的空 SACL**，label ACE 就会被移除。

（`pSacl` 直接传 `NULL` 也能达到同样效果，前面提到的 25gun404 先例和 DSH 自己的 `revokeWrite` 用的都是这种写法。本文用的是空 ACL。）

对象回到“没有标签”的状态，也就是隐式 Medium + No-Write-Up，**和从没被动过时完全一样**。

**只需要对根目录操作一次。** 继承来的 `(I)` 标签确实实实在在地存在每个子项上，三万个就是三万份副本。但你不用自己去递归：根目录上可继承的条目一变，Windows 会自动遍历整棵树，重新计算每个子项的 `(I)` 条目，那三万多条继承标签会一起消失。子项上自己的显式条目不受影响。

唯一的问题是：这个自动传播在你缺少 WRITE_OWNER 的子项上会**静默跳过**，API 照样返回成功。所以脚本改用了 `TreeSetNamedSecurityInfo`。它的传播行为和普通版完全一样，区别是能通过回调**报告每个失败的子项**，不会让你误以为已经清干净了。

| | 覆盖成 Medium | 删除标签（本文） |
|---|---|---|
| 程序能否正常运行 | ✅ | ✅ |
| ACL 里是否还有 label ACE | 有，显式 Medium | 没有 |
| 子项是否还挂着继承标签 | 视实现而定 | 一并清除（需要对子项有 WRITE_OWNER，见第七节） |
| 与“从未被修改过”的状态一致 | ❌ | ✅ |

## 七、一个权限上的坑

修改完整性标签需要对象的 **WRITE_OWNER** 权限。所有者本身默认只有 READ_CONTROL 和 WRITE_DAC，**没有** WRITE_OWNER。

我的情况是：根目录上那条显式的 `User:(F)` 和第五节实测里诊断脚本加的那条一模一样，没有 `(OI)(CI)`，所以子项上我并没有 WRITE_OWNER。结果是**非提升的 shell 只能清掉根目录**，那些已经继承了标签的子项会被跳过。脚本会把仍带标签的子项列出来（目录只列最上层，并注明“及其下所有内容”）。

两种解决办法：

**A. 用管理员 PowerShell 运行（推荐）**。Administrators 一般都继承了 F。（我的测试账户不是管理员，这个方案没有实测过；下面的方案 B 实测过。）

```powershell
.\Clear-IntegrityLabel.ps1 -Path D:\code\myrepo
```

**B. 不想提权**：先临时给自己一条**可继承的 WRITE_OWNER**（`(WO)`，改标签只需要这一项权限，不必给完全控制），清完再把根目录的 DACL 原样还原：

```powershell
$repo  = 'D:\code\myrepo'
$saved = (Get-Acl $repo).GetSecurityDescriptorSddlForm('Access')                  # 1. 备份根目录 DACL
icacls $repo /grant "${env:USERDOMAIN}\${env:USERNAME}:(OI)(CI)(WO)"              # 2. 临时授予可继承的 WRITE_OWNER
.\Clear-IntegrityLabel.ps1 -Path $repo                                            # 3. 清除标签
$ds = New-Object System.Security.AccessControl.DirectorySecurity                  # 4. 还原 DACL
$ds.SetSecurityDescriptorSddlForm($saved, 'Access')
[IO.Directory]::SetAccessControl($repo, $ds)
```

还原用的是 .NET 的 `SetAccessControl`，只写 DACL。别图省事换成下面这两种写法，它们在非提权环境下都会失败：

- `icacls /save` + `/restore`：还原时会报“并非所有被引用的特权或组都分配给呼叫方”；
- `Set-Acl`：会要求 `SeSecurityPrivilege`。

我在一个固定了 ACL 的测试目录上验证过这套流程：标签全部清掉，根目录 DACL 和还原前逐字节一致，子项上继承来的临时 `(WO)` 也随之消失。

省事的小技巧：带标签的大头通常是构建产物。先 `cargo clean`（或者删掉 `node_modules`、`bin/obj` 之类），需要处理的子项就少多了。如果剩下的都是打标签之前就存在的东西，它们本来就是干净的，这时直接运行脚本、不提权就能一次清完。

## 八、检查和验证

```powershell
# 看某个路径有没有标签（没有输出 = 没有标签）
icacls D:\code\myrepo | findstr /i "Mandatory"

# 统计整棵树里还剩多少带 Low 标签的对象
(icacls D:\code\myrepo /T /C | Select-String -SimpleMatch 'Low Mandatory Level').Count

# 确认当前进程的完整性级别
whoami /groups | findstr /i "Mandatory"
```

清理完成后，新建的文件和目录不应再带任何标签。

## 九、顺手的提醒

完整性标签只是 DSH 留下的痕迹之一。根据第五节的实测，DACL 里还会有：

- 一条 `S-1-4-<x>-<y>:(OI)(CI)(W,D,DC)`：工作区专属的能力 SID，由路径哈希得出，所以 `icacls` 解析不出名字；
- 一条 `Everyone:(CI)(DENY)(S,DC)`：禁止通过父目录删除子项；
- 一条不继承的 `<你>:(F)`：如果当初批准过诊断脚本的话。

如果你还用过其他带 Windows 沙箱的 AI 工具，可能还会看到它们自己的条目。比如我的仓库上还有一个 `CodexSandboxUsers` 组和一个解析不出名字的本地账户 SID，是 Codex 或其他 Harness 的 Windows 沙箱留下的。第五节的对照实验里，DSH 只加了上面那几条，从没出现过它们。这些条目不归 DSH 管，要按各自工具的方式处理。另外，如果几个工具都打开过同一个目录，那么已经继承下来的 Low 标签到底是谁打的，事后基本没法分清。好在清理的方法是一样的。

这些 DACL 条目的清理，可以参考上面 Dofang-C 的插件，它对这几类条目都做了扫描和回滚。要不要清掉，取决于你是否还在用 DSH 的 `workspace-write` 模式，以及会不会再用 DSH 打开这个目录：只要再以 `workspace-write` 模式打开，沙箱就会把这几条原样加回来，清完还得再来一遍。动手之前，先 `icacls <path> /save acl-backup.txt /T` 备份一份。`/save` 导出的 SDDL 里其实连标签（`S:` 部分）也带上了，但非提权环境下 `/restore` 会失败（见第七节），所以它更适合当“改之前长什么样”的存档，而不是一键还原。

还有一点：**不要在 DSH 会话还开着的时候清标签。** 沙箱子进程是 Low 完整性，标签一清，它们立刻就写不了工作区了。

## 脚本

本 gist 里有两个脚本：

- [`Clear-IntegrityLabel.ps1`](Clear-IntegrityLabel.ps1)：清除标签。指定根目录即可，整棵树里继承来的标签会一起清掉；没清掉的子项会逐个列出。清完会重新读取根目录确认。写不进去但本来就没有标签的对象（比如打标签前就存在的 `.git`）不算失败，不会列出。退出码：`0` 表示整棵树清干净了；`1` 表示部分完成，仍带标签的对象已列出，已清掉的不会回滚；`2` 表示根目录本身仍带标签，通常是因为标签继承自上级目录，这时应改对带显式标签的那个上级目录运行；`3` 表示连根目录都改不了（缺 WRITE_OWNER）。
- [`Test-LabelPropagation.ps1`](Test-LabelPropagation.ps1)：复现附录里的实验，只在临时目录里操作，跑完自动删除。

```powershell
# 建议在管理员 PowerShell 中运行
.\Clear-IntegrityLabel.ps1 -Path <路径>
```

如果执行策略不允许运行脚本，就这样调用：

```powershell
powershell -ExecutionPolicy Bypass -File .\Clear-IntegrityLabel.ps1 -Path <路径>
```

在 Windows 10 / PowerShell 5.1 下测试过。原理一句话：**传 `LABEL_SECURITY_INFORMATION` 加一个空 SACL，就是删除标签，而不是覆盖它。**

## 许可

- 脚本：[MIT](LICENSE)，随便用、随便改。
- 本文：[CC BY 4.0](https://creativecommons.org/licenses/by/4.0/deed.zh-hans)，转载请署名并附上原文链接。

---

## 附录：测试环境与版本

本文的实验和源码分析都在 **2026-12-02** 完成。DSH 和社区插件都在持续更新，下面记下当时的版本，方便日后对照：

| 项目 | 版本 |
|---|---|
| 操作系统 | Windows 10 22H2（build 19045.6466），非管理员账户运行 |
| PowerShell | Windows PowerShell 5.1.19041.6456 |
| DSH Desktop（`@deepseek-ai/dsh-desktop`） | 0.2.2-rc.5 |
| DSH 核心（`@deepseek-ai/dsh`） | 0.2.2-rc.5 |
| 沙箱包（`@deepseek-ai/dsh-sandbox-windows-acl`，含 `diagnose-windows-sandbox-acl` skill） | 0.2.2-rc.5 |

文中引用的源码注释和 README 原文，都出自上表版本的 DSH 安装包（`resources\app.asar` 内的 `dsh\node_modules\@deepseek-ai\dsh-sandbox-windows-acl`）。

社区仓库按核对时的最新 commit 记录：

| 仓库 | commit | 提交时间（UTC） |
|---|---|---|
| [GEMJay118/dsh-file-integrity-check](https://github.com/GEMJay118/dsh-file-integrity-check/tree/fd98f33) | `fd98f33` | 2026-11-22 |
| [Dofang-C/dsh-file-integrity-check](https://github.com/Dofang-C/dsh-file-integrity-check/tree/59438ca) | `59438ca` | 2026-10-31 |
| [K0L0banov/dsh-workspace-integrity](https://github.com/K0L0banov/dsh-workspace-integrity/tree/99ac97b) | `99ac97b` | 2026-11-16 |
| [25gun404/dsh-low-integrity-label](https://github.com/25gun404/dsh-low-integrity-label/tree/b0fc904) | `b0fc904` | 2026-10-30 |
| [Azzy-H/repair-windows-sandbox-subtree](https://github.com/Azzy-H/repair-windows-sandbox-subtree/tree/cdf6031) | `cdf6031` | 2026-10-13 |

如果你在更新的 DSH 版本上发现行为变了，比如它开始在会话结束时清理标签，或者提供了撤销命令，欢迎在评论里告诉我。

## 附录：标签是怎么传播到子项的

> 正文里只给了结论。这里是支撑这些结论的实验，方便想核实的读者自己复现。

### 三条系统行为

1. **继承是“静态”的。** `(I)` 条目是实实在在复制到每个子项自己的安全描述符里的，不是读取时临时去父目录查的。
2. **修改父目录上的可继承条目时，Windows 会自动传播。** 无论是 `SetNamedSecurityInfo` 还是 `TreeSetNamedSecurityInfo`，都会遍历整棵子树，重新计算每个子项的 `(I)` 条目。打标签和删标签都是这样。
3. **传播到每个子项时，同样需要该子项的 WRITE_OWNER。** 缺少这个权限的子项会被静默跳过，调用整体仍然返回成功。新建的文件不受这条限制，它们在创建时直接继承父目录当时的状态。

由此可以推出正文里的几个现象：

| 现象 | 原因 |
|---|---|
| 清除标签只需操作根目录 | 行为 2 |
| 非提权运行时，有些子项清不掉 | 行为 3 |
| 我仓库里只有新生成的东西带标签 | 行为 3：DSH 打标签时我对已有子项没有 WRITE_OWNER |
| 项目放在用户目录下时，整棵树会被打满 | 用户目录下你通常继承了完全控制，行为 3 的限制不成立 |

### 实验设计

用 [`Test-LabelPropagation.ps1`](Test-LabelPropagation.ps1) 在一个临时目录里建好这样一棵树：根目录下有一个已有文件 `old.txt`，一个已有子目录 `olddir`，`olddir` 里还有一个 `deep.txt`。

为了让结果不受临时目录所在位置影响，脚本会**关掉根目录的继承**，手动设置一份典型的非用户目录 ACL：Administrators 和 SYSTEM 完全控制，Authenticated Users 修改。然后按以下两种情况各做一遍：

- **noninherit**：给当前用户一条**不继承**的 `(F)`，和诊断脚本加的那条一样；
- **inherit**：给当前用户一条**可继承**的 `(OI)(CI)F`。

每种情况下：

1. **只对根目录**调用一次普通的 `SetNamedSecurityInfoW`，打上 `(OI)(CI)` 的 Low 标签；
2. 新建一个文件 `new.txt`；
3. **只对根目录**再调用一次，传空 SACL 清除标签；
4. 每一步之后打印树里每个对象的标签。

整个过程不需要管理员权限。

### 结果

| 当前用户对子项有无 WRITE_OWNER | 打标签后，已有子项 | 新建的 `new.txt` | 清除后，已继承的子项 |
|---|---|---|---|
| 无（noninherit） | 未被打上 | 继承了 | 清不掉，`new.txt` 仍带 `(I)` |
| 有（inherit） | 全部被打上 | 继承了 | 全部清除 |

<details>
<summary>原始输出（2026-12-02，Windows 10 19045.6466，PowerShell 5.1，非提权）</summary>

```
== noninherit  (root grant: <user>:F)
  after setting the label on the root, then creating new.txt:
    .                Low Mandatory Level:(OI)(CI)(NW)
    old.txt          (no label)
    olddir           (no label)
    olddir\deep.txt  (no label)
    new.txt          Low Mandatory Level:(I)(NW)
  after removing the label from the root:
    .                (no label)
    old.txt          (no label)
    olddir           (no label)
    olddir\deep.txt  (no label)
    new.txt          Low Mandatory Level:(I)(NW)
== inherit  (root grant: <user>:(OI)(CI)F)
  after setting the label on the root, then creating new.txt:
    .                Low Mandatory Level:(OI)(CI)(NW)
    old.txt          Low Mandatory Level:(I)(NW)
    olddir           Low Mandatory Level:(I)(OI)(CI)(NW)
    olddir\deep.txt  Low Mandatory Level:(I)(NW)
    new.txt          Low Mandatory Level:(I)(NW)
  after removing the label from the root:
    .                (no label)
    old.txt          (no label)
    olddir           (no label)
    olddir\deep.txt  (no label)
    new.txt          (no label)
```

</details>

<details>
<summary>一个差点误导我的细节：别在用户目录下做这个实验</summary>

我第一次跑这个实验时，没有固定根目录的 ACL，临时目录又在 `%TEMP%`（位于用户目录下）。结果 noninherit 这组里，已有文件也全被打上了标签，和预期正好相反。

原因是：用户目录下的所有东西，你通常都从上级**继承**了完全控制，本来就对每个子项有 WRITE_OWNER，那条不继承的 `(F)` 有没有都一样。这也正是正文里“项目放在用户目录下，整棵树会被打满”的由来。复现脚本因此会先关掉根目录的继承，固定一份 ACL，这样放在哪里跑都能得到同样的结果。

</details>

<details>
<summary>和其他说法的对照：为什么有人说“会自动消失”，有人说“不会”</summary>

关于“清掉父级标签后，子项继承来的标签会不会跟着消失”，社区里能看到两种相反的说法：

- 25gun404 的脚本注释说：“继承的会随父级自动消失”；
- Azzy-H 的 skill 说：DSH 配置工作区根目录时，“descendants that already existed when the root was granted keep neither the label nor, sometimes, the grant”（打标签前就存在的子项既没拿到标签，有时也没拿到授权）。有朋友帮忙审稿时也实测到，清掉根之后子项的 `(I)` Low 仍然留着。

两边其实都没错，差别全在**实验时对子项有没有 WRITE_OWNER**。我看了那次审稿实验的脚本：它只在根目录上授予了一条不继承的 `(WO)`，子项上没有这个权限，结果就是传播被跳过，和本附录 noninherit 那组一致。而同一份审稿里，给每个对象都授予 `(WO)` 之后，整棵树就全部清干净了，和 inherit 那组一致。

GEMJay118 插件的源码注释也从侧面印证了“会传播”这一点：它特意提醒，给目录设置可继承的 `(OI)(CI)` Medium 时，“Windows may propagate the inherited Medium ACE to its existing children”。DSH 源码里“跳过重复授权，以免把整棵树重新传播一遍”的注释，说的也是同一件事。

结论还是那三条系统行为：会传播；需要 WRITE_OWNER；没有权限的子项会被静默跳过。

</details>
