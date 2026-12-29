# Java / Lombok / LSP / Leader 键说明

## 1. 这次补了什么

这套配置当前基于以下核心插件与模块组织 Java / LSP / 快捷键支持：

- `mfussenegger/nvim-jdtls` + 自定义 Mason 注册表 `user.mason_registry_jdtls_fix`：接管 Java 专项支持，补齐嵌套 Lambda 补全修复版 JDTLS、Fernflower 反编译、Lombok、测试与 DAP 调试集成。
- `ProtossGenius/mybatis-xml.nvim`：提供 MyBatis `Mapper.java` / `Mapper.xml` 双向跳转、补全与虚拟 Java 同步。
- `folke/which-key.nvim`：在按下前缀键时显示底部按键提示，风格接近 Doom。
- `ahmedkhalf/project.nvim`：让 `:Telescope projects` 项目切换可用。

同时保留了原有快捷键，并为常用操作补了一套基于 `Space` 的 leader 映射。

## 2. Java 现在的行为

### 2.1 跳转到 JDK / JAR / 系统包

现在 Java 里：

- `<C-]>`：若目标是项目内接口（如 `AAAService`）的方法或类型，优先直接跳转到对应的实现类（如 `AAAServiceImpl`）；无实现或非接口目标时回退到定义跳转（`*Mapper.java` 内仍保持与 `*Mapper.xml` 互跳）。
- `SPC l d` / `gd`：始终走标准 LSP definition（想直接看 `AAAService` 接口定义时按 `SPC l d`）。
- `<M-y>` / `SPC o h`：在接口与实现类之间双向切换；唯一实现/单接口直接跳转，多接口/多实现弹出悬浮选择框。

对于 `String`、JAR 里的类、外部依赖类，优先打开源码；如果没有源码，就打开反编译后的 class 内容。

### 2.2 Lombok 支持

在 `ftplugin/java.lua` 启动 JDTLS 时会自动定位本机 Maven 仓库或 Mason 内置的 `lombok.jar` 并注入 `-javaagent:`，所以语言服务器能感知 `@Data`、`@RequiredArgsConstructor` 一类注解生成的成员。

这意味着在大多数正常配置的 Lombok 项目里：

- 自动补全可以看到 getter / setter / builder 等生成成员；
- hover / definition / references 能识别这些成员的类型与来源；
- 在字段上执行重命名时，外部对生成访问器的调用通常也能跟着更新。

这次配置里，`person.getName()` 这类外部调用已经能够被解析回 `Person.java`；把字段 `name` 重命名为 `fullName` 时，外部调用会同步变成 `getFullName()`。

### 2.3 Lombok 的边界

仍然有两个前提：

1. 你的 Maven / Gradle 项目本身要正确声明 Lombok 依赖；
2. 更推荐在“字段”或“类”本身上做重命名，而不是把生成出来的 `getXxx()` / `setXxx()` 当成普通手写方法去改名。

也就是说，这次已经把 **Neovim 侧** 的 Lombok 感知链路补齐了；如果项目本身没配好 Lombok，LSP 还是无法凭空推断。

### 2.4 MyBatis Mapper 联动

对于 `*Mapper.java` 和 `*Mapper.xml`：

- `gf`：在 Java / XML 之间切换；
- `gF`：在分屏中打开另一侧；
- `<C-]>`：在 Java / XML 之间直接来回切换；
- `SPC l i`：在 mapper 文件里复用为“切到另一侧”；
- `SPC l D`：在 mapper 文件里复用为“分屏切到另一侧”；
- 如果当前光标落在 Java 方法声明或 XML 的 `<select id="...">` / `<insert id="...">` 一类语句附近，会尽量直接落到对应的方法 / `id` 上，而不是只切到文件开头。

另外，`Mapper.xml` 里 `<select>` / `<insert>` / `<update>` / `<delete>` / `<sql>` 这些块内部的 SQL 也补了高亮。

### 2.5 JDTLS runtime 选择

这次把 JDTLS 的 runtime 选择改成了“**优先复用现有 runtime，并让项目声明的低版本优先匹配对应运行时**”：

- JDTLS 启动优先复用本机已有 JDK；
- 运行时列表除了系统里已有的 JDK，也会纳入 `nvim-java` 已经准备好的 runtime；
- 如果 Maven 项目声明的是 Java 17，而运行时列表里存在 `JavaSE-17`，JDTLS 会优先把项目绑定到这个低版本 runtime；
- 本机实在没有可用 JDK 时，才让 `nvim-java` 走自动安装兜底。

同时，`~/.m2/settings.xml` 现在也会透传给 JDTLS 的 Maven 导入，所以命令行 `mvn` 和编辑器里的 Maven 项目导入会共用同一套镜像配置。

## 3. which-key 提示

现在按下这些前缀后，会在底部弹出提示：

- `Space`
- `g`
- `z`
- `<C-w>`

其中最常用的是：

- `SPC ?`：查看当前 buffer 的可用快捷键；
- `SPC l`：LSP；
- `SPC j`：Java；
- `SPC f`：查找；
- `SPC w`：窗口；
- `SPC x`：诊断；
- `SPC m`：make / build。

视觉模式下的 leader 提示也补齐了显式注册，像选中文本后按 `SPC o t`，which-key 会直接显示翻译动作说明，而不是泛化成 `1+ mappings`。

## 4. 常用 leader 映射

> 说明：下面是“新增或重点整理后的” Space leader 入口；原有快捷键仍然保留。

### 4.1 LSP

| Leader | 作用 | 旧快捷键 |
| :--- | :--- | :--- |
| `SPC l d` | 跳到定义 | `gd`, `<C-]>` |
| `SPC l D` | 跳到声明；在 mapper 文件里分屏切到 XML/Java | `gD` |
| `SPC l r` | 查看引用 | `gr` |
| `SPC l i` | 跳到实现；在 mapper 文件里切到 XML/Java | - |
| `SPC l t` | 跳到类型定义 | - |
| `SPC l h` | Hover 文档 | `K` |
| `SPC l a` | Code Action | `ff` |
| `SPC l R` | 重命名 | `<leader>rn` |
| `SPC l s` | 当前文件符号 | `<leader>ds` |
| `SPC l S` | 工作区符号 | - |
| `SPC l e` | 当前行诊断 | `<leader>e` |
| `SPC l n` | 下一条诊断 | `<M-n>` |
| `SPC l p` | 上一条诊断 | `<M-p>` |
| `SPC l f` | 格式化当前 buffer | 自动保存格式化仍保留 |

### 4.2 Java

| Leader | 作用 |
| :--- | :--- |
| `SPC j o` | organize imports |
| `SPC j v` | 提取变量 |
| `SPC j V` | 提取变量（全部出现处） |
| `SPC j c` | 提取常量 |
| `SPC j m` | 提取方法 |
| `SPC j f` | 提取字段 |
| `SPC j r` | 运行当前 main |
| `SPC j s` | 停止当前 main |
| `SPC j l` | 打开/关闭运行日志 |
| `SPC j t c` | 运行当前测试类 |
| `SPC j t m` | 运行当前测试方法 |
| `SPC j t r` | 查看最近一次测试报告 |
| `SPC j j` | 切换 Java runtime |
| `SPC j g` | 搜索并跳转到类（项目内 + JAR 依赖，类似 Ctrl-P 的交互式模糊搜索） |

## 4.3 查找 / 文件 / 项目

| Leader | 作用 | 原快捷键 |
| :--- | :--- | :--- |
| `SPC f a` | 查找文件（默认遵守 `.gitignore`；有 `.nvimignore` 时叠加生效，写 `# no-vcs` 或 `# 不使用vcs` 可禁用 VCS 忽略规则） | `<C-p>` |
| `SPC f b` | 查找 buffer | `<A-r>` |
| `SPC f g` | 全局 grep | `<A-f>` |
| `SPC f r` | 最近文件 | `<C-n>` |
| `SPC f t` | tags | `<leader>ts` |
| `SPC f f` | Git tracked files | 原映射保留 |
| `SPC f h` | help tags | 原映射保留 |
| `SPC p p` | 项目列表 | `<leader>p` |

Buffer 清理保持手动触发：`SPC b c` / `:BufferCleanDeleted` 清理文件已从磁盘删除的 buffer，`SPC b k` / `:BufferClose` 仅关闭当前 buffer；带 `!` 可强制处理有未保存修改的 buffer。

## 4.4 窗口 / 诊断 / 构建 / 终端

| Leader | 作用 | 原快捷键 |
| :--- | :--- | :--- |
| `SPC w h/j/k/l` | 窗口切换 | `SPC ←/↓/↑/→` |
| `Alt-j/k` | 窗口切换（下 / 上） | - |
| `SPC w v` | 垂直分屏 | `<leader>sv` |
| `SPC x n` | 下一条诊断 | `<M-n>` |
| `SPC x p` | 上一条诊断 | `<M-p>` |
| `SPC x e` | 当前行诊断 | `<leader>e` |
| `SPC t t` | 浮动终端开关 | `<M-t>` |
| `SPC m r` | `make qrun` | `<F5>` |
| `SPC m m` | `make` | `<F6>` |
| `SPC m t` | `make tests` | `<F8>` |
| `SPC m d` | `make debug` | `<F9>` |
| `SPC o h` | C/C++ 头源切换；Java 接口/实现双向切换（多接口弹窗选择） | `<M-y>` |
| `SPC o a` | Aerial 大纲开关 | `<leader>a` |

## 4.5 调试

当前仓库默认注册完整的 DAP 调试命令与 `SPC d*` / `SPC D*` 快捷键：

- `SPC d b` / `SPC d B`：切换断点 / 悬浮输入条件断点（支持 LSP 与 DAP 补全）；
- `SPC d c` / `SPC d n` / `SPC d i` / `SPC d o`：继续 / 单步跳过 / 单步进入 / 单步跳出（调试会话激活时按 `<CR>` 可重复上一次单步动作）；
- `SPC d r` / `SPC d q` / `SPC d a`：启动或打开 REPL / 终止会话（`:DapTerminate`） / 附加调试（`:DapAttach`）；
- `SPC D c` / `SPC D e`：运行 `:DebugStart` / `:DebugConfigEdit` 管理项目级 `.nvim-dap.json`。

## 5. 第一次使用 Java 的注意事项

首次在一台新机器上打开 Java 项目时，Mason 会自动安装或更新：

- 自定义修复版 `jdtls`（修复多层嵌套 Lambda 补全）
- `java-debug-adapter` 与 `java-test`
- `lombok.jar`（优先复用 `~/.m2` 或 Mason 内置包，缺失时自动下载兜底）

准备完成后，后续进入多模块 Maven / Gradle Java 项目会自动保持单实例 JDTLS 挂载。
