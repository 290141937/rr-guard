param([switch]$Tray)

$ErrorActionPreference = 'Stop'
$Script:AppTitle   = '重启还原（单机版）'
$Script:StateFile  = '_qh_protect_state.data'
$Script:ServiceName = 'SysRestoreDriver'
$Script:DefaultPwd = '67335945'
$Script:BaseDir    = Split-Path -Parent $MyInvocation.MyCommand.Definition
if (-not $Script:BaseDir) { $Script:BaseDir = (Get-Location).Path }
$Script:DataDir    = Join-Path $env:ProgramData 'RRGuard'
$Script:ConfigFile = Join-Path $Script:DataDir 'config.ini'
$Script:ReallyExit = $false

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
[System.Windows.Forms.Application]::EnableVisualStyles()

function Test-Admin {
    $p = New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())
    return $p.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

if (-not (Test-Admin)) {
    $psi = New-Object Diagnostics.ProcessStartInfo
    $psi.FileName = 'powershell.exe'
    $psi.Arguments = '-NoProfile -ExecutionPolicy Bypass -File "' + $MyInvocation.MyCommand.Definition + '"'
    $psi.Verb = 'runas'
    try { [Diagnostics.Process]::Start($psi) | Out-Null } catch { }
    exit
}

function Get-Hash([string]$s) {
    $sha = [Security.Cryptography.SHA256]::Create()
    $b = [Text.Encoding]::UTF8.GetBytes($s)
    $h = $sha.ComputeHash($b)
    $sb = ''
    foreach ($x in $h) { $sb += $x.ToString('x2') }
    return $sb
}

function Read-Config {
    $h = @{}
    if (Test-Path $Script:ConfigFile) {
        foreach ($line in [IO.File]::ReadAllLines($Script:ConfigFile)) {
            if ($line -match '^\s*([^=]+)=(.*)$') { $h[$matches[1].Trim()] = $matches[2].Trim() }
        }
    }
    return $h
}

function Write-Config($h) {
    if (-not (Test-Path $Script:DataDir)) { New-Item -ItemType Directory -Path $Script:DataDir -Force | Out-Null }
    $lines = @()
    foreach ($k in $h.Keys) { $lines += ($k + '=' + $h[$k]) }
    [IO.File]::WriteAllLines($Script:ConfigFile, $lines)
}

$cfg = Read-Config
if (-not $cfg.ContainsKey('pwd')) { $cfg['pwd'] = Get-Hash $Script:DefaultPwd; Write-Config $cfg }
if (-not $cfg.ContainsKey('merge')) { $cfg['merge'] = '0' }
if (-not $cfg.ContainsKey('vols')) { $cfg['vols'] = 'C:\' }

function Test-Driver {
    $s = Get-Service -Name $Script:ServiceName -ErrorAction SilentlyContinue
    if ($s -eq $null) { return $false }
    return $true
}

function Get-VolState([string]$root) {
    $p = Join-Path $root $Script:StateFile
    if (-not [IO.File]::Exists($p)) { return 'None' }
    try {
        $fs = New-Object IO.FileStream($p, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite)
        $b = $fs.ReadByte()
        $fs.Close()
        if ($b -eq 1) { return 'On' }
        return 'Off'
    } catch { return 'Unknown' }
}

function Set-VolState([string]$root, [bool]$on) {
    $p = Join-Path $root $Script:StateFile
    if ([IO.File]::Exists($p)) {
        try { [IO.File]::SetAttributes($p, [IO.FileAttributes]::Normal) } catch { }
    }
    $buf = New-Object 'byte[]' 1048576
    if ($on) { $buf[0] = 1 }
    $fs = New-Object IO.FileStream($p, [IO.FileMode]::Create, [IO.FileAccess]::Write, [IO.FileShare]::ReadWrite)
    $fs.Write($buf, 0, $buf.Length)
    $fs.Close()
    [IO.File]::SetAttributes($p, ([IO.FileAttributes]::Hidden -bor [IO.FileAttributes]::System))
}

function Fmt-Size($b) {
    if ($b -ge 1073741824) { return ('{0:N1} GB' -f ($b / 1073741824)) }
    return ('{0:N0} MB' -f ($b / 1048576))
}

function Get-VolList {
    $r = @()
    foreach ($d in [IO.DriveInfo]::GetDrives()) {
        if ($d.DriveType -ne [IO.DriveType]::Fixed) { continue }
        if (-not $d.IsReady) { continue }
        $fmt = ''
        try { $fmt = $d.DriveFormat } catch { }
        $o = @{}
        $o['Root']   = $d.RootDirectory.FullName
        $o['Label']  = $d.VolumeLabel
        $o['Format'] = $fmt
        $o['Total']  = $d.TotalSize
        $o['Free']   = $d.TotalFreeSpace
        $o['State']  = Get-VolState $d.RootDirectory.FullName
        $r += , $o
    }
    return $r
}

function Show-PwdDialog([string]$caption) {
    $f = New-Object Windows.Forms.Form
    $f.Text = $caption
    $f.ClientSize = New-Object Drawing.Size(320, 120)
    $f.StartPosition = 'CenterParent'
    $f.FormBorderStyle = 'FixedDialog'
    $f.MaximizeBox = $false
    $f.MinimizeBox = $false
    $lbl = New-Object Windows.Forms.Label
    $lbl.Text = '请输入管理密码：'
    $lbl.Location = New-Object Drawing.Point(16, 16)
    $lbl.AutoSize = $true
    $f.Controls.Add($lbl)
    $tb = New-Object Windows.Forms.TextBox
    $tb.Location = New-Object Drawing.Point(16, 40)
    $tb.Size = New-Object Drawing.Size(280, 24)
    $tb.PasswordChar = '*'
    $f.Controls.Add($tb)
    $ok = New-Object Windows.Forms.Button
    $ok.Text = '确定'
    $ok.Location = New-Object Drawing.Point(130, 80)
    $ok.Size = New-Object Drawing.Size(75, 26)
    $ok.DialogResult = 'OK'
    $f.Controls.Add($ok)
    $cancel = New-Object Windows.Forms.Button
    $cancel.Text = '取消'
    $cancel.Location = New-Object Drawing.Point(215, 80)
    $cancel.Size = New-Object Drawing.Size(75, 26)
    $cancel.DialogResult = 'Cancel'
    $f.Controls.Add($cancel)
    $f.AcceptButton = $ok
    $f.CancelButton = $cancel
    $f.Add_Shown({ $tb.Focus() })
    if ($f.ShowDialog() -eq 'OK') { return $tb.Text }
    return $null
}

function Confirm-Pwd {
    $t = Show-PwdDialog '管理密码'
    if ($t -eq $null) { return $false }
    $c = Read-Config
    if ((Get-Hash $t) -eq $c['pwd']) { return $true }
    [Windows.Forms.MessageBox]::Show('密码错误。', '提示', 'OK', 'Warning') | Out-Null
    return $false
}

function Ask([string]$text, [string]$title) {
    $r = [Windows.Forms.MessageBox]::Show($text, $title, 'YesNo', 'Question')
    return ($r -eq 'Yes')
}

function Reboot-Now([string]$why) {
    Start-Process -FilePath 'shutdown.exe' -ArgumentList '/r', '/t', '8', '/c', $why -WindowStyle Hidden
}

function Ensure-Autostart {
    $cmd = 'powershell.exe -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "' + (Join-Path $Script:BaseDir 'RRManager.ps1') + '" -Tray'
    $tn = 'RRGuard'
    $q = 'schtasks /query /tn ' + $tn + ' >nul 2>&1'
    cmd /c $q
    if ($LASTEXITCODE -ne 0) {
        $args2 = '/create /tn ' + $tn + ' /tr "' + $cmd + '" /sc onlogon /rl highest /f'
        Start-Process -FilePath 'schtasks.exe' -ArgumentList $args2 -Wait -WindowStyle Hidden
    }
}

$Script:LV = $null
$Script:StatusLabel = $null

function Refresh-List {
    $Script:LV.Items.Clear()
    $c = Read-Config
    $saved = @()
    if ($c.ContainsKey('vols')) { $saved = $c['vols'].Split(';') }
    foreach ($v in Get-VolList) {
        $it = New-Object Windows.Forms.ListViewItem($v['Root'])
        $lbl = $v['Label']
        if ($lbl -eq $null) { $lbl = '' }
        $it.SubItems.Add($lbl) | Out-Null
        $it.SubItems.Add($v['Format']) | Out-Null
        $it.SubItems.Add((Fmt-Size $v['Total'])) | Out-Null
        $st = '未配置'
        if ($v['State'] -eq 'On') { $st = '已保护' }
        elseif ($v['State'] -eq 'Off') { $st = '已关闭' }
        elseif ($v['State'] -eq 'Unknown') { $st = '无法读取' }
        $it.SubItems.Add($st) | Out-Null
        $it.Tag = $v['Root']
        if ($v['Format'] -ne 'NTFS') { $it.SubItems.Add('仅支持 NTFS') | Out-Null }
        else { $it.SubItems.Add('') | Out-Null }
        if ($v['State'] -eq 'On') { $it.Checked = $true }
        elseif ($saved -contains $v['Root']) { $it.Checked = $true }
        if ($v['Format'] -ne 'NTFS') { $it.Checked = $false }
        $Script:LV.Items.Add($it) | Out-Null
    }
    Update-Status
}

function Update-Status {
    $drv = '未安装'
    if (Test-Driver) { $drv = '已安装' }
    $c = Read-Config
    $m = '正常'
    if ($c['merge'] -eq '1') { $m = '数据合并中（第 2 步待完成）' }
    $ver = '?'
    try {
        $w = Get-WmiObject Win32_OperatingSystem -ErrorAction Stop
        $ver = $w.Version
    } catch { $ver = [Environment]::OSVersion.Version.ToString() }
    $Script:StatusLabel.Text = ('系统 Windows {0}    驱动：{1}    状态：{2}' -f $ver, $drv, $m)
}

$form = New-Object Windows.Forms.Form
$form.Text = $Script:AppTitle
$form.ClientSize = New-Object Drawing.Size(760, 520)
$form.StartPosition = 'CenterScreen'
$form.MinimumSize = New-Object Drawing.Size(720, 500)

$Script:StatusLabel = New-Object Windows.Forms.Label
$Script:StatusLabel.Location = New-Object Drawing.Point(16, 12)
$Script:StatusLabel.Size = New-Object Drawing.Size(720, 22)
$Script:StatusLabel.Text = ''
$form.Controls.Add($Script:StatusLabel)

$tip = New-Object Windows.Forms.Label
$tip.Location = New-Object Drawing.Point(16, 38)
$tip.Size = New-Object Drawing.Size(720, 20)
$tip.ForeColor = [Drawing.Color]::DimGray
$tip.Text = '勾选要保护的磁盘（仅 NTFS）。开启/关闭保护后需要重启才生效。'
$form.Controls.Add($tip)

$Script:LV = New-Object Windows.Forms.ListView
$Script:LV.Location = New-Object Drawing.Point(16, 64)
$Script:LV.Size = New-Object Drawing.Size(728, 330)
$Script:LV.View = 'Details'
$Script:LV.CheckBoxes = $true
$Script:LV.FullRowSelect = $true
$Script:LV.GridLines = $true
$Script:LV.Anchor = 'Top,Left,Right,Bottom'
$Script:LV.Columns.Add('盘符', 80) | Out-Null
$Script:LV.Columns.Add('卷标', 160) | Out-Null
$Script:LV.Columns.Add('文件系统', 90) | Out-Null
$Script:LV.Columns.Add('容量', 100) | Out-Null
$Script:LV.Columns.Add('当前状态', 110) | Out-Null
$Script:LV.Columns.Add('说明', 160) | Out-Null
$form.Controls.Add($Script:LV)

$btnOn = New-Object Windows.Forms.Button
$btnOn.Text = '开启保护'
$btnOn.Location = New-Object Drawing.Point(16, 410)
$btnOn.Size = New-Object Drawing.Size(110, 32)
$form.Controls.Add($btnOn)

$btnOff = New-Object Windows.Forms.Button
$btnOff.Text = '关闭保护'
$btnOff.Location = New-Object Drawing.Point(134, 410)
$btnOff.Size = New-Object Drawing.Size(110, 32)
$form.Controls.Add($btnOff)

$btnMerge = New-Object Windows.Forms.Button
$btnMerge.Text = '数据合并'
$btnMerge.Location = New-Object Drawing.Point(252, 410)
$btnMerge.Size = New-Object Drawing.Size(110, 32)
$form.Controls.Add($btnMerge)

$btnPwd = New-Object Windows.Forms.Button
$btnPwd.Text = '修改密码'
$btnPwd.Location = New-Object Drawing.Point(370, 410)
$btnPwd.Size = New-Object Drawing.Size(110, 32)
$form.Controls.Add($btnPwd)

$btnDrv = New-Object Windows.Forms.Button
$btnDrv.Text = '安装/修复驱动'
$btnDrv.Location = New-Object Drawing.Point(488, 410)
$btnDrv.Size = New-Object Drawing.Size(120, 32)
$form.Controls.Add($btnDrv)

$btnRef = New-Object Windows.Forms.Button
$btnRef.Text = '刷新'
$btnRef.Location = New-Object Drawing.Point(616, 410)
$btnRef.Size = New-Object Drawing.Size(80, 32)
$form.Controls.Add($btnRef)

$hint = New-Object Windows.Forms.Label
$hint.Location = New-Object Drawing.Point(16, 452)
$hint.Size = New-Object Drawing.Size(720, 50)
$hint.ForeColor = [Drawing.Color]::DimGray
$hint.Text = '数据合并：安装新软件或修改系统后，点【数据合并】→重启→完成改动后点【完成合并】→再重启，当前状态即成为新的还原基线。'
$form.Controls.Add($hint)

$btnOn.Add_Click({
    if (-not (Confirm-Pwd)) { return }
    if (-not (Test-Driver)) {
        [Windows.Forms.MessageBox]::Show('驱动未安装或未生效。请先点【安装/修复驱动】，重启后再开启保护。', '提示', 'OK', 'Warning') | Out-Null
        return
    }
    $sel = @()
    foreach ($it in $Script:LV.Items) {
        if ($it.Checked) {
            $fs = $it.SubItems[2].Text
            if ($fs -eq 'NTFS') { $sel += $it.Tag }
        }
    }
    if ($sel.Count -eq 0) {
        [Windows.Forms.MessageBox]::Show('请至少勾选一个 NTFS 磁盘。', '提示', 'OK', 'Warning') | Out-Null
        return
    }
    $m = '将对以下磁盘开启重启还原：' + ($sel -join '、') + "`r`n`r`n重启后，这些磁盘上的改动会在下次重启时全部消失。`r`n现在保存并重启吗？"
    if (-not (Ask $m '开启保护')) { return }
    foreach ($it in $Script:LV.Items) {
        if ($sel -contains $it.Tag) { Set-VolState $it.Tag $true }
        elseif ((Get-VolState $it.Tag) -ne 'None') { Set-VolState $it.Tag $false }
    }
    $c = Read-Config
    $c['vols'] = ($sel -join ';')
    Write-Config $c
    Reboot-Now '重启还原：正在开启保护'
})

$btnOff.Add_Click({
    if (-not (Confirm-Pwd)) { return }
    $m = '将关闭所有磁盘的重启还原，重启后所有改动都会永久保存。确定吗？'
    if (-not (Ask $m '关闭保护')) { return }
    foreach ($it in $Script:LV.Items) {
        if ((Get-VolState $it.Tag) -ne 'None') { Set-VolState $it.Tag $false }
    }
    $c = Read-Config
    $c['merge'] = '0'
    Write-Config $c
    Reboot-Now '重启还原：正在关闭保护'
})

$btnMerge.Add_Click({
    if (-not (Confirm-Pwd)) { return }
    $c = Read-Config
    if ($c['merge'] -ne '1') {
        $m = "数据合并 第 1 步（共 2 步）：`r`n`r`n现在会临时关闭还原并重启。重启后系统处于未保护状态，请安装新软件或修改系统；完成后打开本工具点【完成合并】，会再重启一次，把当前状态保存为新的还原基线。`r`n`r`n继续？"
        if (-not (Ask $m '数据合并')) { return }
        foreach ($it in $Script:LV.Items) {
            if ((Get-VolState $it.Tag) -ne 'None') { Set-VolState $it.Tag $false }
        }
        $c['merge'] = '1'
        Write-Config $c
        Reboot-Now '重启还原：数据合并第 1 步'
    } else {
        $m = "数据合并 第 2 步（共 2 步）：`r`n`r`n将把当前系统状态保存为新的还原基线，然后重新开启还原并重启。`r`n`r`n继续？"
        if (-not (Ask $m '完成合并')) { return }
        $saved = @()
        if ($c.ContainsKey('vols')) { $saved = $c['vols'].Split(';') }
        foreach ($it in $Script:LV.Items) {
            if ($saved -contains $it.Tag) { Set-VolState $it.Tag $true }
            elseif ((Get-VolState $it.Tag) -ne 'None') { Set-VolState $it.Tag $false }
        }
        $c['merge'] = '0'
        Write-Config $c
        Reboot-Now '重启还原：数据合并完成'
    }
})

$btnPwd.Add_Click({
    if (-not (Confirm-Pwd)) { return }
    $n1 = Show-PwdDialog '设置新密码'
    if ($n1 -eq $null) { return }
    if ($n1.Length -lt 4) {
        [Windows.Forms.MessageBox]::Show('密码至少 4 位。', '提示', 'OK', 'Warning') | Out-Null
        return
    }
    $n2 = Show-PwdDialog '再次输入新密码'
    if ($n2 -eq $null) { return }
    if ($n1 -ne $n2) {
        [Windows.Forms.MessageBox]::Show('两次输入不一致。', '提示', 'OK', 'Warning') | Out-Null
        return
    }
    $c = Read-Config
    $c['pwd'] = Get-Hash $n1
    Write-Config $c
    [Windows.Forms.MessageBox]::Show('密码已修改。', '提示', 'OK', 'Information') | Out-Null
})

$btnDrv.Add_Click({
    $inst = Join-Path $Script:BaseDir '安装驱动.cmd'
    if (-not (Test-Path $inst)) {
        [Windows.Forms.MessageBox]::Show('找不到 安装驱动.cmd，请确认文件和本程序在同一目录。', '提示', 'OK', 'Warning') | Out-Null
        return
    }
    Start-Process -FilePath $inst -Verb RunAs
})

$btnRef.Add_Click({ Refresh-List })

$ni = New-Object Windows.Forms.NotifyIcon
$ni.Icon = [Drawing.SystemIcons]::Application
$ni.Text = $Script:AppTitle
$ni.Visible = $true
$menu = New-Object Windows.Forms.ContextMenu
$miOpen = New-Object Windows.Forms.MenuItem('打开管理界面')
$miOpen.Add_Click({
    $form.Show()
    $form.WindowState = 'Normal'
    $form.Activate()
})
$miExit = New-Object Windows.Forms.MenuItem('退出')
$miExit.Add_Click({
    $Script:ReallyExit = $true
    $ni.Visible = $false
    $form.Close()
})
$menu.MenuItems.Add($miOpen) | Out-Null
$menu.MenuItems.Add($miExit) | Out-Null
$ni.ContextMenu = $menu
$ni.Add_DoubleClick({
    $form.Show()
    $form.WindowState = 'Normal'
    $form.Activate()
})

$form.Add_FormClosing({
    param($s, $e)
    if (-not $Script:ReallyExit) {
        $e.Cancel = $true
        $form.Hide()
    }
})

$form.Add_Shown({
    Ensure-Autostart
    Refresh-List
    $c = Read-Config
    if ($c['merge'] -eq '1') {
        $btnMerge.Text = '完成合并'
        $btnMerge.BackColor = [Drawing.Color]::Gold
        [Windows.Forms.MessageBox]::Show("检测到上次【数据合并】只完成了第 1 步。`r`n`r`n请先安装/配置好软件，然后点【完成合并】再重启一次。", '数据合并', 'OK', 'Information') | Out-Null
    }
    if ($Tray) { $form.Hide() }
})

[Windows.Forms.Application]::Run($form)
