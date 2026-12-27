# =======================================================
# НАСТРОЙКИ ПОЛЬЗОВАТЕЛЯ
# =======================================================
$GamePlan = "381b4222-f694-41f0-9685-ff5bb260df2e" # Сбалансированная
$EcoPlan  = "a1841308-3541-4fab-bc81-f71556f20b4a" # Энергосбережение
$DefaultProcesses   = @()
$DefaultBgProcesses = @()
$DefaultEcoDelaySec = 5
$OsdDurationSec     = 2

# =======================================================
# СИСТЕМНЫЙ БЛОК И ЗАГРУЗКА КОНФИГА
# =======================================================
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
[System.Windows.Forms.Application]::EnableVisualStyles()

# DPI-aware — чтобы WinForms не мылился на масштабировании 125–150%
if (-not ([System.Management.Automation.PSTypeName]'Win32.DpiAware').Type) {
    Add-Type -MemberDefinition '[DllImport("user32.dll")] public static extern bool SetProcessDPIAware();' -Name DpiAware -Namespace Win32
}
[void][Win32.DpiAware]::SetProcessDPIAware()

$ScriptDir  = if ($PSScriptRoot) { $PSScriptRoot } else { (Get-Location).Path }
$ConfigPath = Join-Path $ScriptDir "PowerPlanConfig.json"

# Инициализация списков как ArrayList
[System.Collections.ArrayList]$TargetProcesses     = [System.Collections.ArrayList]::new($DefaultProcesses)
[System.Collections.ArrayList]$BackgroundProcesses = [System.Collections.ArrayList]::new($DefaultBgProcesses)
$script:EcoDelaySec = $DefaultEcoDelaySec

function Update-NormalizedTargets {
    $script:NormalizedTargets = @(
        $script:TargetProcesses |
        ForEach-Object { ($_ -replace '.exe$', '').Trim() } |
        Where-Object { $_ -ne "" }
    )
    $script:NormalizedBgTargets = @(
        $script:BackgroundProcesses |
        ForEach-Object { ($_ -replace '.exe$', '').Trim() } |
        Where-Object { $_ -ne "" }
    )
}

function Save-Config {
    if ($script:IsSavingConfig) { return }
    $script:IsSavingConfig = $true
    try {
        $json = [PSCustomObject]@{
            Processes           = @($script:TargetProcesses)
            BackgroundProcesses = @($script:BackgroundProcesses)
            EcoDelaySec         = $script:EcoDelaySec
        } | ConvertTo-Json -Depth 4

        $tmpPath = $ConfigPath + ".tmp"
        $maxRetries = 5
        $delayMs = 100

        for ($attempt = 1; $attempt -le $maxRetries; $attempt++) {
            try {
                [System.IO.File]::WriteAllText($tmpPath, $json, [System.Text.Encoding]::UTF8)
                Move-Item -LiteralPath $tmpPath -Destination $ConfigPath -Force -ErrorAction Stop
                return
            }
            catch {
                if ($attempt -eq $maxRetries) {
                    Write-Host "Не удалось сохранить конфиг (файл занят): $_" -ForegroundColor Yellow
                    return
                }
                Start-Sleep -Milliseconds $delayMs
            }
        }
    }
    finally {
        $script:IsSavingConfig = $false
    }
}

$script:NormalizedTargets   = @()
$script:NormalizedBgTargets = @()

if (Test-Path $ConfigPath) {
    try {
        $raw = Get-Content $ConfigPath -Raw -Encoding UTF8
        $Loaded = $raw | ConvertFrom-Json
        if ($Loaded -is [System.Array]) {
            $script:TargetProcesses = [System.Collections.ArrayList]::new($Loaded)
            Save-Config
        } elseif ($Loaded.PSObject.Properties['Processes']) {
            $script:TargetProcesses = [System.Collections.ArrayList]::new($Loaded.Processes)
            if ($Loaded.PSObject.Properties['BackgroundProcesses']) {
                $script:BackgroundProcesses = [System.Collections.ArrayList]::new($Loaded.BackgroundProcesses)
            } else {
                Save-Config
            }
            if ($null -ne $Loaded.EcoDelaySec) { $script:EcoDelaySec = [int]$Loaded.EcoDelaySec }
        }
    } catch {
        $bak = $ConfigPath + ".bak"
        try { Move-Item $ConfigPath $bak -Force -ErrorAction Stop } catch {}
        Write-Host "Конфиг повреждён, сохранён как $bak, используются настройки по умолчанию." -ForegroundColor Yellow
        $script:TargetProcesses     = [System.Collections.ArrayList]::new($DefaultProcesses)
        $script:BackgroundProcesses = [System.Collections.ArrayList]::new($DefaultBgProcesses)
        $script:EcoDelaySec = $DefaultEcoDelaySec
        $script:IsSavingConfig = $false
        Save-Config
    }
} else {
    Save-Config
}
Update-NormalizedTargets

# =======================================================
# АВТОЗАПУСК (ЯРЛЫК В SHELL:STARTUP)
# =======================================================
$script:StartupShortcutPath = Join-Path ([Environment]::GetFolderPath('Startup')) "PowerPlanSwitcher.lnk"

function Test-StartupShortcut {
    return (Test-Path -LiteralPath $script:StartupShortcutPath)
}

function Add-StartupShortcut {
    $scriptPath = $PSCommandPath
    if ([string]::IsNullOrWhiteSpace($scriptPath) -or -not (Test-Path -LiteralPath $scriptPath)) {
        $scriptPath = Join-Path $ScriptDir "PowerPlanSwitcher.ps1"
    }
    $hostProc = Get-Process -Id $PID -ErrorAction SilentlyContinue
    $hostExe  = if ($hostProc -and $hostProc.ProcessName -in @('powershell', 'pwsh')) {
        "$($hostProc.ProcessName).exe"
    } else { 'powershell.exe' }

    $ws = New-Object -ComObject WScript.Shell
    try {
        $lnk = $ws.CreateShortcut($script:StartupShortcutPath)
        $lnk.TargetPath       = $hostExe
        $lnk.Arguments        = "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$scriptPath`""
        $lnk.WorkingDirectory = $ScriptDir
        $lnk.Description      = "Power Plan Switcher"
        $lnk.Save()
    } finally {
        if ($ws) { [void][System.Runtime.InteropServices.Marshal]::ReleaseComObject($ws) }
    }
}

function Remove-StartupShortcut {
    if (Test-Path -LiteralPath $script:StartupShortcutPath) {
        Remove-Item -LiteralPath $script:StartupShortcutPath -Force
    }
}

# Компиляция WinAPI (powrprof + user32 + OSD)
if (-not ([System.Management.Automation.PSTypeName]'WinAPIv8').Type) {
    Add-Type -ReferencedAssemblies System.Windows.Forms, System.Drawing -TypeDefinition @"
    using System;
    using System.Runtime.InteropServices;
    using System.Windows.Forms;
    public class WinAPIv8 {
        [DllImport("user32.dll")]
        public static extern IntPtr GetForegroundWindow();
        [DllImport("user32.dll")]
        public static extern bool SetForegroundWindow(IntPtr hWnd);
        [DllImport("user32.dll")]
        public static extern uint GetWindowThreadProcessId(IntPtr hWnd, out uint lpdwProcessId);
        [DllImport("user32.dll")]
        public static extern bool ShowWindow(IntPtr hWnd, int nCmdShow);
        [DllImport("user32.dll", SetLastError = true)]
        public static extern bool DestroyIcon(IntPtr hIcon);
        [DllImport("powrprof.dll", CharSet = CharSet.Auto)]
        public static extern uint PowerSetActiveScheme(IntPtr RootPowerKey, ref Guid SchemeGuid);
        [DllImport("powrprof.dll", CharSet = CharSet.Auto)]
        public static extern uint PowerGetActiveScheme(IntPtr RootPowerKey, out IntPtr ActivePolicyGuid);
        [DllImport("kernel32.dll")]
        public static extern IntPtr LocalFree(IntPtr hMem);
    }
    public class OsdOverlay : Form {
        protected override bool ShowWithoutActivation { get { return true; } }
        protected override CreateParams CreateParams {
            get {
                CreateParams cp = base.CreateParams;
                cp.ExStyle |= 0x08000000 | 0x00000080 | 0x00000008 | 0x00000020;
                return cp;
            }
        }
    }
"@
}

function Get-CurrentPowerScheme {
    $ptr = [IntPtr]::Zero
    $hr = [WinAPIv8]::PowerGetActiveScheme([IntPtr]::Zero, [ref]$ptr)
    if ($hr -eq 0 -and $ptr -ne [IntPtr]::Zero) {
        $g = [System.Runtime.InteropServices.Marshal]::PtrToStructure($ptr, [type][Guid])
        [void][WinAPIv8]::LocalFree($ptr)
        return $g.ToString()
    }
    return ""
}

# =======================================================
# ЭКРАННОЕ УВЕДОМЛЕНИЕ (OSD)
# =======================================================
$OsdForm = New-Object OsdOverlay
$OsdForm.FormBorderStyle = [System.Windows.Forms.FormBorderStyle]::None
$OsdForm.StartPosition   = [System.Windows.Forms.FormStartPosition]::Manual
$OsdForm.TopMost         = $true
$OsdForm.ShowInTaskbar   = $false
$OsdForm.BackColor       = [System.Drawing.Color]::FromArgb(25, 25, 28)
$OsdForm.Opacity         = 0.88
$OsdForm.Size            = New-Object System.Drawing.Size(440, 54)
$ScreenWidth = [System.Windows.Forms.Screen]::PrimaryScreen.Bounds.Width
$OsdForm.Location = New-Object System.Drawing.Point(([int](($ScreenWidth - $OsdForm.Width) / 2)), 60)

$OsdLabel = New-Object System.Windows.Forms.Label
$OsdLabel.Dock      = [System.Windows.Forms.DockStyle]::Fill
$OsdLabel.TextAlign = [System.Drawing.ContentAlignment]::MiddleCenter
$OsdLabel.Font      = New-Object System.Drawing.Font("Segoe UI", 14, [System.Drawing.FontStyle]::Bold)
$OsdForm.Controls.Add($OsdLabel)
$null = $OsdForm.Handle

$script:OsdHideAt = [DateTime]::MinValue

function Show-OsdMessage([string]$Text, [System.Drawing.Color]$Color) {
    $OsdLabel.Text      = $Text
    $OsdLabel.ForeColor = $Color
    [void][WinAPIv8]::ShowWindow($OsdForm.Handle, 4)
    $script:OsdHideAt = [DateTime]::Now.AddSeconds($OsdDurationSec)
}

function Set-PowerScheme($guid) {
    try {
        $g = [Guid]::new($guid)
        $hr = [WinAPIv8]::PowerSetActiveScheme([IntPtr]::Zero, [ref]$g)
        if ($hr -eq 0) { return $guid }
        Write-Host "Ошибка установки схемы $guid : HRESULT 0x$($hr.ToString('X8'))" -ForegroundColor Red
        return $script:LastSetPlan
    } catch {
        Write-Host "Исключение при установке схемы: $_" -ForegroundColor Red
        return $script:LastSetPlan
    }
}

# =======================================================
# ОКНО УПРАВЛЕНИЯ ПРОГРАММАМИ (ЕДИНЫЙ СПИСОК + РЕЖИМ)
# =======================================================
$script:IsDialogOpen = $false
$script:GridBinding  = $false

function Refresh-ProcessManagerGrid {
    param($Grid)
    if (-not $Grid -or $Grid.IsDisposed) { return }
    $wasBinding = $script:GridBinding
    $script:GridBinding = $true
    try {
        $Grid.Rows.Clear()

        $rows = [System.Collections.ArrayList]::new()
        foreach ($p in $script:TargetProcesses)     { [void]$rows.Add([PSCustomObject]@{ Name = $p; Mode = "В фокусе" }) }
        foreach ($p in $script:BackgroundProcesses) { [void]$rows.Add([PSCustomObject]@{ Name = $p; Mode = "Всегда" }) }
        $sorted = @($rows | Sort-Object Name)

        foreach ($r in $sorted) {
            $procBase = $r.Name -replace '\.exe$', ''
            $proc = Get-Process -Name $procBase -ErrorAction SilentlyContinue | Select-Object -First 1
            $running = [bool]$proc

            $icon = $null
            if ($proc) {
                try {
                    $path = $proc.MainModule.FileName
                    if ($path -and (Test-Path -LiteralPath $path)) {
                        $icon = [System.Drawing.Icon]::ExtractAssociatedIcon($path).ToBitmap()
                    }
                } catch {}
            }

            $idx = $Grid.Rows.Add()
            $Grid.Rows[$idx].Cells["Icon"].Value   = $icon
            $Grid.Rows[$idx].Cells["Name"].Value   = $r.Name
            $Grid.Rows[$idx].Cells["Mode"].Value   = $r.Mode
            $Grid.Rows[$idx].Cells["Status"].Value = if ($running) { "● Запущен" } else { "○ Не запущен" }
            $Grid.Rows[$idx].Cells["Status"].Style.ForeColor =
                if ($running) { [System.Drawing.Color]::SeaGreen } else { [System.Drawing.Color]::Gray }
        }
    } finally {
        $script:GridBinding = $wasBinding
    }
}

function Show-ProcessManagerDialog {
    if ($script:IsDialogOpen) { return }
    $script:IsDialogOpen = $true

    if ($script:TargetProcesses -isnot [System.Collections.ArrayList] -or $script:TargetProcesses.IsFixedSize) {
        $script:TargetProcesses = [System.Collections.ArrayList]::new([object[]]$script:TargetProcesses)
    }
    if ($script:BackgroundProcesses -isnot [System.Collections.ArrayList] -or $script:BackgroundProcesses.IsFixedSize) {
        $script:BackgroundProcesses = [System.Collections.ArrayList]::new([object[]]$script:BackgroundProcesses)
    }

    try {
        $dlg = New-Object System.Windows.Forms.Form
        $dlg.Text = "Программы"
        $dlg.Size = New-Object System.Drawing.Size(620, 460)
        $dlg.MinimumSize = New-Object System.Drawing.Size(500, 360)
        $dlg.StartPosition = [System.Windows.Forms.FormStartPosition]::CenterScreen
        $dlg.Font = New-Object System.Drawing.Font("Segoe UI", 9.5)

        $lblHelp = New-Object System.Windows.Forms.Label
        $lblHelp.Text = "«В фокусе» — схема производительности, только когда окно активно.   «Всегда» — пока процесс запущен (в т.ч. фон/рендер)."
        $lblHelp.Dock = [System.Windows.Forms.DockStyle]::Top
        $lblHelp.Height = 30
        $lblHelp.Padding = New-Object System.Windows.Forms.Padding(12, 8, 12, 0)
        $lblHelp.ForeColor = [System.Drawing.Color]::DimGray
        $dlg.Controls.Add($lblHelp)

        $grid = New-Object System.Windows.Forms.DataGridView
        $grid.Dock = [System.Windows.Forms.DockStyle]::Fill
        $grid.AllowUserToAddRows = $false
        $grid.AllowUserToDeleteRows = $false
        $grid.AllowUserToResizeRows = $false
        $grid.AllowUserToOrderColumns = $false
        $grid.RowHeadersVisible = $false
        $grid.SelectionMode = [System.Windows.Forms.DataGridViewSelectionMode]::FullRowSelect
        $grid.MultiSelect = $false
        $grid.EditMode = [System.Windows.Forms.DataGridViewEditMode]::EditOnEnter
        $grid.BackgroundColor = [System.Drawing.Color]::White
        $grid.BorderStyle = [System.Windows.Forms.BorderStyle]::None
        $grid.CellBorderStyle = [System.Windows.Forms.DataGridViewCellBorderStyle]::SingleHorizontal
        $grid.RowTemplate.Height = 30
        $grid.ColumnHeadersHeight = 32
        $grid.ColumnHeadersHeightSizeMode = 'DisableResizing'

        $colIcon = New-Object System.Windows.Forms.DataGridViewImageColumn
        $colIcon.Name = "Icon"; $colIcon.HeaderText = ""
        $colIcon.Width = 34
        $colIcon.Resizable = [System.Windows.Forms.DataGridViewTriState]::False
        $colIcon.ImageLayout = [System.Windows.Forms.DataGridViewImageCellLayout]::Zoom
        [void]$grid.Columns.Add($colIcon)

        $colName = New-Object System.Windows.Forms.DataGridViewTextBoxColumn
        $colName.Name = "Name"; $colName.HeaderText = "Программа"
        $colName.ReadOnly = $true
        $colName.AutoSizeMode = [System.Windows.Forms.DataGridViewAutoSizeColumnMode]::Fill
        [void]$grid.Columns.Add($colName)

        $colMode = New-Object System.Windows.Forms.DataGridViewComboBoxColumn
        $colMode.Name = "Mode"; $colMode.HeaderText = "Режим"
        [void]$colMode.Items.AddRange(@("В фокусе", "Всегда"))
        $colMode.FlatStyle = [System.Windows.Forms.FlatStyle]::Flat
        $colMode.DisplayStyle = [System.Windows.Forms.DataGridViewComboBoxDisplayStyle]::ComboBox
        $colMode.Width = 140
        [void]$grid.Columns.Add($colMode)

        $colStatus = New-Object System.Windows.Forms.DataGridViewTextBoxColumn
        $colStatus.Name = "Status"; $colStatus.HeaderText = "Статус"
        $colStatus.ReadOnly = $true
        $colStatus.Width = 120
        [void]$grid.Columns.Add($colStatus)

        $dlg.Controls.Add($grid)
        $grid.BringToFront()

        # ---------- Нижняя панель ----------
        $panelBottom = New-Object System.Windows.Forms.Panel
        $panelBottom.Dock = [System.Windows.Forms.DockStyle]::Bottom
        $panelBottom.Height = 48

        $btnAdd = New-Object System.Windows.Forms.Button
        $btnAdd.Text = "+  Добавить"; $btnAdd.Size = New-Object System.Drawing.Size(110, 30)
        $btnAdd.Location = New-Object System.Drawing.Point(10, 9)

        $btnRemove = New-Object System.Windows.Forms.Button
        $btnRemove.Text = "Удалить"; $btnRemove.Size = New-Object System.Drawing.Size(100, 30)
        $btnRemove.Location = New-Object System.Drawing.Point(128, 9)
        $btnRemove.Enabled = $false

        $btnRefresh = New-Object System.Windows.Forms.Button
        $btnRefresh.Text = "↻"; $btnRefresh.Size = New-Object System.Drawing.Size(32, 30)
        $btnRefresh.Location = New-Object System.Drawing.Point(236, 9)

        $btnDone = New-Object System.Windows.Forms.Button
        $btnDone.Text = "Готово"; $btnDone.Size = New-Object System.Drawing.Size(90, 30)
        $btnDone.Anchor = [System.Windows.Forms.AnchorStyles]::Top -bor [System.Windows.Forms.AnchorStyles]::Right
        $btnDone.Location = New-Object System.Drawing.Point(10, 9)

        $panelBottom.Controls.AddRange(@($btnAdd, $btnRemove, $btnRefresh, $btnDone))
        $dlg.Controls.Add($panelBottom)

        # Позиционируем «Готово» справа после лэйаута
        $dlg.Add_Load({
            if ($btnDone -and -not $btnDone.IsDisposed) {
                $btnDone.Location = New-Object System.Drawing.Point(($panelBottom.Width - 100), 9)
            }
        })
        $panelBottom.Add_Resize({
            if ($btnDone -and -not $btnDone.IsDisposed -and $panelBottom.Width -gt 100) {
                $btnDone.Location = New-Object System.Drawing.Point(($panelBottom.Width - 100), 9)
            }
        })

        # ---------- Смена режима в строке ----------
        $grid.Add_CellValueChanged({
            param($sender, $e)
            if ($script:GridBinding) { return }
            if ($e.RowIndex -lt 0 -or $e.ColumnIndex -lt 0) { return }
            if ($grid.IsDisposed) { return }
            if ($e.ColumnIndex -ne $grid.Columns["Mode"].Index) { return }

            $row = $grid.Rows[$e.RowIndex]
            $name = $row.Cells["Name"].Value
            if (-not $name) { return }
            $newMode = $row.Cells["Mode"].Value
            if (-not $newMode) { return }

            foreach ($list in @($script:TargetProcesses, $script:BackgroundProcesses)) {
                for ($i = $list.Count - 1; $i -ge 0; $i--) {
                    if ($list[$i] -ieq $name) { $list.RemoveAt($i) }
                }
            }
            if ($newMode -eq "Всегда") {
                [void]$script:BackgroundProcesses.Add($name)
            } else {
                [void]$script:TargetProcesses.Add($name)
            }
            Save-Config
            Update-NormalizedTargets
            $btnRemove.Enabled = $true
        })

        $grid.Add_DataError({ param($sender, $e) $e.ThrowException = $false })
        $grid.Add_SelectionChanged({ $btnRemove.Enabled = ($grid.SelectedRows.Count -gt 0) })

        # ---------- Контекстное меню ----------
        $ctx = New-Object System.Windows.Forms.ContextMenuStrip
        $miFocused = New-Object System.Windows.Forms.ToolStripMenuItem("Режим: В фокусе")
        $miAlways  = New-Object System.Windows.Forms.ToolStripMenuItem("Режим: Всегда")
        $miSep     = New-Object System.Windows.Forms.ToolStripSeparator
        $miRemove  = New-Object System.Windows.Forms.ToolStripMenuItem("Удалить")
        $miFocused.Add_Click({
            if ($grid.SelectedRows.Count -eq 0) { return }
            $grid.SelectedRows[0].Cells["Mode"].Value = "В фокусе"
        })
        $miAlways.Add_Click({
            if ($grid.SelectedRows.Count -eq 0) { return }
            $grid.SelectedRows[0].Cells["Mode"].Value = "Всегда"
        })
        $miRemove.Add_Click({ $btnRemove.PerformClick() })
        [void]$ctx.Items.AddRange(@($miFocused, $miAlways, $miSep, $miRemove))
        $grid.ContextMenuStrip = $ctx

        # ---------- Действия ----------
        $btnRefresh.Add_Click({ Refresh-ProcessManagerGrid -Grid $grid })

        $btnRemove.Add_Click({
            if ($grid.SelectedRows.Count -eq 0) { return }
            $name = $grid.SelectedRows[0].Cells["Name"].Value
            if (-not $name) { return }
            foreach ($list in @($script:TargetProcesses, $script:BackgroundProcesses)) {
                for ($i = $list.Count - 1; $i -ge 0; $i--) {
                    if ($list[$i] -ieq $name) { $list.RemoveAt($i) }
                }
            }
            Save-Config
            Update-NormalizedTargets
            Refresh-ProcessManagerGrid -Grid $grid
        })

        $btnAdd.Add_Click({
            $addDlg = New-Object System.Windows.Forms.Form
            $addDlg.Text = "Добавить программу"
            $addDlg.Size = New-Object System.Drawing.Size(460, 280)
            $addDlg.StartPosition = [System.Windows.Forms.FormStartPosition]::CenterParent
            $addDlg.FormBorderStyle = [System.Windows.Forms.FormBorderStyle]::FixedDialog
            $addDlg.MaximizeBox = $false; $addDlg.MinimizeBox = $false
            $addDlg.Font = New-Object System.Drawing.Font("Segoe UI", 9.5)

            $lblName = New-Object System.Windows.Forms.Label
            $lblName.Text = "Имя процесса (или выбери из запущенных):"
            $lblName.Location = New-Object System.Drawing.Point(14, 15)
            $lblName.AutoSize = $true
            $addDlg.Controls.Add($lblName)

            $cmbName = New-Object System.Windows.Forms.ComboBox
            $cmbName.Location = New-Object System.Drawing.Point(14, 38)
            $cmbName.Size = New-Object System.Drawing.Size(320, 25)
            $cmbName.DropDownStyle = [System.Windows.Forms.ComboBoxStyle]::DropDown
            $cmbName.AutoCompleteMode = [System.Windows.Forms.AutoCompleteMode]::SuggestAppend
            $cmbName.AutoCompleteSource = [System.Windows.Forms.AutoCompleteSource]::ListItems
            $addDlg.Controls.Add($cmbName)

            $selfPid = $PID
            $sysIgnore = @("explorer","ApplicationFrameHost","TextInputHost","SystemSettings",
                "ShellExperienceHost","StartMenuExperienceHost","SearchHost","RuntimeBroker",
                "sihost","ctfmon","taskhostw","dllhost","conhost","svchost","csrss",
                "winlogon","fontdrvhost","dwm","SecurityHealthSystray","WidgetService","Widgets")
            Get-Process -ErrorAction SilentlyContinue | Where-Object {
                $_.Id -ne $selfPid -and $_.SessionId -gt 0 -and $_.ProcessName -notin $sysIgnore
            } | Sort-Object ProcessName -Unique | ForEach-Object {
                [void]$cmbName.Items.Add("$($_.ProcessName).exe")
            }

            $btnBrowse = New-Object System.Windows.Forms.Button
            $btnBrowse.Text = "Обзор…"
            $btnBrowse.Location = New-Object System.Drawing.Point(340, 37)
            $btnBrowse.Size = New-Object System.Drawing.Size(90, 27)
            $addDlg.Controls.Add($btnBrowse)
            $btnBrowse.Add_Click({
                $ofd = New-Object System.Windows.Forms.OpenFileDialog
                $ofd.Filter = "Исполняемые файлы (*.exe)|*.exe"
                if ($ofd.ShowDialog($addDlg) -eq [System.Windows.Forms.DialogResult]::OK) {
                    $cmbName.Text = [System.IO.Path]::GetFileName($ofd.FileName)
                }
            })

            $grpMode = New-Object System.Windows.Forms.GroupBox
            $grpMode.Text = "Режим"
            $grpMode.Location = New-Object System.Drawing.Point(14, 76)
            $grpMode.Size = New-Object System.Drawing.Size(416, 82)
            $addDlg.Controls.Add($grpMode)

            $rbFocused = New-Object System.Windows.Forms.RadioButton
            $rbFocused.Text = "В фокусе — только когда окно активно"
            $rbFocused.Location = New-Object System.Drawing.Point(12, 22)
            $rbFocused.AutoSize = $true; $rbFocused.Checked = $true
            $grpMode.Controls.Add($rbFocused)

            $rbAlways = New-Object System.Windows.Forms.RadioButton
            $rbAlways.Text = "Всегда — пока процесс запущен (фон/рендер)"
            $rbAlways.Location = New-Object System.Drawing.Point(12, 48)
            $rbAlways.AutoSize = $true
            $grpMode.Controls.Add($rbAlways)

            $btnOk = New-Object System.Windows.Forms.Button
            $btnOk.Text = "Добавить"; $btnOk.Size = New-Object System.Drawing.Size(90, 30)
            $btnOk.Location = New-Object System.Drawing.Point(246, 200)
            $addDlg.Controls.Add($btnOk)

            $btnCancel = New-Object System.Windows.Forms.Button
            $btnCancel.Text = "Отмена"; $btnCancel.Size = New-Object System.Drawing.Size(90, 30)
            $btnCancel.Location = New-Object System.Drawing.Point(340, 200)
            $addDlg.Controls.Add($btnCancel)
            $btnCancel.Add_Click({ $addDlg.Close() })

            $btnOk.Add_Click({
                $raw = $cmbName.Text.Trim().Trim('"')
                if ([string]::IsNullOrWhiteSpace($raw)) { return }
                $name = [System.IO.Path]::GetFileName($raw)
                if ([string]::IsNullOrWhiteSpace($name)) { return }
                if ($name -notmatch '\.exe$') { $name += ".exe" }

                $dup = ($script:TargetProcesses | Where-Object { $_ -ieq $name }) -or
                       ($script:BackgroundProcesses | Where-Object { $_ -ieq $name })
                if ($dup) {
                    [System.Windows.Forms.MessageBox]::Show($addDlg, "«$name» уже в списке.",
                        "Информация", 'OK', 'Information') | Out-Null
                    return
                }
                if ($rbAlways.Checked) {
                    [void]$script:BackgroundProcesses.Add($name)
                } else {
                    [void]$script:TargetProcesses.Add($name)
                }
                Save-Config
                Update-NormalizedTargets
                Refresh-ProcessManagerGrid -Grid $grid
                $addDlg.Close()
            })

            $addDlg.AcceptButton = $btnOk
            $addDlg.CancelButton = $btnCancel

            [void]$addDlg.ShowDialog($dlg)
            $addDlg.Dispose()
        })

        $btnDone.Add_Click({ $dlg.Close() })

        Refresh-ProcessManagerGrid -Grid $grid

        [void]$dlg.ShowDialog()
        $dlg.Dispose()
    } finally {
        $script:IsDialogOpen = $false
        $script:EcoSwitchScheduledAt = $null
        $script:GridBinding = $false
    }
}

# =======================================================
# ИКОНКА В ТРЕЕ И МЕНЮ (ВЕКТОРНЫЙ ДИЗАЙН 32x32)
# =======================================================
function New-PowerTrayIcon([bool]$IsGamePlan, [bool]$IsAutoMode) {
    $size = 32
    $bmp = New-Object System.Drawing.Bitmap($size, $size)
    $g = [System.Drawing.Graphics]::FromImage($bmp)
    $g.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
    $g.PixelOffsetMode = [System.Drawing.Drawing2D.PixelOffsetMode]::HighQuality
    $g.Clear([System.Drawing.Color]::Transparent)

    $rect = New-Object System.Drawing.Rectangle(2, 2, 27, 27)
    $radius = 8
    $path = New-Object System.Drawing.Drawing2D.GraphicsPath
    $path.AddArc($rect.X, $rect.Y, $radius, $radius, 180, 90)
    $path.AddArc($rect.Right - $radius, $rect.Y, $radius, $radius, 270, 90)
    $path.AddArc($rect.Right - $radius, $rect.Bottom - $radius, $radius, $radius, 0, 90)
    $path.AddArc($rect.X, $rect.Bottom - $radius, $radius, $radius, 90, 90)
    $path.CloseFigure()

    if ($IsGamePlan) {
        $bgColor = [System.Drawing.Color]::FromArgb(255, 14, 165, 233)
        $fgColor = [System.Drawing.Color]::White
    } else {
        $bgColor = [System.Drawing.Color]::FromArgb(255, 245, 158, 11)
        $fgColor = [System.Drawing.Color]::FromArgb(255, 24, 24, 27)
    }

    $bgBrush = New-Object System.Drawing.SolidBrush($bgColor)
    $g.FillPath($bgBrush, $path)

    $borderPen = New-Object System.Drawing.Pen([System.Drawing.Color]::FromArgb(70, 255, 255, 255), 1.2)
    $g.DrawPath($borderPen, $path)

    $fgBrush = New-Object System.Drawing.SolidBrush($fgColor)
    if ($IsGamePlan) {
        [System.Drawing.PointF[]]$bolt = @(
            (New-Object System.Drawing.PointF(17.5, 5.5)),
            (New-Object System.Drawing.PointF(9.0, 17.0)),
            (New-Object System.Drawing.PointF(15.0, 17.0)),
            (New-Object System.Drawing.PointF(13.5, 25.5)),
            (New-Object System.Drawing.PointF(22.0, 14.0)),
            (New-Object System.Drawing.PointF(16.0, 14.0))
        )
        $g.FillPolygon($fgBrush, $bolt)
    } else {
        $leafPath = New-Object System.Drawing.Drawing2D.GraphicsPath
        $leafPath.AddBezier(9.5, 21.5, 9.0, 12.0, 15.0, 8.0, 22.5, 8.5)
        $leafPath.AddBezier(22.5, 8.5, 23.0, 16.5, 18.5, 22.0, 9.5, 21.5)
        $g.FillPath($fgBrush, $leafPath)

        $stemPen = New-Object System.Drawing.Pen($bgColor, 1.8)
        $stemPen.StartCap = [System.Drawing.Drawing2D.LineCap]::Round
        $stemPen.EndCap   = [System.Drawing.Drawing2D.LineCap]::Round
        $g.DrawLine($stemPen, 11.5, 19.5, 18.0, 13.0)
        $stemPen.Dispose()
        $leafPath.Dispose()
    }

    if ($IsAutoMode) {
        $badgeBg = New-Object System.Drawing.SolidBrush([System.Drawing.Color]::FromArgb(255, 20, 20, 23))
        $badgeFg = New-Object System.Drawing.SolidBrush([System.Drawing.Color]::FromArgb(255, 34, 197, 94))
        $g.FillEllipse($badgeBg, 18, 18, 13, 13)
        $g.FillEllipse($badgeFg, 20, 20, 9, 9)
        $badgeBg.Dispose()
        $badgeFg.Dispose()
    }

    $hIcon = $bmp.GetHicon()
    $icon = [System.Drawing.Icon]::FromHandle($hIcon).Clone()
    [void][WinAPIv8]::DestroyIcon($hIcon)

    $bgBrush.Dispose()
    $fgBrush.Dispose()
    $borderPen.Dispose()
    $path.Dispose()
    $g.Dispose()
    $bmp.Dispose()
    return $icon
}

$IconAutoEco  = New-PowerTrayIcon $false $true
$IconAutoGame = New-PowerTrayIcon $true  $true
$IconManEco   = New-PowerTrayIcon $false $false
$IconManGame  = New-PowerTrayIcon $true  $false

$MsgForm = New-Object System.Windows.Forms.Form
$MsgForm.ShowInTaskbar = $false
$MsgForm.FormBorderStyle = [System.Windows.Forms.FormBorderStyle]::None
$MsgForm.Size = New-Object System.Drawing.Size(1, 1)
$MsgForm.Opacity = 0
$null = $MsgForm.Handle

$NotifyIcon = New-Object System.Windows.Forms.NotifyIcon
$NotifyIcon.Icon = $IconAutoEco
$NotifyIcon.Text = "Авто · Экономия"
$NotifyIcon.Visible = $true

$ContextMenu = New-Object System.Windows.Forms.ContextMenuStrip
$MenuAuto = New-Object System.Windows.Forms.ToolStripMenuItem("Авто (по списку программ)")
$MenuEco  = New-Object System.Windows.Forms.ToolStripMenuItem("Всегда: Экономия")
$MenuGame = New-Object System.Windows.Forms.ToolStripMenuItem("Всегда: Производительность")
$MenuSep1 = New-Object System.Windows.Forms.ToolStripSeparator
$MenuApps = New-Object System.Windows.Forms.ToolStripMenuItem("Управление списками программ (exe)...")
$MenuDelay = New-Object System.Windows.Forms.ToolStripMenuItem("Задержка перехода в экономию")

$DelayPresets = @(
    @{ Sec = 0;  Label = "0 сек (мгновенно)" },
    @{ Sec = 3;  Label = "3 секунды" },
    @{ Sec = 5;  Label = "5 секунд" },
    @{ Sec = 10; Label = "10 секунд" },
    @{ Sec = 15; Label = "15 секунд" },
    @{ Sec = 30; Label = "30 секунд" },
    @{ Sec = 60; Label = "60 секунд" }
)

$script:DelayMenuItems = @()
foreach ($preset in $DelayPresets) {
    $subItem = New-Object System.Windows.Forms.ToolStripMenuItem($preset.Label)
    $subItem.Tag = $preset.Sec
    $subItem.Checked = ($script:EcoDelaySec -eq $preset.Sec)
    $subItem.Add_Click({
        param($sender, $e)
        $script:EcoDelaySec = [int]$sender.Tag
        Save-Config
        foreach ($item in $script:DelayMenuItems) {
            $item.Checked = ([int]$item.Tag -eq $script:EcoDelaySec)
        }
        $script:EcoSwitchScheduledAt = $null
        $now = [DateTime]::Now
        Write-Host "[$($now.ToString('HH:mm:ss'))] Задержка перехода в экономию: $($script:EcoDelaySec) сек." -ForegroundColor Gray
        Show-OsdMessage "Задержка экономии: $($script:EcoDelaySec) сек." ([System.Drawing.Color]::LightGray)
    })
    [void]$MenuDelay.DropDownItems.Add($subItem)
    $script:DelayMenuItems += $subItem
}

$MenuStartup = New-Object System.Windows.Forms.ToolStripMenuItem("Запускать при входе в систему")
$MenuStartup.CheckOnClick = $true
$MenuStartup.Checked = Test-StartupShortcut

$MenuSep2 = New-Object System.Windows.Forms.ToolStripSeparator
$MenuExit = New-Object System.Windows.Forms.ToolStripMenuItem("Выход")
$ContextMenu.Items.AddRange(@($MenuAuto, $MenuEco, $MenuGame, $MenuSep1, $MenuApps, $MenuDelay, $MenuStartup, $MenuSep2, $MenuExit))
$MenuAuto.Checked = $true

$ContextMenu.Add_Opening({
    $MenuStartup.Checked = Test-StartupShortcut
})

# =======================================================
# ЛОГИКА ПЕРЕКЛЮЧЕНИЯ РЕЖИМОВ И ОБНОВЛЕНИЯ ИНДИКАЦИИ
# =======================================================
$script:Mode = 0
$script:LastSetPlan = Get-CurrentPowerScheme
$script:EcoSwitchScheduledAt = $null
$script:ProcNameCache      = @{}
$script:LastFgPid          = -1
$script:LastFgName         = ""
$script:ProcCacheLastClean = [DateTime]::Now
$script:LastBgCheck        = [DateTime]::MinValue
$script:CachedBgMatchName  = ""

function Update-TrayVisuals {
    $isGamePlan = ($script:LastSetPlan -ieq $GamePlan)
    $planLabel  = if ($isGamePlan) { "Производительность" } else { "Экономия" }
    if ($script:Mode -eq 0) {
        $NotifyIcon.Icon = if ($isGamePlan) { $IconAutoGame } else { $IconAutoEco }
        $NotifyIcon.Text = "Авто · $planLabel"
    } elseif ($script:Mode -eq 1) {
        $NotifyIcon.Icon = $IconManEco
        $NotifyIcon.Text = "Всегда · Экономия"
    } else {
        $NotifyIcon.Icon = $IconManGame
        $NotifyIcon.Text = "Всегда · Производительность"
    }
}

function Set-ScriptMode([int]$NewMode) {
    $script:Mode = $NewMode
    $script:EcoSwitchScheduledAt = $null
    $MenuAuto.Checked = ($NewMode -eq 0)
    $MenuEco.Checked  = ($NewMode -eq 1)
    $MenuGame.Checked = ($NewMode -eq 2)
    $now = [DateTime]::Now
    switch ($NewMode) {
        0 {
            Write-Host "[$($now.ToString('HH:mm:ss'))] Режим: Авто (отслеживание списка программ)" -ForegroundColor Green
            Show-OsdMessage "Питание: Авто" ([System.Drawing.Color]::LightGreen)
        }
        1 {
            $script:LastSetPlan = Set-PowerScheme $EcoPlan
            Write-Host "[$($now.ToString('HH:mm:ss'))] Режим: Всегда — Экономия" -ForegroundColor Yellow
            Show-OsdMessage "Питание: Экономия" ([System.Drawing.Color]::Gold)
        }
        2 {
            $script:LastSetPlan = Set-PowerScheme $GamePlan
            Write-Host "[$($now.ToString('HH:mm:ss'))] Режим: Всегда — Производительность" -ForegroundColor Cyan
            Show-OsdMessage "Питание: Производительность" ([System.Drawing.Color]::DeepSkyBlue)
        }
    }
    Update-TrayVisuals
}

$MenuAuto.Add_Click({ Set-ScriptMode 0 })
$MenuEco.Add_Click({  Set-ScriptMode 1 })
$MenuGame.Add_Click({ Set-ScriptMode 2 })
$MenuApps.Add_Click({ Show-ProcessManagerDialog })
$MenuStartup.Add_Click({
    $now = [DateTime]::Now
    if ($MenuStartup.Checked) {
        try {
            Add-StartupShortcut
            Write-Host "[$($now.ToString('HH:mm:ss'))] Автозапуск включён" -ForegroundColor Green
        } catch {
            $MenuStartup.Checked = $false
            [void][System.Windows.Forms.MessageBox]::Show("Не удалось создать ярлык:`n$_", "Ошибка", 'OK', 'Error')
        }
    } else {
        try {
            Remove-StartupShortcut
            Write-Host "[$($now.ToString('HH:mm:ss'))] Автозапуск выключен" -ForegroundColor Gray
        } catch {
            $MenuStartup.Checked = $true
            [void][System.Windows.Forms.MessageBox]::Show("Не удалось удалить ярлык:`n$_", "Ошибка", 'OK', 'Error')
        }
    }
})
$MenuExit.Add_Click({ [System.Windows.Forms.Application]::ExitThread() })

$NotifyIcon.Add_MouseUp({
    param($sender, $e)
    if ($e.Button -eq [System.Windows.Forms.MouseButtons]::Left) {
        Set-ScriptMode (($script:Mode + 1) % 3)
    } elseif ($e.Button -eq [System.Windows.Forms.MouseButtons]::Right) {
        [void][WinAPIv8]::SetForegroundWindow($MsgForm.Handle)
        $ContextMenu.Show([System.Windows.Forms.Cursor]::Position)
    }
})

Write-Host "Мониторинг запущен. Управление: иконка в системном трее." -ForegroundColor Green
Write-Host "В фокусе (игры): $($script:NormalizedTargets -join ', ')" -ForegroundColor Gray
Write-Host "Всегда при запуске (фон): $($script:NormalizedBgTargets -join ', ')" -ForegroundColor Gray
Write-Host "Задержка перехода в экономию: $($script:EcoDelaySec) сек." -ForegroundColor Gray

$Timer = New-Object System.Windows.Forms.Timer
$Timer.Interval = 150
$Timer.Add_Tick({
    $now = [DateTime]::Now

    if ($script:OsdHideAt -ne [DateTime]::MinValue -and $now -ge $script:OsdHideAt) {
        [void][WinAPIv8]::ShowWindow($OsdForm.Handle, 0)
        $script:OsdHideAt = [DateTime]::MinValue
    }

    if ($script:Mode -eq 0 -and -not $script:IsDialogOpen) {
        $hwnd = [WinAPIv8]::GetForegroundWindow()
        $pidOut = 0
        [void][WinAPIv8]::GetWindowThreadProcessId($hwnd, [ref]$pidOut)

        if (($now - $script:ProcCacheLastClean).TotalMinutes -ge 10 -or $script:ProcNameCache.Count -gt 512) {
            $script:ProcNameCache.Clear()
            $script:ProcCacheLastClean = $now
        }

        $fgProcName = ""
        if ($pidOut -gt 0) {
            if ($pidOut -eq $script:LastFgPid -and $script:LastFgName) {
                $fgProcName = $script:LastFgName
            } elseif ($script:ProcNameCache.ContainsKey($pidOut)) {
                $fgProcName = $script:ProcNameCache[$pidOut]
                $script:LastFgPid  = $pidOut
                $script:LastFgName = $fgProcName
            } else {
                $p = Get-Process -Id $pidOut -ErrorAction SilentlyContinue
                if ($p) {
                    $fgProcName = $p.ProcessName
                    $script:ProcNameCache[$pidOut] = $fgProcName
                    $script:LastFgPid  = $pidOut
                    $script:LastFgName = $fgProcName
                }
            }
        } else {
            $script:LastFgPid  = -1
            $script:LastFgName = ""
        }

        if (($now - $script:LastBgCheck).TotalSeconds -ge 1) {
            $script:LastBgCheck = $now
            $script:CachedBgMatchName = ""
            if ($script:NormalizedBgTargets.Count -gt 0) {
                $bgMatch = Get-Process -Name $script:NormalizedBgTargets -ErrorAction SilentlyContinue | Select-Object -First 1
                if ($bgMatch) {
                    $script:CachedBgMatchName = $bgMatch.ProcessName
                }
            }
        }

        $activeReason = ""
        if ($script:NormalizedTargets -contains $fgProcName) {
            $activeReason = "окно в фокусе ($fgProcName)"
        } elseif ($script:CachedBgMatchName -ne "") {
            $activeReason = "фоновый процесс ($($script:CachedBgMatchName))"
        }

        if ($activeReason -ne "") {
            if ($null -ne $script:EcoSwitchScheduledAt) {
                $script:EcoSwitchScheduledAt = $null
                Write-Host "[$($now.ToString('HH:mm:ss'))] Авто: активен $activeReason (переход в экономию отменен)" -ForegroundColor DarkCyan
            }
            if ($script:LastSetPlan -ine $GamePlan) {
                $script:LastSetPlan = Set-PowerScheme $GamePlan
                Update-TrayVisuals
                Write-Host "[$($now.ToString('HH:mm:ss'))] Авто: обнаружен $activeReason -> схема Производительность" -ForegroundColor Cyan
            }
        } else {
            if ($script:LastSetPlan -ine $EcoPlan) {
                if ($script:EcoDelaySec -le 0) {
                    $script:LastSetPlan = Set-PowerScheme $EcoPlan
                    $script:EcoSwitchScheduledAt = $null
                    Update-TrayVisuals
                    Write-Host "[$($now.ToString('HH:mm:ss'))] Авто: целевые процессы неактивны -> схема Экономия" -ForegroundColor Yellow
                } else {
                    if ($null -eq $script:EcoSwitchScheduledAt) {
                        $script:EcoSwitchScheduledAt = $now.AddSeconds($script:EcoDelaySec)
                        Write-Host "[$($now.ToString('HH:mm:ss'))] Авто: целевые процессы неактивны -> схема Экономия через $($script:EcoDelaySec) сек..." -ForegroundColor DarkYellow
                    } elseif ($now -ge $script:EcoSwitchScheduledAt) {
                        $script:LastSetPlan = Set-PowerScheme $EcoPlan
                        $script:EcoSwitchScheduledAt = $null
                        Update-TrayVisuals
                        Write-Host "[$($now.ToString('HH:mm:ss'))] Авто: задержка истекла -> схема Экономия" -ForegroundColor Yellow
                    }
                }
            }
        }
    }
})

$Timer.Start()

try {
    [System.Windows.Forms.Application]::Run()
} finally {
    $Timer.Stop()
    $Timer.Dispose()
    $NotifyIcon.Visible = $false
    $NotifyIcon.Dispose()
    $IconAutoEco.Dispose()
    $IconAutoGame.Dispose()
    $IconManEco.Dispose()
    $IconManGame.Dispose()
    $OsdForm.Dispose()
    $MsgForm.Dispose()
}