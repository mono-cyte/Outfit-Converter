# Outfit Converter — User Guide

> **Language:** **English** | [简体中文](README.zh-CN.md)

Convert Skyrim SE/VR outfit mods into **UBE** or **CBBE 3BA** BodySlide projects in one step — with batch folder discovery, incremental builds (only reconverting what changed), and per-outfit clipping-fix overrides.

---

## 1. Two Dedicated Executables

After building (`zig build -Doptimize=ReleaseFast`), two binaries are produced under `zig-out\bin\`. Pick the one matching your target body:

| Executable | Conversion Route | Output Folder Name |
| :--- | :--- | :--- |
| **`outfit2ube.exe`** | **CBBE 3BA / CBBE** → **UBE** | `[UBE] <Mod Name>` |
| **`outfit23ba.exe`** | **No-body / Vanilla** → **CBBE 3BA** | `[3BA] <Mod Name>` |

> The examples below use **`outfit2ube.exe` (3BA → UBE)**; `outfit23ba.exe` uses the exact same commands, just with a simpler config file (no UBE-specific tuning fields).

---

## 2. Prepare Your Workspace (One-Time Setup)

Pick any empty folder as your workspace and lay it out like this:

```text
my-workspace\
├── outfit2ube.exe        <- Converter executable
├── converter.toml        <- The only required config file (copy a template below)
├── ref\                  <- Reference assets (UBE 2.0, UBE Conversion references, CBBE 3BA)
├── mods\                 <- Outfit mod folders to convert (or point directly to MO2's mods folder)
└── recipes\              <- Optional! Only create a file here for mods that need custom tweaks
```

---

## 3. First Conversion in 3 Steps

### Step 1: Create `converter.toml`

Create `converter.toml` (**UTF-8**) in your workspace using either setup below:

#### Option A: Dedicated `mods\` folder (simplest)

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

> Every mod folder placed inside `mods\` is automatically picked up — **no manual mod list needed**.

#### Option B: Point directly at your MO2 `mods` directory and pick specific mods

```toml
[paths]
ref = "ref"
mods = "E:/Instances/SkyrimSE/mods"
out = "out"

# Only convert mods matching these patterns (case-insensitive regex)
include = [
    "^Nier Reborn Warden$",
    "^DH 3BA",
    "Wayward Knight",
]
# Optional: exclude specific matches from the include list
# exclude = ["Iron"]

[defaults]
ref = "UBE SE 2.0 Uni_All"
gap = 0.1
float_threshold = 4.0
fix_clipping = 50
```

> Use forward slashes `/` in paths (e.g. `"E:/Instances/SkyrimSE/mods"`) to avoid backslash escaping in TOML.

---

### Step 2: Preview the Mod List

Open PowerShell / terminal in your workspace and run:

```powershell
.\outfit2ube.exe list
```

You will see a table like:

```text
STATUS      MOD                                RECIPE     REF                    GAP   FIX   OVERRIDES
---------------------------------------------------------------------------------------------------
CONVERT     DH 3BA Iron armor                  default    UBE SE 2.0 Uni_All     0.10  50    0
CONVERT     DH 3BA Wolf armor                  default    UBE SE 2.0 Uni_All     0.10  50    0
```

- `CONVERT` — pending conversion
- `UP-TO-DATE` — already converted and unchanged (automatically skipped)
- `DISABLED` — manually disabled in its recipe

---

### Step 3: Run the Conversion

```powershell
.\outfit2ube.exe run
```

When finished, open `out\` — you will find `[UBE] <Mod Name>` folders ready to install.  
Drop them into **MO2's mods directory → enable → batch-build in BodySlide**, and you're done!

---

## 4. Tweaking a Single Mod or Outfit

Most mods work out of the box with defaults. **Only create a recipe when you spot an issue on a specific piece in BodySlide.**

### 1. Generate a recipe template for that mod

For example, to customize `Nier Reborn Warden`:

```powershell
.\outfit2ube.exe init "Nier Reborn Warden"
```

This scans the mod's `.osp` files and writes a commented template to `recipes\Nier Reborn Warden.toml`.

### 2. Edit `recipes\Nier Reborn Warden.toml` and uncomment what you want to change

**Rule of thumb: any field you omit automatically inherits from `converter.toml` `[defaults]`. Only write what you want to override.**

```toml
# [Example 1] Increase clearance gap slightly for the whole mod
gap = 0.4

# [Example 2] Override a single outfit ([[override]] defines one rule; add as many as needed)
[[override]]
match = "^Nier Reborn Warden - Top$"   # Pre-filled by `init`; just uncomment
ref = "<release>"
gap = 0.1
fix_clipping = 0

# [Example 3] Override multiple outfits at once (array of names or regex)
[[override]]
match = ["Top A", "Top B"]
gap = 0.2

# [Example 4] Skip unwanted sets (e.g. Debug / Unused variants)
[[override]]
match = "(?i)Debug|Unused"
skip = true
```

- To **temporarily disable an entire mod** (without deleting its folder or editing `include`), add `enabled = false` at the top of its recipe file.

### 3. Run `run` again

```powershell
.\outfit2ube.exe run
```

Incremental build detects that only this mod's recipe changed: **only this mod is reconverted**, while every unchanged mod is skipped in milliseconds.

---

## 5. The 4 Core Parameters Explained

| Parameter | What It Does | Default | When to Change It |
| :--- | :--- | :--- | :--- |
| **`ref`** | Which UBE reference body to fit against | `"UBE SE 2.0 Uni_All"` | Keep `"UBE SE 2.0 Uni_All"` for most clothes/armor (smooth uniboob bridge); switch to `"<release>"` for **tight straps, bikinis, bras, or lingerie** that should hug the natural bust contour |
| **`gap`** | Safety clearance distance from the body | `0.1` | Raise to `0.3`–`0.9` if thick armor or coats sit too tight or show slight rest clipping |
| **`float_threshold`** | Distance beyond which geometry counts as floating accessories | `4.0` | Valid range `0.5`–`20.0`; **rarely needs changing**. Adjust slightly if rigid capes or wide skirts deform awkwardly |
| **`fix_clipping`** | Per-slider clipping-fix strength | `50` | `0` = off (fastest); `50` = recommended default; set to `0` on an individual accessory/fur collar if slider deformation looks too aggressive |

### Tip: Reusable Presets

If you frequently switch between armor settings and tight-clothing settings, define named presets in `converter.toml`:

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

Then in any `recipes\<Mod>.toml` (at mod level or inside `[[override]]`), simply write `preset = "tight"`. **Any field omitted from a preset still falls back to `[defaults]`.**  
You can also define mod-local `[presets.<name>]` blocks inside an individual `recipes\<Mod>.toml`.

---

## 6. Command Cheat Sheet

> If your config file isn't in the current directory or isn't named `converter.toml`, append `-c path\to\converter.toml` to any subcommand.

```powershell
# 1. List all discovered mods and their build status
.\outfit2ube.exe list

# 2. Dry run (print execution plan without converting)
.\outfit2ube.exe run --plan

# 3. Convert all new or modified mods (skips up-to-date ones)
.\outfit2ube.exe run

# 4. Convert only mods matching "wolf" or "iron" (case-insensitive regex)
.\outfit2ube.exe run "wolf" "iron"
# Or as a single regex:
.\outfit2ube.exe run "wolf|iron"

# 5. Try temporary overrides from CLI (does not modify config files)
.\outfit2ube.exe run "wolf" --fix-clipping 0 --gap 0.3

# 6. Ignore incremental cache and force full reconversion
.\outfit2ube.exe run --force

# 7. Generate a recipe template for a mod (add --force to overwrite)
.\outfit2ube.exe init "wolf"

# 8. Show full CLI help
.\outfit2ube.exe --help
.\outfit2ube.exe run --help
```

---

## 7. Converting Regular Outfits → CBBE 3BA (`outfit23ba.exe`)

Usage is identical, with an even simpler TOML config (no `[defaults]` or `[presets]` required):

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

> `outfit2ube.exe` and `outfit23ba.exe` store separate incremental state files (`.outfit-converter-ube.json` and `.outfit-converter-3ba.json`), so **both can safely share the same `out` directory**.

---

## 8. Building from Source

Requires **Zig 0.17.1** (and optionally CPython 3.14 for Python bindings):

```powershell
# Run format check + unit tests
zig build check --summary all

# Build optimized binaries (zig-out\bin\outfit2ube.exe & outfit23ba.exe)
zig build -Doptimize=ReleaseFast
```

---

## 9. Troubleshooting / FAQ

1. **Why did my second `outfit2ube run` finish in 1 second without converting anything?**
   - That's incremental build working as intended. If the mod assets and config haven't changed and the output folder still exists in `out\`, it prints `Skipping up-to-date mod`. Pass `--force` to rebuild anyway.
2. **Error: `unknown field(s)`?**
   - A key in your `.toml` is misspelled or placed in the wrong config (e.g., putting `gap` in an `outfit23ba` config). The error message points directly to the offending file and field name.
3. **What's the safest way to write `match`?**
   - Copy the exact set name generated by `init` (exact string match always takes highest priority);
   - To match several outfits at once, use a substring or standard regex (e.g., `match = "(?i)top|bra"` for case-insensitive matching);
   - If an outfit name contains parentheses like `(3BA)`, either write the exact full name (auto-matched literally) or escape them as `\(3BA\)` in a regex.
4. **Error: `Filter regex "..." matched no mods`?**
   - Your CLI filter didn't match any discovered mod name. Run `outfit2ube list` first to check exact mod names.
5. **Warning: `Orphan recipe recipes\xxx.toml`?**
   - Informational only: a recipe file exists in `recipes\` with no matching mod folder under `mods` (e.g., renamed, removed, or filtered out by `include`). It does not block conversion.
