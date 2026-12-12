# Outfit Converter 使用指南（超白话版）

> **语言：** [English](README.md) | **简体中文**

把 Skyrim（天际 SE/VR）的服装一键转换成 **UBE** 或 **CBBE 3BA** 的 BodySlide 工程，支持批量自动转、只重转改过的 Mod（增量构建）、按单件微调防穿模。

---

## 一、先认两个程序

编译后在 `zig-out\bin\` 下有两个程序，**转什么身形就用哪个**：

| 程序 | 用途 | 输出文件夹名 |
| :--- | :--- | :--- |
| **`outfit2ube.exe`** | 把 **3BA / CBBE** 服装转成 **UBE** | `[UBE] 原Mod名` |
| **`outfit23ba.exe`** | 把 **无身形/普通** 服装转成 **CBBE 3BA** | `[3BA] 原Mod名` |

> 本文以下全部以最常用的 **`outfit2ube.exe`（3BA → UBE）** 举例；`outfit23ba.exe` 命令一模一样，只是配置里不需要写 UBE 参数。

---

## 二、准备文件夹（只需做一次）

找一个你顺手的空文件夹作为工作区，放好下面几样东西：

```text
我的转换目录\
├── outfit2ube.exe        ← 程序本体
├── converter.toml        ← 唯一必建的配置文件（下面直接抄）
├── ref\                  ← 参考资产包（里面要有 UBE 2.0、UBE Conversion references、CBBE 3BA）
├── mods\                 ← 放要转换的服装 Mod 文件夹（或者直接指向 MO2 的 mods 目录）
└── recipes\              ← 可选！只有需要单独微调的 Mod 才在这里建文件
```

---

## 三、3 步完成第一次转换

### 第 1 步：新建 `converter.toml`

用记事本或 VS Code 新建 `converter.toml`（**UTF-8 编码**），按你的习惯二选一直接复制：

#### 情况 A：你把要转的 Mod 单独放进了 `mods\` 文件夹（最省心）

```toml
[paths]
ref = "ref"
mods = "mods"
out = "out"

[defaults]
ref = "UBE SE 2.0 Uni_All"
gap = 0.1
float_threshold = 4.0
fix_clipping = 50
```

> `mods\` 里放几个 Mod 文件夹，就会自动转几个，**不用手写名单**。

#### 情况 B：你直接指向 MO2 的整个 `mods` 目录，只想转其中指定几个

```toml
[paths]
ref = "ref"
mods = "E:/Instances/SkyrimSE/mods"
out = "out"

# 只转名字里包含这些词的 Mod（不区分大小写，支持正则）
include = [
    "^Nier Reborn Warden$",
    "^DH 3BA",
    "Wayward Knight",
]
# 可选：从上面命中的里面再踢掉不想要的
# exclude = ["Iron"]

[defaults]
ref = "UBE SE 2.0 Uni_All"
gap = 0.1
float_threshold = 4.0
fix_clipping = 50
```

> 路径里建议用正斜杠 `/`（如 `"E:/Instances/SkyrimSE/mods"`），免得记反斜杠转义。

---

### 第 2 步：先看一眼清单，确认没选错

在工作区目录打开 PowerShell / 终端，运行：

```powershell
.\outfit2ube.exe list
```

你会看到一张表：

```text
STATUS      MOD                                RECIPE     REF                    GAP   FIX   OVERRIDES
---------------------------------------------------------------------------------------------------
CONVERT     DH 3BA Iron armor                  default    UBE SE 2.0 Uni_All     0.10  50    0
CONVERT     DH 3BA Wolf armor                  default    UBE SE 2.0 Uni_All     0.10  50    0
```

- `CONVERT` = 待转换
- `UP-TO-DATE` = 之前转过且没改动，这次会自动跳过
- `DISABLED` = 你手动关掉了这个 Mod

---

### 第 3 步：开转！

```powershell
.\outfit2ube.exe run
```

转完后打开 `out\` 文件夹，里面会出现 `[UBE] xxx` 文件夹。  
直接把它放进 **MO2 的 mods 目录 → 启用 → 打开 BodySlide 批量构建** 就完成了！

---

## 四、只对某一个 Mod 或某一件衣服微调怎么办？

大部分 Mod 用默认配置一次就能过。**只有进 BodySlide 预览发现某件不对劲时**，才需要做这一步。

### 1. 一键生成这个 Mod 的专属配置文件

比如要微调 `Nier Reborn Warden`：

```powershell
.\outfit2ube.exe init "Nier Reborn Warden"
```

程序会自动扫描这个 Mod 里有哪些套装，并在 `recipes\Nier Reborn Warden.toml` 生成一份带注释的模板。

### 2. 打开 `recipes\Nier Reborn Warden.toml`，把要改的行去掉 `#`

**记住一条原则：没写的项都会自动沿用 `converter.toml` 的默认值，想改哪项写哪项。**

```toml
# 【例子 1】整个 Mod 稍微留大一点贴合间隙
gap = 0.4

# 【例子 2】单独调某一件（双括号 [[override]] 表示“一条单件规则”，可以写很多条）
[[override]]
match = "^Nier Reborn Warden - Top$"   # init 已经帮你填好名字了，直接去掉 # 就行
ref = "<release>"
gap = 0.1
fix_clipping = 0

# 【例子 3】一次性调多件（match 写数组，或者直接写关键词/正则）
[[override]]
match = ["Top A", "Top B"]
gap = 0.2

# 【例子 4】不想要某件（比如带 Debug / Unused 字样的），直接跳过不转
[[override]]
match = "(?i)Debug|Unused"
skip = true
```

- 如果想**临时停用整个 Mod**（不删文件夹也不改 `include`），在文件顶部写一行 `enabled = false` 即可。

### 3. 再跑一次 `run`

```powershell
.\outfit2ube.exe run
```

程序会自动发现只有这个 Mod 的配置变了：**立刻只重转这一个，其他没动的 Mod 0.01 秒跳过**。

---

## 五、4 个核心参数人话解释（只看这 4 个就够了）

| 参数 | 人话解释 | 默认值 | 什么时候改？ |
| :--- | :--- | :--- | :--- |
| **`ref`** | 用哪套 UBE 参考体来贴合 | `"UBE SE 2.0 Uni_All"` | 绝大多数衣服用 `"UBE SE 2.0 Uni_All"`（自动抹平乳沟）；**紧身绑带、比基尼、胸罩内衣**想贴着真实胸型，改成 `"<release>"` |
| **`gap`** | 衣服贴身体时留出的安全距离 | `0.1` | 盔甲/厚外套觉得太紧或微穿模，调大到 `0.3` ~ `0.9` |
| **`float_threshold`** | 离身体多远算“悬空装饰件” | `4.0` | 范围 `0.5` ~ `20.0`，**一般不用动**；硬质披风/大裙摆被拉变形时可适当调小或调大 |
| **`fix_clipping`** | 自动修滑块穿模的力度 | `50` | `0` = 关闭（最快）；`50` = 推荐默认；如果某件饰品/毛领滑块变形太猛，单独把这件设为 `0` |

### 进阶偷懒：预设（Preset）

如果你经常在“重甲参数”和“紧身内衣参数”之间切换，可以在 `converter.toml` 里给常用组合起个外号：

```toml
[presets.armor]
ref = "UBE SE 2.0 Uni_All"
gap = 0.5
fix_clipping = 50

[presets.tight]
ref = "<release>"
gap = 0.1
fix_clipping = 0
```

以后在任何 `recipes\xxx.toml` 里（不管是整包还是 `[[override]]`），写一行 `preset = "tight"` 就等于套用了整组参数，**没写的字段自动继承 `[defaults]`**。  
也可以在单个 `recipes\xxx.toml` 里定义只给这个 Mod 自己用的 `[presets.名字]`。

---

## 六、常用命令速查（直接抄）

> 如果配置文件不在当前目录，或者不叫 `converter.toml`，在子命令后面加 `-c 路径\converter.toml` 即可。

```powershell
# 1. 查看所有 Mod 列表和状态
.\outfit2ube.exe list

# 2. 预演一次（只打印计划，不真转）
.\outfit2ube.exe run --plan

# 3. 转换全部待转 / 有改动的 Mod（自动跳过没变的）
.\outfit2ube.exe run

# 4. 只转名字里含 wolf 或 iron 的 Mod（不区分大小写）
.\outfit2ube.exe run "wolf" "iron"
# 或者写成一条正则：
.\outfit2ube.exe run "wolf|iron"

# 5. 临时试个参数（不改配置文件，只对这次生效）
.\outfit2ube.exe run "wolf" --fix-clipping 0 --gap 0.3

# 6. 忽略缓存，强制全部重转
.\outfit2ube.exe run --force

# 7. 给指定 Mod 生成 recipes 模板（已存在时加 --force 覆盖）
.\outfit2ube.exe init "wolf"

# 8. 查看完整帮助
.\outfit2ube.exe --help
.\outfit2ube.exe run --help
```

---

## 七、用 `outfit23ba.exe` 转普通服装 → CBBE 3BA

用法和上面完全一样，只是配置文件更简单（不需要 `[defaults]` 和 `[presets]`）：

```toml
# ba3.toml
[paths]
ref = "ref"
mods = "mods_no_body"
out = "out"
# include = ["My Armor"]
```

```powershell
.\outfit23ba.exe list -c ba3.toml
.\outfit23ba.exe run  -c ba3.toml
```

> `outfit2ube.exe` 和 `outfit23ba.exe` 的增量状态文件分开保存（`.outfit-converter-ube.json` 和 `.outfit-converter-3ba.json`），**输出目录 `out` 可以共用同一个，互不打架**。

---

## 八、常见问题（遇到报错先看这里）

1. **为什么第二次运行 `outfit2ube run` 一秒就结束了，啥也没干？**
   - 正常！这是增量构建。只要 Mod 文件和配置没变、且 `out\` 里的输出文件夹还在，就会显示 `Skipping up-to-date mod`。想强行重转加 `--force`。
2. **报错 `unknown field(s)` 怎么办？**
   - 说明你的 `.toml` 里拼错字段名了，或者把不该放这里的字段写错地方了（比如在 `outfit23ba` 的配置里写了 `gap`）。程序会直接告诉你错在哪个文件、哪个字段名。
3. **`match` 怎么写最稳妥？**
   - 直接抄 `init` 生成的名字（精确匹配优先级最高）；
   - 想批量匹配多个套装，直接写关键词即可（如 `match = "Straps"`），或者用标准正则（如 `match = "(?i)top|bra"`，`(?i)` 表示忽略大小写）；
   - 如果套装名本身带括号 `(3BA)`，要么直接写完整精确名（自动精确命中），要么用 `\(3BA\)` 转义。
4. **报错 `Filter regex "..." matched no mods`？**
   - 你命令行传的过滤词没匹配到任何 Mod。先跑一次 `outfit2ube list` 看看当前有哪些 Mod 名。
5. **终端提示 `Orphan recipe recipes\xxx.toml`？**
   - 只是提醒：`recipes\` 里有个 `xxx.toml`，但在 `mods` 目录里没找到同名的 Mod 文件夹（可能是你改名或删了那个 Mod，或者被 `include` 过滤掉了），不影响正常转换。
