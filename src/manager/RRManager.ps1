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

# 驱动控制码（与 QHIoctl.h 对应）
$Script:IOCTL_QUERY    = 0x80002004
$Script:IOCTL_COMMIT   = 0x80002008
$Script:IOCTL_MAPCOUNT = 0x8000200C

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
[System.Windows.Forms.Application]::EnableVisualStyles()

# 与内核驱动通讯（查询是否在保护 / 触发合并 / 查询改动量）
$Script:CtlReady = $false
try {
    Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class QHCtl {
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern IntPtr CreateFileW(string name, uint access, uint share, IntPtr sec, uint disp, uint flags, IntPtr templ);
    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool DeviceIoControl(IntPtr h, uint code, byte[] inBuf, uint inSize, byte[] outBuf, uint outSize, out uint ret, IntPtr ov);
    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool CloseHandle(IntPtr h);

    private const string PATH = "\\\\.\\QHEngineControlDevice";

    private static IntPtr Open() {
        IntPtr h = CreateFileW(PATH, 0xC0000000, 3, IntPtr.Zero, 3, 0, IntPtr.Zero);
        if (h == new IntPtr(-1)) h = CreateFileW(PATH, 0x80000000, 3, IntPtr.Zero, 3, 0, IntPtr.Zero);
        return h;
    }

    // 返回驱动是否在线：1 保护中 / 0 未保护 / -1 打不开(驱动未加载)
    public static int QueryStatus() {
        IntPtr h = Open();
        if (h == new IntPtr(-1)) return -1;
        try {
            byte[] o = new byte[1]; uint r = 0;
            if (!DeviceIoControl(h, 0x80002004, null, 0, o, 1, out r, IntPtr.Zero)) return -1;
            return o[0];
        } finally { CloseHandle(h); }
    }

    // 重定向扇区总数；-1 表示驱动未加载
    public static long MapCount() {
        IntPtr h = Open();
        if (h == new IntPtr(-1)) return -1;
        try {
            byte[] o = new byte[8]; uint r = 0;
            if (!DeviceIoControl(h, 0x8000200C, null, 0, o, 8, out r, IntPtr.Zero)) return -1;
            return BitConverter.ToInt64(o, 0);
        } finally { CloseHandle(h); }
    }

    // 标记所有保护卷在关机最后阶段提交；返回被标记卷数，-1 表示失败
    public static int FlagCommit() {
        IntPtr h = Open();
        if (h == new IntPtr(-1)) return -1;
        try {
            byte[] o = new byte[4]; uint r = 0;
            if (!DeviceIoControl(h, 0x80002008, null, 0, o, 4, out r, IntPtr.Zero)) return -1;
            return BitConverter.ToInt32(o, 0);
        } finally { CloseHandle(h); }
    }
}
'@
    $Script:CtlReady = $true
} catch { $Script:CtlReady = $false }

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
if (-not $cfg.ContainsKey('vols')) { $cfg['vols'] = 'C:\' }

function Test-Driver {
    $s = Get-Service -Name $Script:ServiceName -ErrorAction SilentlyContinue
    if ($s -eq $null) { return $false }
    return $true
}

function Test-DriverLive {
    if (-not $Script:CtlReady) { return $false }
    return ((QHCtl::QueryStatus) -ge 0)
}

# 0=已关闭 1=保护中 2=保护中(已合并基线) -1=未配置
function Get-VolStateRaw([string]$root) {
    $p = Join-Path $root $Script:StateFile
    if (-not [IO.File]::Exists($p)) { return -1 }
    try {
        $fs = New-Object IO.FileStream($p, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite)
        $b = $fs.ReadByte()
        $fs.Close()
        if ($b -lt 0) { return -1 }
        return $b
    } catch { return -2 }
}

function Get-VolState([string]$root) {
    $b = Get-VolStateRaw $root
    if ($b -eq 1) { return 'On' }
    if ($b -eq 2) { return 'On' }
    if ($b -eq 0) { return 'Off' }
    if ($b -eq -2) { return 'Unknown' }
    return 'None'
}

# 写入保护状态文件首字节（1=开启 0=关闭 2=开启且已合并）
function Set-VolStateValue([string]$root, [int]$value) {
    $p = Join-Path $root $Script:StateFile
    if ([IO.File]::Exists($p)) {
        try { [IO.File]::SetAttributes($p, [IO.FileAttributes]::Normal) } catch { }
    }
    $buf = New-Object 'byte[]' 1048576
    $buf[0] = [byte]$value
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
    if (Test-DriverLive) { $drv = '运行中' }
    $n = 0
    foreach ($v in Get-VolList) { if ($v['State'] -eq 'On') { $n++ } }
    $ver = '?'
    try {
        $w = Get-WmiObject Win32_OperatingSystem -ErrorAction Stop
        $ver = $w.Version
    } catch { $ver = [Environment]::OSVersion.Version.ToString() }
    $Script:StatusLabel.Text = ('系统 Windows {0}    驱动：{1}    保护中：{2} 个磁盘' -f $ver, $drv, $n)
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
$tip.Text = '勾选要还原的磁盘（仅 NTFS），点【应用设置】后重启一次生效。'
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

$btnApply = New-Object Windows.Forms.Button
$btnApply.Text = '应用设置'
$btnApply.Location = New-Object Drawing.Point(16, 410)
$btnApply.Size = New-Object Drawing.Size(110, 32)
$form.Controls.Add($btnApply)

$btnMerge = New-Object Windows.Forms.Button
$btnMerge.Text = '数据合并'
$btnMerge.Location = New-Object Drawing.Point(134, 410)
$btnMerge.Size = New-Object Drawing.Size(110, 32)
$form.Controls.Add($btnMerge)

$btnOffAll = New-Object Windows.Forms.Button
$btnOffAll.Text = '全部关闭'
$btnOffAll.Location = New-Object Drawing.Point(252, 410)
$btnOffAll.Size = New-Object Drawing.Size(110, 32)
$form.Controls.Add($btnOffAll)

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
$hint.Size = New-Object Drawing.Size(720, 56)
$hint.ForeColor = [Drawing.Color]::DimGray
$hint.Text = ('数据合并：在保护状态下装好软件/改好设置后，点【数据合并】→确定，重启一次即把当前状态存为新基线。' + "`r`n" + '（合并放在关机最后阶段完成，重启时会多停留一会儿，请勿断电。）')
$form.Controls.Add($hint)

# 应用设置：勾选=保护，取消勾选=关闭该盘，只重启一次
$btnApply.Add_Click({
    if (-not (Confirm-Pwd)) { return }
    if (-not (Test-Driver)) {
        [Windows.Forms.MessageBox]::Show('驱动未安装。请先点【安装/修复驱动】安装，重启后再回来设置。', '提示', 'OK', 'Warning') | Out-Null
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
        [Windows.Forms.MessageBox]::Show('请至少勾选一个 NTFS 磁盘。若要全部取消保护，请点【全部关闭】。', '提示', 'OK', 'Warning') | Out-Null
        return
    }

    $turnOn = @()
    $turnOff = @()
    foreach ($it in $Script:LV.Items) {
        $root = $it.Tag
        $cur = Get-VolStateRaw $root
        $want = $false
        if ($sel -contains $root) { $want = $true }
        if ($want) {
            if ($cur -ne 1 -and $cur -ne 2) { $turnOn += $root }
        } else {
            if ($cur -eq 1 -or $cur -eq 2) { $turnOff += $root }
        }
    }

    if ($turnOn.Count -eq 0 -and $turnOff.Count -eq 0) {
        [Windows.Forms.MessageBox]::Show('设置没有变化，无需重启。', '提示', 'OK', 'Information') | Out-Null
        return
    }

    $m = '本次设置：' + "`r`n"
    if ($turnOn.Count -gt 0)  { $m += ('  开启还原：' + ($turnOn -join '、') + "`r`n") }
    if ($turnOff.Count -gt 0) { $m += ('  关闭还原：' + ($turnOff -join '、') + "`r`n") }
    $m += "`r`n重启一次后生效。现在保存并重启吗？"
    if (-not (Ask $m '应用设置')) { return }

    foreach ($r in $turnOn)  { Set-VolStateValue $r 1 }
    foreach ($r in $turnOff) { Set-VolStateValue $r 0 }

    $c = Read-Config
    $c['vols'] = ($sel -join ';')
    Write-Config $c
    Reboot-Now '重启还原：正在应用磁盘设置'
})

# 数据合并：一次重启完成（关机最后阶段写回真实磁盘）
$btnMerge.Add_Click({
    if (-not (Confirm-Pwd)) { return }
    if (-not (Test-DriverLive)) {
        [Windows.Forms.MessageBox]::Show('驱动未运行。请先安装驱动并重启，确认界面显示“驱动：运行中”后再使用数据合并。', '提示', 'OK', 'Warning') | Out-Null
        return
    }
    $prot = @()
    foreach ($it in $Script:LV.Items) {
        if ((Get-VolState $it.Tag) -eq 'On') { $prot += $it.Tag }
    }
    if ($prot.Count -eq 0) {
        [Windows.Forms.MessageBox]::Show('当前没有已开启还原的磁盘，无需数据合并。', '提示', 'OK', 'Information') | Out-Null
        return
    }

    $cnt = 0
    try { $cnt = [long](QHCtl::MapCount) } catch { $cnt = -1 }
    if ($cnt -lt 0) {
        [Windows.Forms.MessageBox]::Show('无法与驱动通讯（可能驱动版本过旧或未加载）。请重新安装驱动并重启后再试。', '数据合并', 'OK', 'Warning') | Out-Null
        return
    }
    if ($cnt -eq 0) {
        [Windows.Forms.MessageBox]::Show('本次开机后磁盘没有产生改动，无需合并。', '提示', 'OK', 'Information') | Out-Null
        return
    }
    if ($cnt -gt 1500000) {
        [Windows.Forms.MessageBox]::Show(('本次改动量过大（约 {0} 个扇区），超出安全合并上限。' -f $cnt) + "`r`n`r`n请先用【应用设置】临时关闭还原并把需要的改动保存好，再重新开启。", '数据合并', 'OK', 'Warning') | Out-Null
        return
    }

    $note = ''
    if ($cnt -gt 0) {
        $sec = [int]($cnt / 300)
        if ($sec -lt 10) { $sec = 10 }
        if ($sec -gt 900) { $sec = 900 }
        $note = ('预计重启时会额外停留约 {0} 秒用于写回数据。' -f $sec)
    }

    $m = '数据合并：' + "`r`n`r`n" +
         '将把当前所有改动保存为新的还原基线，涉及磁盘：' + ($prot -join '、') + "`r`n`r`n" +
         $note + "`r`n" +
         '合并期间请勿断电。确定后立即重启，只需重启一次。' + "`r`n`r`n" +
         '继续吗？'
    if (-not (Ask $m '数据合并')) { return }

    $flagged = -1
    try { $flagged = [int](QHCtl::FlagCommit) } catch { $flagged = -1 }
    if ($flagged -le 0) {
        [Windows.Forms.MessageBox]::Show('通知驱动失败（可能驱动版本过旧）。请重新安装新驱动后再试。', '数据合并', 'OK', 'Warning') | Out-Null
        return
    }

    # 状态保持为 1（保护中）；合并由驱动在关机最后阶段完成，无需改动状态文件
    foreach ($r in $prot) { if ((Get-VolStateRaw $r) -eq 2) { Set-VolStateValue $r 1 } }
    Reboot-Now '重启还原：正在合并数据（写回磁盘，请勿断电）'
})

# 全部关闭
$btnOffAll.Add_Click({
    if (-not (Confirm-Pwd)) { return }
    $any = $false
    foreach ($it in $Script:LV.Items) {
        if ((Get-VolState $it.Tag) -eq 'On') { $any = $true }
    }
    if (-not $any) {
        [Windows.Forms.MessageBox]::Show('当前没有已开启还原的磁盘。', '提示', 'OK', 'Information') | Out-Null
        return
    }
    $m = '将关闭所有磁盘的还原，重启一次后生效。关闭后所有改动都会永久保存。确定吗？'
    if (-not (Ask $m '关闭全部')) { return }
    foreach ($it in $Script:LV.Items) {
        if ((Get-VolState $it.Tag) -eq 'On') { Set-VolStateValue $it.Tag 0 }
    }
    Reboot-Now '重启还原：正在关闭所有保护'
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
    if ($Tray) { $form.Hide() }
})

[Windows.Forms.Application]::Run($form)
