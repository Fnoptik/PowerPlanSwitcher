# PowerPlanSwitcher

[Русская версия](README.md)

A PowerShell utility that automatically switches Windows power plans based on the active window and running background processes. It runs in the system tray and requires no external modules.

## Why This Script Exists

On modern CPUs with autonomous frequency scaling (CPPC v2 / hardware power management), the default Windows **Balanced** power plan readily ramps up clock speeds even for brief background tasks. For example, in a measurement on an Intel Core i5-13600K, idle power draw stayed around **50 W**, whereas under **Power Saver** it dropped to roughly **15 W**.

Keeping the system permanently on Power Saver is inconvenient for games and heavy background workloads, while switching plans manually every time adds unnecessary steps. This script keeps Power Saver as the baseline plan and switches to your performance plan only while a listed window is focused or a listed background process is running.

## Features

- **Three operating modes**:
  - **Auto** — enables the performance plan when listed programs are active and returns to Power Saver when they are inactive.
  - **Always: Power Saver** — keeps the Power Saver plan active manually.
  - **Always: Performance** — keeps the performance plan active manually.
- **Two tracking rules**:
  - **Focused (`В фокусе`)** — enables the performance plan only while the process window is in the foreground (useful for games).
  - **Always (`Всегда`)** — keeps the performance plan active for as long as the process is running, including in the background (useful for encoding and rendering).
- **Program list manager window**:
  - Pick from currently running processes with autocomplete or browse for an `.exe` file.
  - Switch the tracking rule inline in the table or via the row context menu, remove entries, and view live running status.
  - Automatic persistence in `PowerPlanConfig.json` (with `.bak` backup if the file becomes corrupted).
- **Configurable return delay**: choose `0`, `3`, `5`, `10`, `15`, `30`, or `60` seconds before switching back to Power Saver so brief Alt-Tab switches do not toggle the plan.
- **System tray controls**:
  - Dynamic icon (lightning bolt for performance, leaf for Power Saver, green dot badge in Auto mode).
  - Left-click cycles through modes; right-click opens the menu.
- **On-screen display (OSD)**: a semi-transparent banner near the top of the screen that never steals focus and passes mouse clicks through.
- **Startup integration**: toggle launch at sign-in via a `PowerPlanSwitcher.lnk` shortcut in the Windows Startup folder.

## Requirements

- Windows 10 / 11
- Windows PowerShell 5.1 or PowerShell 7

## Setup and Usage

1. Save `PowerPlanSwitcher.ps1` to a convenient folder.
2. If needed, edit the user settings block at the top of the file:
   - `$GamePlan` — GUID of the performance plan (defaults to the built-in Balanced plan);
   - `$EcoPlan` — GUID of the Power Saver plan;
   - `$DefaultProcesses` and `$DefaultBgProcesses` — initial process lists for Focused and Always modes;
   - `$DefaultEcoDelaySec` and `$OsdDurationSec` — return delay and OSD display duration.

   Run `powercfg /list` to inspect the power plan GUIDs available on your system.

3. Launch the script:

   ```powershell
   powershell.exe -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File ".\PowerPlanSwitcher.ps1"
   ```

   For PowerShell 7, replace `powershell.exe` with `pwsh.exe`. Once running, you can enable launch at sign-in from the tray icon menu.

## Unhiding Extra Processor Power Options (Optional)

For finer control over boost behavior and energy efficiency inside both power plans, you can unhide the following `SUB_PROCESSOR` settings from an elevated Command Prompt:

```cmd
powercfg -attributes SUB_PROCESSOR be337238-0d82-4146-a960-4f3749d470c7 -ATTRIB_HIDE
powercfg -attributes SUB_PROCESSOR 36687f9e-e3a5-4dbf-b1dc-15eb381c6863 -ATTRIB_HIDE
powercfg -attributes SUB_PROCESSOR 36687f9e-e3a5-4dbf-b1dc-15eb381c6864 -ATTRIB_HIDE
```

- `be337238-0d82-4146-a960-4f3749d470c7` (`PERFBOOSTMODE`) — processor performance boost mode above nominal frequency.
- `36687f9e-e3a5-4dbf-b1dc-15eb381c6863` (`PERFEPP`) — processor energy performance preference policy for CPPC v2 autonomous mode (mapped to `0`–`255`, where `100` favors energy savings).
- `36687f9e-e3a5-4dbf-b1dc-15eb381c6864` (`PERFEPP1`) — equivalent energy performance preference policy for processor efficiency class `1`.

After running these commands, the entries appear under **Processor power management** in Windows Advanced power settings, where you can tune them separately for your performance plan and Power Saver.
