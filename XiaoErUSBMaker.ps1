#Requires -Version 5.1
<#
    XiaoEr USB-Maker  -  Power by NEKOFLY
    Makes a bootable Windows installer USB from a Windows 10/11 ISO and adds an
    autounattend.xml that can:
      - create a local user account and skip the Microsoft account sign-in
      - skip the privacy questions
      - remove the Windows 11 TPM / Secure Boot / RAM check
      - let you pick the edition instead of the laptop's built-in key choosing it
      - use your own product key

    Run it with Start-XiaoEr.bat, or build the exe with Build.bat (it asks for administrator rights).
    WARNING: everything on the selected USB drive is erased.
#>

# ---------------------------------------------------------------- admin check
# Anyone can open the app. Making a USB needs administrator rights, so that is checked when Make USB is pressed.
$script:IsAdmin = (New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
function Restart-AsAdmin {
    if ($PSCommandPath) {
        Start-Process powershell.exe -Verb RunAs -ArgumentList "-NoProfile -ExecutionPolicy Bypass -STA -File `"$PSCommandPath`""
    } else {
        Start-Process ([Diagnostics.Process]::GetCurrentProcess().MainModule.FileName) -Verb RunAs
    }
}

Add-Type -AssemblyName System.Windows.Forms, System.Drawing
[System.Windows.Forms.Application]::EnableVisualStyles()

# ---------------------------------------------------------------- unattend.xml
function Get-UnattendPassword([string]$Password) {
    # Same encoding Windows System Image Manager uses (password + "Password", UTF-16, base64)
    [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($Password + 'Password'))
}

function New-UnattendXml {
    param(
        [string]$Arch,
        [string]$UserName,      # empty = don't create a local account
        [string]$Password,
        [bool]$SkipPrivacy,
        [bool]$BypassChecks,
        [string]$ProductKey     # empty = setup asks / "I don't have a product key"
    )
    $c = "processorArchitecture=`"$Arch`" publicKeyToken=`"31bf3856ad364e35`" language=`"neutral`" versionScope=`"nonSxS`" xmlns:wcm=`"http://schemas.microsoft.com/WMIConfig/2002/State`""
    $esc = { param($s) [System.Security.SecurityElement]::Escape($s) }

    # ---- windowsPE pass
    $peRun = ''
    if ($BypassChecks) {
        $i = 1
        $cmds = foreach ($v in 'BypassTPMCheck', 'BypassSecureBootCheck', 'BypassRAMCheck') {
            "        <RunSynchronousCommand wcm:action=`"add`"><Order>$i</Order><Path>reg add HKLM\SYSTEM\Setup\LabConfig /v $v /t REG_DWORD /d 1 /f</Path></RunSynchronousCommand>"
            $i++
        }
        $peRun = "      <RunSynchronous>`r`n" + ($cmds -join "`r`n") + "`r`n      </RunSynchronous>"
    }
    $keyXml = ''
    if ($ProductKey) {
        $keyXml = "        <ProductKey><Key>$(& $esc $ProductKey)</Key><WillShowUI>OnError</WillShowUI></ProductKey>"
    }

    # ---- specialize pass (BypassNRO = allow setup without internet / Microsoft account)
    $specialize = ''
    if ($UserName) {
        $specialize = @"
  <settings pass="specialize">
    <component name="Microsoft-Windows-Deployment" $c>
      <RunSynchronous>
        <RunSynchronousCommand wcm:action="add"><Order>1</Order><Path>reg add HKLM\SOFTWARE\Microsoft\Windows\CurrentVersion\OOBE /v BypassNRO /t REG_DWORD /d 1 /f</Path></RunSynchronousCommand>
      </RunSynchronous>
    </component>
  </settings>
"@
    }

    # ---- oobeSystem pass
    $oobeItems = @('        <HideEULAPage>true</HideEULAPage>')
    if ($UserName)    { $oobeItems += '        <HideOnlineAccountScreens>true</HideOnlineAccountScreens>'
                        $oobeItems += '        <HideOEMRegistrationScreen>true</HideOEMRegistrationScreen>' }
    if ($SkipPrivacy) { $oobeItems += '        <ProtectYourPC>3</ProtectYourPC>' }

    $accounts = ''
    if ($UserName) {
        $n = & $esc $UserName
        if ($Password) { $pwXml = "<Value>$(Get-UnattendPassword $Password)</Value><PlainText>false</PlainText>" }
        else           { $pwXml = "<Value></Value><PlainText>true</PlainText>" }
        $accounts = @"
      <UserAccounts>
        <LocalAccounts>
          <LocalAccount wcm:action="add">
            <Name>$n</Name>
            <DisplayName>$n</DisplayName>
            <Group>Administrators</Group>
            <Password>$pwXml</Password>
          </LocalAccount>
        </LocalAccounts>
      </UserAccounts>
      <FirstLogonCommands>
        <SynchronousCommand wcm:action="add">
          <Order>1</Order>
          <CommandLine>powershell.exe -NoProfile -Command "Set-LocalUser -Name '$n' -PasswordNeverExpires `$true"</CommandLine>
          <Description>Stop the password from expiring</Description>
        </SynchronousCommand>
      </FirstLogonCommands>
"@
    }

    return @"
<?xml version="1.0" encoding="utf-8"?>
<unattend xmlns="urn:schemas-microsoft-com:unattend" xmlns:wcm="http://schemas.microsoft.com/WMIConfig/2002/State">
  <settings pass="windowsPE">
    <component name="Microsoft-Windows-Setup" $c>
$peRun
      <UserData>
        <AcceptEula>true</AcceptEula>
$keyXml
      </UserData>
    </component>
  </settings>
$specialize
  <settings pass="oobeSystem">
    <component name="Microsoft-Windows-Shell-Setup" $c>
      <OOBE>
$($oobeItems -join "`r`n")
      </OOBE>
$accounts
    </component>
  </settings>
</unattend>
"@
}

# ---------------------------------------------------------------- worker (runs as a background job)
$worker = {
    param($DiskNumber, $IsoPath, $Scheme, $UnattendXml, $WriteEiCfg, $RstMode, $RstPath)
    $script:copySpan = if ($RstMode) { 78 } else { 92 }
    $script:mountDir = $null
    $ErrorActionPreference = 'Stop'
    function Log($m) { Write-Output ("[{0:HH:mm:ss}] {1}" -f (Get-Date), $m) }
    function Progress([double]$p) { Write-Output ("PROGRESS:" + [int][Math]::Round([Math]::Max([double]0, [Math]::Min([double]100, $p)))) }
    # runs a program hidden and reports % from how full the USB is getting
    function Run-WithProgress($file, $argList) {
        $p = Start-Process -FilePath $file -ArgumentList $argList -WindowStyle Hidden -PassThru
        $null = $p.Handle   # keeps ExitCode available
        while (-not $p.HasExited) {
            try {
                $v = Get-Volume -DriveLetter $script:usbLetter
                $used = [double]$v.Size - [double]$v.SizeRemaining - [double]$script:baseUsed
                Progress (5 + $script:copySpan * [Math]::Min([double]1, $used / $script:totalBytes))
            } catch {}
            Start-Sleep -Milliseconds 700
        }
        $p.WaitForExit()
        $script:lastExit = $p.ExitCode
    }
    Progress 0
    $mounted = $false
    try {
        # 1. mount ISO
        Log "Mounting ISO..."
        $img = Mount-DiskImage -ImagePath $IsoPath -PassThru
        $mounted = $true
        Start-Sleep -Seconds 2
        $isoLetter = ($img | Get-Volume).DriveLetter
        if (-not $isoLetter) { throw "Could not get a drive letter for the ISO." }
        $src = "$($isoLetter):"
        Progress 2
        if (-not (Test-Path "$src\sources\boot.wim")) { throw "This ISO is not a Windows installer (no sources\boot.wim)." }
        $wim = Get-Item "$src\sources\install.wim" -ErrorAction SilentlyContinue
        $esd = Get-Item "$src\sources\install.esd" -ErrorAction SilentlyContinue
        if (-not $wim -and -not $esd) { throw "No install.wim or install.esd found in the ISO." }

        # 2. wipe and partition USB
        $disk = Get-Disk -Number $DiskNumber
        if ($disk.IsBoot -or $disk.IsSystem) { throw "Refusing to erase the system disk." }
        if ($disk.IsOffline)  { Set-Disk -Number $DiskNumber -IsOffline $false }
        if ($disk.IsReadOnly) { Set-Disk -Number $DiskNumber -IsReadOnly $false }
        Log "Erasing disk $DiskNumber ($($disk.FriendlyName))..."
        # diskpart works on all USB sticks (Clear-Disk leaves some flash drives initialized)
        $dpFile = Join-Path $env:TEMP 'xiaoer_diskpart.txt'
        $dpScript = "select disk $DiskNumber`r`nattributes disk clear readonly noerr`r`nclean`r`nconvert $($Scheme.ToLower()) noerr`r`nrescan`r`n"
        [IO.File]::WriteAllText($dpFile, $dpScript, [Text.Encoding]::ASCII)
        $dpOut = & diskpart.exe /s $dpFile 2>&1 | Out-String
        Remove-Item $dpFile -Force -ErrorAction SilentlyContinue
        if ($LASTEXITCODE -ne 0) { throw "diskpart could not erase the disk:`r`n$($dpOut.Trim())" }
        Start-Sleep -Seconds 3
        Update-HostStorageCache
        $disk = Get-Disk -Number $DiskNumber
        if ($disk.PartitionStyle -eq 'RAW') {
            Initialize-Disk -Number $DiskNumber -PartitionStyle $Scheme
        } elseif ($disk.PartitionStyle -ne $Scheme) {
            Set-Disk -Number $DiskNumber -PartitionStyle $Scheme
        }
        Start-Sleep -Seconds 1
        $disk = Get-Disk -Number $DiskNumber
        Log "Disk is clean ($($disk.PartitionStyle))."
        # Windows can only format FAT32 up to 32 GB; FAT32 is needed for UEFI boot.
        $size = [Math]::Min([int64]$disk.LargestFreeExtent, [int64]32GB)
        if ($disk.LargestFreeExtent -gt 32GB) { Log "Drive is larger than 32 GB - using a 32 GB FAT32 partition." }
        if ($Scheme -eq 'MBR') { $part = New-Partition -DiskNumber $DiskNumber -Size $size -IsActive }
        else                   { $part = New-Partition -DiskNumber $DiskNumber -Size $size }
        Start-Sleep -Seconds 2
        Log "Formatting FAT32..."
        $part | Format-Volume -FileSystem FAT32 -NewFileSystemLabel 'XIAOER' -Confirm:$false -Force | Out-Null
        $part = Get-Partition -DiskNumber $DiskNumber -PartitionNumber $part.PartitionNumber
        if (-not ($part.DriveLetter -match '[A-Z]')) {
            $part | Add-PartitionAccessPath -AssignDriveLetter
            Start-Sleep -Seconds 2
            $part = Get-Partition -DiskNumber $DiskNumber -PartitionNumber $part.PartitionNumber
        }
        $dst = "$($part.DriveLetter):"
        Log "USB is $dst"
        Progress 5
        $script:usbLetter = $part.DriveLetter
        $v0 = Get-Volume -DriveLetter $script:usbLetter
        $script:baseUsed = [double]$v0.Size - [double]$v0.SizeRemaining
        $script:totalBytes = [Math]::Max([double]1, [double](Get-ChildItem "$src\" -Recurse -File -Force | Measure-Object Length -Sum).Sum)

        # 3. copy files (install.wim handled separately because of the 4 GB FAT32 limit)
        Log "Copying Windows files (this takes several minutes)..."
        Run-WithProgress 'robocopy.exe' "`"$src\.`" `"$dst\.`" /E /XF install.wim /A-:R /R:1 /W:1 /NFL /NDL /NJH /NJS /NP"
        if ($script:lastExit -ge 8) { throw "File copy failed (robocopy code $($script:lastExit))." }

        if ($wim) {
            if ($wim.Length -ge 4GB) {
                Log "install.wim is over 4 GB - splitting it with DISM (slow, please wait)..."
                Run-WithProgress 'dism.exe' "/Split-Image /ImageFile:`"$($wim.FullName)`" /SWMFile:`"$dst\sources\install.swm`" /FileSize:3800"
                if ($script:lastExit -ne 0) { throw "DISM split failed (code $($script:lastExit))." }
            } else {
                Log "Copying install.wim..."
                Run-WithProgress 'robocopy.exe' "`"$src\sources`" `"$dst\sources`" install.wim /A-:R /R:1 /W:1 /NFL /NDL /NJH /NJS /NP"
                if ($script:lastExit -ge 8) { throw "install.wim copy failed (robocopy code $($script:lastExit))." }
            }
        }

        # 4. Intel RST / VMD storage driver -> added to Windows Setup (boot.wim) so it can see the disk
        if ($RstMode) {
            Log "Getting the Intel RST / VMD storage driver..."
            $drv = Join-Path $env:TEMP 'xiaoer_rst'
            if (Test-Path $drv) { Remove-Item $drv -Recurse -Force }
            New-Item -ItemType Directory -Path $drv -Force | Out-Null
            switch ($RstMode) {
                'pc' {
                    $found = @(Get-WindowsDriver -Online -ErrorAction Stop |
                               Where-Object { $_.OriginalFileName -match '\\(iaStor[^\\]*|iaVROC[^\\]*)\.inf$' })
                    if ($found.Count -eq 0) { throw "This PC has no Intel RST / VMD driver installed. Choose 'From SetupRST.exe' instead." }
                    foreach ($d in $found) {
                        $folder = Split-Path $d.OriginalFileName
                        Copy-Item $folder (Join-Path $drv (Split-Path $folder -Leaf)) -Recurse -Force
                    }
                }
                'exe' {
                    Log "Unpacking SetupRST.exe..."
                    $p = Start-Process -FilePath $RstPath -ArgumentList "-extractdrivers `"$drv\extracted`"" -PassThru
                    if (-not $p.WaitForExit(300000)) { try { $p.Kill() } catch {}; throw "SetupRST.exe did not finish unpacking the driver." }
                }
                'folder' { Copy-Item (Join-Path $RstPath '*') $drv -Recurse -Force }
            }
            $infs = @(Get-ChildItem $drv -Recurse -Filter *.inf)
            if ($infs.Count -eq 0) { throw "No driver (.inf) files were found for Intel RST / VMD." }
            Log ("Found driver: " + (($infs | ForEach-Object { $_.Name } | Select-Object -Unique) -join ', '))
            Progress 84

            # a copy on the USB too, for Setup's manual "Load driver" button
            New-Item -ItemType Directory -Path "$dst\Drivers" -Force | Out-Null
            Copy-Item $drv "$dst\Drivers\IntelRST" -Recurse -Force

            $bootTmp = Join-Path $env:TEMP 'xiaoer_boot.wim'
            $mnt = Join-Path $env:TEMP 'xiaoer_mount'
            Copy-Item "$src\sources\boot.wim" $bootTmp -Force
            Set-ItemProperty $bootTmp -Name IsReadOnly -Value $false
            if (Test-Path $mnt) { Remove-Item $mnt -Recurse -Force -ErrorAction SilentlyContinue }
            New-Item -ItemType Directory -Path $mnt -Force | Out-Null
            $images = @(Get-WindowsImage -ImagePath $bootTmp)
            $n = 0
            foreach ($img in $images) {
                $n++
                Log "Adding driver to Windows Setup ($n of $($images.Count)) - takes a few minutes..."
                Mount-WindowsImage -ImagePath $bootTmp -Index $img.ImageIndex -Path $mnt | Out-Null
                $script:mountDir = $mnt
                try { Add-WindowsDriver -Path $mnt -Driver $drv -Recurse -ErrorAction Stop | Out-Null }
                catch { Log "WARNING: some driver files did not fit this Windows version ($($_.Exception.Message))" }
                Dismount-WindowsImage -Path $mnt -Save | Out-Null
                $script:mountDir = $null
                Progress (84 + 12 * $n / $images.Count)
            }
            Copy-Item $bootTmp "$dst\sources\boot.wim" -Force
            Remove-Item $bootTmp -Force -ErrorAction SilentlyContinue
            Log "Intel RST / VMD driver added - Setup will see the disk."
        }

        Progress 97
        # 5. answer file + edition picker
        if ($UnattendXml) {
            Log "Writing autounattend.xml..."
            [IO.File]::WriteAllText("$dst\autounattend.xml", $UnattendXml, (New-Object Text.UTF8Encoding($false)))
        }
        if ($WriteEiCfg) {
            Log "Writing sources\ei.cfg (edition picker)..."
            [IO.File]::WriteAllText("$dst\sources\ei.cfg", "[EditionID]`r`n`r`n[Channel]`r`nRetail`r`n`r`n[VL]`r`n0`r`n")
        }

        # 6. legacy BIOS boot code for MBR
        if ($Scheme -eq 'MBR' -and (Test-Path "$src\boot\bootsect.exe")) {
            Log "Writing BIOS boot code..."
            & "$src\boot\bootsect.exe" /nt60 $dst /force /mbr | Out-Null
        }

        Progress 100
        Log "DONE - the USB is ready. Boot from it to install Windows."
    }
    catch {
        Write-Output "ERROR: $($_.Exception.Message)"
    }
    finally {
        if ($script:mountDir) { try { Dismount-WindowsImage -Path $script:mountDir -Discard | Out-Null } catch {} }
        if ($mounted) { Dismount-DiskImage -ImagePath $IsoPath | Out-Null }
    }
}

# ---------------------------------------------------------------- theme
# Professional macOS-style interface: every control is custom drawn so it looks the same in light and dark mode.
$AppName = 'XiaoEr USB-Maker'
function RGB($r, $g, $b) { [Drawing.Color]::FromArgb($r, $g, $b) }
function ARGB($a, $r, $g, $b) { [Drawing.Color]::FromArgb($a, $r, $g, $b) }

# modern text rendering (smoother than the old GDI text)
try { [Windows.Forms.Application]::SetCompatibleTextRenderingDefault($false) } catch {}

Add-Type -ReferencedAssemblies 'System.Windows.Forms', 'System.Drawing' -TypeDefinition @"
using System;
using System.Collections.Generic;
using System.Drawing;
using System.Drawing.Drawing2D;
using System.Runtime.InteropServices;
using System.Windows.Forms;

// colours used by the drop-down menus (set from PowerShell when the mode changes)
public static class MenuPalette
{
    public static Color Back = Color.White;
    public static Color Sel = Color.FromArgb(0, 122, 255);
    public static Color Text = Color.Black;
    public static Color Border = Color.Gray;
}

public class MacColorTable : ProfessionalColorTable
{
    public override Color ToolStripDropDownBackground { get { return MenuPalette.Back; } }
    public override Color MenuBorder { get { return MenuPalette.Border; } }
    public override Color MenuItemBorder { get { return MenuPalette.Sel; } }
    public override Color MenuItemSelected { get { return MenuPalette.Sel; } }
    public override Color MenuItemSelectedGradientBegin { get { return MenuPalette.Sel; } }
    public override Color MenuItemSelectedGradientEnd { get { return MenuPalette.Sel; } }
    public override Color ImageMarginGradientBegin { get { return MenuPalette.Back; } }
    public override Color ImageMarginGradientMiddle { get { return MenuPalette.Back; } }
    public override Color ImageMarginGradientEnd { get { return MenuPalette.Back; } }
}

public static class Ui
{
    [DllImport("dwmapi.dll")]
    private static extern int DwmSetWindowAttribute(IntPtr hwnd, int attr, ref int value, int size);

    // dark title bar in dark mode (Windows 10 20H1 and newer)
    public static void DarkTitleBar(IntPtr hwnd, bool dark)
    {
        int v = dark ? 1 : 0;
        DwmSetWindowAttribute(hwnd, 20, ref v, 4);
    }

    public static GraphicsPath Rounded(RectangleF r, float radius)
    {
        float rad = Math.Min(radius, Math.Min(r.Width, r.Height) / 2f);
        float d = rad * 2f;
        GraphicsPath p = new GraphicsPath();
        p.AddArc(r.X, r.Y, d, d, 180, 90);
        p.AddArc(r.Right - d, r.Y, d, d, 270, 90);
        p.AddArc(r.Right - d, r.Bottom - d, d, d, 0, 90);
        p.AddArc(r.X, r.Bottom - d, d, d, 90, 90);
        p.CloseFigure();
        return p;
    }

    public static Color Mix(Color a, Color b, float t)
    {
        t = Math.Max(0f, Math.Min(1f, t));
        return Color.FromArgb(a.A,
            (int)(a.R + (b.R - a.R) * t),
            (int)(a.G + (b.G - a.G) * t),
            (int)(a.B + (b.B - a.B) * t));
    }

    public static void FillRect(Graphics g, Rectangle r, Color c)
    {
        using (SolidBrush b = new SolidBrush(c)) g.FillRectangle(b, r);
    }

    // grouped card: solid fill with a hairline border
    public static void Card(Graphics g, Rectangle rect, float radius, Color fill, Color border)
    {
        g.SmoothingMode = SmoothingMode.AntiAlias;
        RectangleF r = new RectangleF(rect.X + 0.5f, rect.Y + 0.5f, rect.Width - 1f, rect.Height - 1f);
        using (GraphicsPath path = Rounded(r, radius))
        using (SolidBrush b = new SolidBrush(fill))
        using (Pen pen = new Pen(border, 1f))
        {
            g.FillPath(b, path);
            g.DrawPath(pen, path);
        }
    }

    // liquid glass: translucent tint, a soft highlight across the top, and a light edge
    public static void Glass(Graphics g, Rectangle rect, float radius, Color tint, Color edge)
    {
        g.SmoothingMode = SmoothingMode.AntiAlias;
        RectangleF r = new RectangleF(rect.X + 0.5f, rect.Y + 0.5f, rect.Width - 1f, rect.Height - 1f);
        using (GraphicsPath path = Rounded(r, radius))
        using (SolidBrush b = new SolidBrush(tint))
        {
            g.FillPath(b, path);
            RectangleF hl = new RectangleF(r.X, r.Y, r.Width, Math.Max(2f, r.Height * 0.55f));
            // fill only the highlight rectangle, clipped to the panel, so the gradient never repeats below it
            using (LinearGradientBrush lb = new LinearGradientBrush(hl, Color.FromArgb(90, 255, 255, 255), Color.FromArgb(0, 255, 255, 255), 90f))
            {
                GraphicsState st = g.Save();
                g.SetClip(path);
                g.FillRectangle(lb, hl);
                g.Restore(st);
            }
            using (Pen pen = new Pen(edge, 1f)) g.DrawPath(pen, path);
        }
    }

    // pill-shaped bar (progress track and fill)
    public static void Bar(Graphics g, RectangleF r, Color color)
    {
        if (r.Width < 1f || r.Height < 1f) return;
        g.SmoothingMode = SmoothingMode.AntiAlias;
        using (GraphicsPath path = Rounded(r, r.Height / 2f))
        using (SolidBrush b = new SolidBrush(color))
            g.FillPath(b, path);
    }

    // line icons drawn as vector shapes on a 16-unit grid, so they stay sharp at any size
    public static void Icon(Graphics g, string name, RectangleF box, Color color)
    {
        g.SmoothingMode = SmoothingMode.AntiAlias;
        float s = Math.Min(box.Width, box.Height) / 16f;
        float ox = box.X + (box.Width - 16f * s) / 2f;
        float oy = box.Y + (box.Height - 16f * s) / 2f;
        Func<float, float, PointF> P = delegate(float u, float v) { return new PointF(ox + u * s, oy + v * s); };

        using (Pen p = new Pen(color, 1.5f * s))
        {
            p.StartCap = LineCap.Round;
            p.EndCap = LineCap.Round;
            p.LineJoin = LineJoin.Round;
            switch (name)
            {
                case "refresh":
                {
                    g.DrawArc(p, new RectangleF(ox + 2.5f * s, oy + 2.5f * s, 11f * s, 11f * s), -70, 300);
                    double a = 230 * Math.PI / 180.0;
                    PointF tip = P(8f + 5.5f * (float)Math.Cos(a), 8f + 5.5f * (float)Math.Sin(a));
                    ArrowHead(g, p, tip, -Math.Sin(a), Math.Cos(a), 3.2f * s);
                    break;
                }
                case "folder":
                    g.DrawLines(p, new PointF[] { P(1.5f, 13f), P(1.5f, 3.5f), P(6f, 3.5f), P(7.5f, 5f), P(14.5f, 5f), P(14.5f, 13f), P(1.5f, 13f) });
                    break;
                case "usb":
                {
                    PointF o = P(2f, 4.5f);
                    using (GraphicsPath gp = Rounded(new RectangleF(o.X, o.Y, 12f * s, 7f * s), 2f * s))
                        g.DrawPath(p, gp);
                    g.DrawLine(p, P(4.5f, 8f), P(8.5f, 8f));
                    PointF led = P(11.2f, 8f);
                    using (SolidBrush b = new SolidBrush(color))
                        g.FillEllipse(b, led.X - 1.1f * s, led.Y - 1.1f * s, 2.2f * s, 2.2f * s);
                    break;
                }
                case "sun":
                {
                    PointF c = P(8f, 8f);
                    g.DrawEllipse(p, c.X - 2.8f * s, c.Y - 2.8f * s, 5.6f * s, 5.6f * s);
                    for (int i = 0; i < 8; i++)
                    {
                        double t = i * Math.PI / 4.0;
                        float cs = (float)Math.Cos(t), sn = (float)Math.Sin(t);
                        g.DrawLine(p, new PointF(c.X + cs * 4.7f * s, c.Y + sn * 4.7f * s),
                                      new PointF(c.X + cs * 6.6f * s, c.Y + sn * 6.6f * s));
                    }
                    break;
                }
                case "moon":
                {
                    PointF c1 = P(7.6f, 8.2f), c2 = P(10.8f, 6f);
                    using (GraphicsPath outer = new GraphicsPath())
                    {
                        outer.AddEllipse(c1.X - 5.4f * s, c1.Y - 5.4f * s, 10.8f * s, 10.8f * s);
                        using (Region rg = new Region(outer))
                        using (GraphicsPath cut = new GraphicsPath())
                        using (SolidBrush b = new SolidBrush(color))
                        {
                            cut.AddEllipse(c2.X - 4.5f * s, c2.Y - 4.5f * s, 9f * s, 9f * s);
                            rg.Exclude(cut);
                            g.FillRegion(b, rg);
                        }
                    }
                    break;
                }
                case "chevron":
                    g.DrawLines(p, new PointF[] { P(4.5f, 6.5f), P(8f, 10f), P(11.5f, 6.5f) });
                    break;
            }
        }
    }

    private static void ArrowHead(Graphics g, Pen p, PointF tip, double dx, double dy, float size)
    {
        double bx = -dx, by = -dy;   // back along the path
        double nx = -by, ny = bx;    // sideways
        PointF a = new PointF(tip.X + (float)((bx + nx) * size), tip.Y + (float)((by + ny) * size));
        PointF b = new PointF(tip.X + (float)((bx - nx) * size), tip.Y + (float)((by - ny) * size));
        g.DrawLines(p, new PointF[] { a, tip, b });
    }
}

// Button: solid system-blue default button, or a bordered secondary button, with an icon.
public class MacButton : Button
{
    public bool Primary;
    public string Icon = "";
    public Color Accent = Color.DodgerBlue;
    public Color Fill = Color.White;
    public Color TextColor = Color.Black;
    public Color Border = Color.Gray;
    public Color Backdrop = Color.Gray;
    public float Radius = 7f;

    private float hover;
    private bool hoverTarget;
    private bool pressed;
    private Timer timer;

    public MacButton()
    {
        SetStyle(ControlStyles.UserPaint | ControlStyles.AllPaintingInWmPaint |
                 ControlStyles.OptimizedDoubleBuffer | ControlStyles.SupportsTransparentBackColor | ResizeRedrawStyle(), true);
        BackColor = Color.Transparent;
        FlatStyle = FlatStyle.Flat;
        FlatAppearance.BorderSize = 0;
        Cursor = Cursors.Hand;
        timer = new Timer();
        timer.Interval = 15;
        timer.Tick += new EventHandler(Animate);
    }

    private static ControlStyles ResizeRedrawStyle() { return ControlStyles.ResizeRedraw; }

    private void Animate(object sender, EventArgs e)
    {
        float target = hoverTarget ? 1f : 0f;
        hover += (target - hover) * 0.25f;
        if (Math.Abs(target - hover) < 0.02f) { hover = target; timer.Stop(); }
        Invalidate();
    }

    protected override void OnMouseEnter(EventArgs e) { hoverTarget = true; timer.Start(); base.OnMouseEnter(e); }
    protected override void OnMouseLeave(EventArgs e) { hoverTarget = false; pressed = false; timer.Start(); base.OnMouseLeave(e); }
    protected override void OnMouseDown(MouseEventArgs e) { if (e.Button == MouseButtons.Left) { pressed = true; Invalidate(); } base.OnMouseDown(e); }
    protected override void OnMouseUp(MouseEventArgs e) { pressed = false; Invalidate(); base.OnMouseUp(e); }
    protected override void OnEnabledChanged(EventArgs e) { Invalidate(); base.OnEnabledChanged(e); }
    protected override void OnTextChanged(EventArgs e) { Invalidate(); base.OnTextChanged(e); }
    protected override void OnGotFocus(EventArgs e) { Invalidate(); base.OnGotFocus(e); }
    protected override void OnLostFocus(EventArgs e) { Invalidate(); base.OnLostFocus(e); }

    // everything is painted in OnPaint, including the background behind the rounded corners
    protected override void OnPaintBackground(PaintEventArgs e) { base.OnPaintBackground(e); }

    protected override void OnPaint(PaintEventArgs e)
    {
        Graphics g = e.Graphics;
        g.SmoothingMode = SmoothingMode.AntiAlias;
        g.TextRenderingHint = System.Drawing.Text.TextRenderingHint.AntiAliasGridFit;

        RectangleF r = new RectangleF(0.5f, 0.5f, Width - 1f, Height - 1f);
        float h = hover;
        Color face, edge, textC;
        if (Primary)
        {
            face = pressed ? Ui.Mix(Accent, Color.Black, 0.14f) : Ui.Mix(Accent, Color.White, 0.08f * h);
            edge = Ui.Mix(Accent, Color.Black, 0.16f);
            textC = Color.White;
        }
        else
        {
            face = pressed ? Ui.Mix(Fill, TextColor, 0.14f) : Ui.Mix(Fill, TextColor, 0.05f * h);
            edge = Border;
            textC = TextColor;
        }
        if (!Enabled)
        {
            face = Ui.Mix(face, Backdrop, 0.55f);
            edge = Ui.Mix(edge, Backdrop, 0.55f);
            textC = Ui.Mix(textC, Backdrop, 0.45f);
        }

        using (GraphicsPath path = Ui.Rounded(r, Radius))
        {
            using (SolidBrush fb = new SolidBrush(face)) g.FillPath(fb, path);
            using (Pen pen = new Pen(edge, 1f)) g.DrawPath(pen, path);
        }
        if (Focused && Enabled)
        {
            RectangleF ring = new RectangleF(-1.5f, -1.5f, Width + 2.5f, Height + 2.5f);
            using (GraphicsPath rp = Ui.Rounded(ring, Radius + 2f))
            using (Pen fp = new Pen(Color.FromArgb(150, Accent), 2f))
                g.DrawPath(fp, rp);
        }

        // icon and text, centred as one group
        float iconSize = Icon.Length > 0 ? 15f : 0f;
        SizeF ts = g.MeasureString(Text, Font);
        float gap = (iconSize > 0 && Text.Length > 0) ? 7f : 0f;
        float x = (Width - (iconSize + gap + ts.Width)) / 2f;
        using (SolidBrush tb = new SolidBrush(textC))
        {
            if (iconSize > 0)
            {
                Ui.Icon(g, Icon, new RectangleF(x, (Height - iconSize) / 2f, iconSize, iconSize), textC);
                x += iconSize + gap;
            }
            g.DrawString(Text, Font, tb, x, (Height - ts.Height) / 2f);
        }
    }

    protected override void Dispose(bool disposing)
    {
        if (disposing && timer != null) timer.Dispose();
        base.Dispose(disposing);
    }
}

// Text field: rounded field with a hairline border and an accent ring while typing.
public class MacField : Control
{
    private TextBox inner = new TextBox();
    private bool focused;
    public Color Fill = Color.White;
    public Color Border = Color.Gray;
    public Color Accent = Color.DodgerBlue;
    public Color Backdrop = Color.Gray;

    public MacField()
    {
        SetStyle(ControlStyles.UserPaint | ControlStyles.AllPaintingInWmPaint |
                 ControlStyles.OptimizedDoubleBuffer | ControlStyles.SupportsTransparentBackColor | ControlStyles.ResizeRedraw, true);
        TabStop = false;
        inner.BorderStyle = BorderStyle.None;
        inner.Enter += delegate { focused = true; Invalidate(); };
        inner.Leave += delegate { focused = false; Invalidate(); };
        Controls.Add(inner);
    }

    public override string Text { get { return inner.Text; } set { inner.Text = value; } }
    public int MaxLength { get { return inner.MaxLength; } set { inner.MaxLength = value; } }
    public CharacterCasing CharacterCasing { get { return inner.CharacterCasing; } set { inner.CharacterCasing = value; } }
    public bool UseSystemPasswordChar { get { return inner.UseSystemPasswordChar; } set { inner.UseSystemPasswordChar = value; } }
    public bool ReadOnly { get { return inner.ReadOnly; } set { inner.ReadOnly = value; } }

    public void Apply(Color fill, Color border, Color text, Color accent, Color backdrop)
    {
        Fill = fill; Border = border; Accent = accent; Backdrop = backdrop; BackColor = Color.Transparent;
        inner.BackColor = fill;
        inner.ForeColor = text;
        Invalidate();
    }

    protected override void OnFontChanged(EventArgs e) { base.OnFontChanged(e); inner.Font = Font; PerformLayout(); }
    protected override void OnEnabledChanged(EventArgs e) { inner.Enabled = Enabled; Invalidate(); base.OnEnabledChanged(e); }
    protected override void OnResize(EventArgs e) { base.OnResize(e); PerformLayout(); }
    protected override void OnLayout(LayoutEventArgs e)
    {
        base.OnLayout(e);
        inner.SetBounds(10, (Height - inner.Height) / 2, Math.Max(10, Width - 20), inner.Height);
    }

    protected override void OnPaintBackground(PaintEventArgs e) { base.OnPaintBackground(e); }

    protected override void OnPaint(PaintEventArgs e)
    {
        Graphics g = e.Graphics;
        g.SmoothingMode = SmoothingMode.AntiAlias;
        RectangleF r = new RectangleF(0.5f, 0.5f, Width - 1f, Height - 1f);
        using (GraphicsPath path = Ui.Rounded(r, 6f))
        {
            using (SolidBrush b = new SolidBrush(Enabled ? Fill : Ui.Mix(Fill, Backdrop, 0.5f))) g.FillPath(b, path);
            using (Pen p = new Pen(focused ? Accent : Border, focused ? 1.5f : 1f)) g.DrawPath(p, path);
        }
    }
}

// Drop-down: rounded field with a chevron; opens a themed list of items.
public class MacCombo : Control
{
    public List<string> Items = new List<string>();
    private int selected = -1;
    private bool focused;
    private ContextMenuStrip menu;
    public event EventHandler SelectedIndexChanged;
    public Color Fill = Color.White;
    public Color Border = Color.Gray;
    public Color TextColor = Color.Black;
    public Color Accent = Color.DodgerBlue;
    public Color Backdrop = Color.Gray;

    public MacCombo()
    {
        SetStyle(ControlStyles.UserPaint | ControlStyles.AllPaintingInWmPaint |
                 ControlStyles.OptimizedDoubleBuffer | ControlStyles.SupportsTransparentBackColor | ControlStyles.ResizeRedraw | ControlStyles.Selectable, true);
        TabStop = true;
        Cursor = Cursors.Hand;
        menu = new ContextMenuStrip();
        menu.ShowImageMargin = false;
        menu.Renderer = new ToolStripProfessionalRenderer(new MacColorTable());
    }

    public void AddItems(object[] values)
    {
        foreach (object v in values) Items.Add(Convert.ToString(v));
    }

    public int SelectedIndex
    {
        get { return (selected >= 0 && selected < Items.Count) ? selected : -1; }
        set
        {
            int v = (value >= 0 && value < Items.Count) ? value : -1;
            if (v == SelectedIndex) return;
            selected = v;
            Invalidate();
            EventHandler h = SelectedIndexChanged;
            if (h != null) h(this, EventArgs.Empty);
        }
    }

    public void Apply(Color fill, Color border, Color text, Color accent, Color backdrop)
    {
        Fill = fill; Border = border; TextColor = text; Accent = accent; Backdrop = backdrop; BackColor = Color.Transparent;
        Invalidate();
    }

    protected override void OnEnter(EventArgs e) { focused = true; Invalidate(); base.OnEnter(e); }
    protected override void OnLeave(EventArgs e) { focused = false; Invalidate(); base.OnLeave(e); }
    protected override void OnEnabledChanged(EventArgs e) { Invalidate(); base.OnEnabledChanged(e); }
    protected override void OnMouseDown(MouseEventArgs e)
    {
        if (e.Button == MouseButtons.Left && Enabled) { Focus(); Open(); }
        base.OnMouseDown(e);
    }
    protected override void OnKeyDown(KeyEventArgs e)
    {
        if (e.KeyCode == Keys.Down || e.KeyCode == Keys.Space || e.KeyCode == Keys.Enter || e.KeyCode == Keys.F4)
        {
            Open();
            e.Handled = true;
        }
        base.OnKeyDown(e);
    }

    private void Open()
    {
        if (Items.Count == 0) return;
        menu.Items.Clear();
        menu.Font = Font;
        menu.MinimumSize = new Size(Width, 0);
        for (int i = 0; i < Items.Count; i++)
        {
            ToolStripMenuItem mi = new ToolStripMenuItem(Items[i]);
            mi.Tag = i;
            mi.ForeColor = MenuPalette.Text;
            mi.BackColor = MenuPalette.Back;
            mi.Click += new EventHandler(ItemClicked);
            menu.Items.Add(mi);
        }
        menu.Show(this, new Point(0, Height + 2));
    }

    private void ItemClicked(object sender, EventArgs e)
    {
        ToolStripMenuItem mi = (ToolStripMenuItem)sender;
        SelectedIndex = (int)mi.Tag;
    }

    protected override void OnPaintBackground(PaintEventArgs e) { base.OnPaintBackground(e); }

    protected override void OnPaint(PaintEventArgs e)
    {
        Graphics g = e.Graphics;
        g.SmoothingMode = SmoothingMode.AntiAlias;
        g.TextRenderingHint = System.Drawing.Text.TextRenderingHint.AntiAliasGridFit;
        RectangleF r = new RectangleF(0.5f, 0.5f, Width - 1f, Height - 1f);
        using (GraphicsPath path = Ui.Rounded(r, 6f))
        {
            using (SolidBrush b = new SolidBrush(Enabled ? Fill : Ui.Mix(Fill, Backdrop, 0.5f))) g.FillPath(b, path);
            using (Pen p = new Pen(focused ? Accent : Border, focused ? 1.5f : 1f)) g.DrawPath(p, path);
        }
        Color tc = Enabled ? TextColor : Ui.Mix(TextColor, Fill, 0.5f);
        int i = SelectedIndex;
        string text = i >= 0 ? Items[i] : "";
        using (SolidBrush tb = new SolidBrush(tc))
        using (StringFormat sf = new StringFormat())
        {
            sf.LineAlignment = StringAlignment.Center;
            sf.Trimming = StringTrimming.EllipsisCharacter;
            sf.FormatFlags = StringFormatFlags.NoWrap;
            g.DrawString(text, Font, tb, new RectangleF(10, 0, Width - 36, Height), sf);
        }
        Ui.Icon(g, "chevron", new RectangleF(Width - 23, (Height - 16) / 2f, 16, 16), tc);
    }

    protected override void Dispose(bool disposing)
    {
        if (disposing && menu != null) menu.Dispose();
        base.Dispose(disposing);
    }
}

// Checkbox: rounded box with a check mark and label.
public class MacCheck : Control
{
    private bool isChecked;
    private bool focused;
    public event EventHandler CheckedChanged;
    public Color Accent = Color.DodgerBlue;
    public Color Border = Color.Gray;
    public Color Fill = Color.White;
    public Color TextColor = Color.Black;
    public Color Backdrop = Color.Gray;

    public MacCheck()
    {
        SetStyle(ControlStyles.UserPaint | ControlStyles.AllPaintingInWmPaint |
                 ControlStyles.OptimizedDoubleBuffer | ControlStyles.SupportsTransparentBackColor | ControlStyles.ResizeRedraw | ControlStyles.Selectable, true);
        TabStop = true;
        Cursor = Cursors.Hand;
    }

    public bool Checked
    {
        get { return isChecked; }
        set
        {
            if (isChecked == value) return;
            isChecked = value;
            Invalidate();
            EventHandler h = CheckedChanged;
            if (h != null) h(this, EventArgs.Empty);
        }
    }

    public void Apply(Color accent, Color border, Color fill, Color text, Color backdrop)
    {
        Accent = accent; Border = border; Fill = fill; TextColor = text; Backdrop = backdrop; BackColor = Color.Transparent;
        Invalidate();
    }

    protected override void OnMouseDown(MouseEventArgs e)
    {
        if (e.Button == MouseButtons.Left && Enabled) { Focus(); Checked = !Checked; }
        base.OnMouseDown(e);
    }
    protected override void OnKeyDown(KeyEventArgs e)
    {
        if (e.KeyCode == Keys.Space && Enabled) { Checked = !Checked; e.Handled = true; }
        base.OnKeyDown(e);
    }
    protected override void OnEnter(EventArgs e) { focused = true; Invalidate(); base.OnEnter(e); }
    protected override void OnLeave(EventArgs e) { focused = false; Invalidate(); base.OnLeave(e); }
    protected override void OnTextChanged(EventArgs e) { Invalidate(); base.OnTextChanged(e); }
    protected override void OnEnabledChanged(EventArgs e) { Invalidate(); base.OnEnabledChanged(e); }

    protected override void OnPaintBackground(PaintEventArgs e) { base.OnPaintBackground(e); }

    protected override void OnPaint(PaintEventArgs e)
    {
        Graphics g = e.Graphics;
        g.SmoothingMode = SmoothingMode.AntiAlias;
        g.TextRenderingHint = System.Drawing.Text.TextRenderingHint.AntiAliasGridFit;

        const float box = 18f;
        float by = (Height - box) / 2f;
        RectangleF br = new RectangleF(0.5f, by + 0.5f, box - 1f, box - 1f);
        Color edge = isChecked ? Accent : (focused ? Accent : Border);
        using (GraphicsPath path = Ui.Rounded(br, 5f))
        {
            using (SolidBrush b = new SolidBrush(isChecked ? Accent : Fill)) g.FillPath(b, path);
            using (Pen p = new Pen(edge, focused && !isChecked ? 1.5f : 1f)) g.DrawPath(p, path);
        }
        if (isChecked)
        {
            using (Pen cp = new Pen(Color.White, 2f))
            {
                cp.StartCap = LineCap.Round;
                cp.EndCap = LineCap.Round;
                cp.LineJoin = LineJoin.Round;
                g.DrawLines(cp, new PointF[] { new PointF(4.6f, by + 9.2f), new PointF(7.8f, by + 12.4f), new PointF(13.6f, by + 5.8f) });
            }
        }
        Color tc = Enabled ? TextColor : Ui.Mix(TextColor, Backdrop, 0.45f);
        using (SolidBrush tb = new SolidBrush(tc))
        using (StringFormat sf = new StringFormat())
        {
            sf.LineAlignment = StringAlignment.Center;
            sf.FormatFlags = StringFormatFlags.NoWrap;
            g.DrawString(Text, Font, tb, new RectangleF(box + 8f, 0, Width - box - 8f, Height), sf);
        }
    }
}
"@

$Dark = @{
    Bg = RGB 24 19 16;        Input = RGB 46 38 34;     LogBg = RGB 22 18 16;     Border = RGB 80 69 62
    Text = RGB 245 239 230;   Dim = RGB 184 172 160
    Accent = RGB 200 70 50;   Warn = RGB 255 176 64
    CardFill = RGB 40 33 30;  EdgeTop = RGB 60 50 45
    Glass = RGB 60 51 47;     Track = RGB 66 56 51;  Veil = ARGB 0 0 0 0;  Gate = RGB 224 87 63
    MainTint = RGB 40 33 30;  MainEdge = RGB 80 69 62
    GlassTint = RGB 40 33 30; GlassEdge = RGB 80 69 62
}
$Light = @{
    Bg = RGB 240 236 230;     Input = RGB 255 255 255;  LogBg = RGB 250 247 243;  Border = RGB 205 194 182
    Text = RGB 29 24 19;      Dim = RGB 104 92 82
    Accent = RGB 192 54 44;   Warn = RGB 183 85 0
    CardFill = RGB 251 248 244; EdgeTop = RGB 240 236 230
    Glass = RGB 255 255 255;  Track = RGB 228 220 210; Veil = ARGB 0 0 0 0;  Gate = RGB 192 54 44
    MainTint = RGB 251 248 244; MainEdge = RGB 214 204 192
    GlassTint = RGB 251 248 244; GlassEdge = RGB 214 204 192
}


# remember the last mode the user picked
$RegPath = 'HKCU:\Software\NEKOFLY\XiaoEr USB-Maker'
$script:Mode = 'Dark'
try { $m = (Get-ItemProperty -Path $RegPath -Name Mode -ErrorAction Stop).Mode; if ($m -eq 'Light') { $script:Mode = 'Light' } } catch {}
$script:T = if ($script:Mode -eq 'Light') { $Light } else { $Dark }

# fonts: Segoe UI Variable (built into Windows 11) is the closest match to San Francisco
$fontTitle  = New-Object Drawing.Font('Segoe UI Variable Display', 18, [Drawing.FontStyle]::Bold)
$fontSub    = New-Object Drawing.Font('Segoe UI Variable Text', 10)
$fontLabel  = New-Object Drawing.Font('Segoe UI Variable Text', 10, [Drawing.FontStyle]::Bold)
$fontButton = New-Object Drawing.Font('Segoe UI Variable Text', 10)
$fontStart  = New-Object Drawing.Font('Segoe UI Variable Text', 11, [Drawing.FontStyle]::Bold)
$fontStatus = New-Object Drawing.Font('Segoe UI Variable Text', 9.5)
$fontPct    = New-Object Drawing.Font('Segoe UI Variable Text', 9.5, [Drawing.FontStyle]::Bold)
$fontLog    = New-Object Drawing.Font('Consolas', 9)

# ---------------------------------------------------------------- pictures (embedded, so the exe works on its own)
# logo: the XiaoEr crown icon
$logoB64 = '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'
$logoImg = [Drawing.Image]::FromStream((New-Object IO.MemoryStream(, [Convert]::FromBase64String($logoB64))))

# ---------------------------------------------------------------- fonts
$fontTitle  = New-Object Drawing.Font('Segoe UI Semibold', 20)
$fontSub    = New-Object Drawing.Font('Segoe UI', 10)
$fontLabel  = New-Object Drawing.Font('Segoe UI Semibold', 10)
$fontButton = New-Object Drawing.Font('Segoe UI', 10)
$fontStart  = New-Object Drawing.Font('Segoe UI Semibold', 11)
$fontStatus = New-Object Drawing.Font('Segoe UI', 10)
$fontPct    = New-Object Drawing.Font('Segoe UI Semibold', 10)
$fontLog    = New-Object Drawing.Font('Consolas', 9)

# ---------------------------------------------------------------- background
# warm background, the same look as the XiaoEr Launcher: two soft glows over a warm gradient.
# Drawn into a cache once per theme, so repaints only copy it.
function Build-Backdrop {
    if ($script:Mode -eq 'Light') {
        $c1 = RGB 244 236 226; $c2 = RGB 215 196 176; $c4 = RGB 79 63 53
    } else {
        $c1 = RGB 43 34 29;    $c2 = RGB 30 23 19;    $c4 = RGB 10 7 6
    }
    $W = 1100; $H = 664
    $bmp = New-Object Drawing.Bitmap($W, $H)
    $g = [Drawing.Graphics]::FromImage($bmp)
    $g.SmoothingMode = 'AntiAlias'
    $base = New-Object Drawing.Drawing2D.LinearGradientBrush((New-Object Drawing.Rectangle(0, 0, $W, $H)), $c2, $c4, 70.0)
    $g.FillRectangle($base, 0, 0, $W, $H)
    $base.Dispose()
    foreach ($glow in @(@(0.28, 0.14, 0.70, 0.55, $c1), @(0.88, 0.88, 0.60, 0.50, $c2))) {
        $cx = $glow[0] * $W; $cy = $glow[1] * $H; $rx = $glow[2] * $W; $ry = $glow[3] * $H; $col = $glow[4]
        $path = New-Object Drawing.Drawing2D.GraphicsPath
        $path.AddEllipse([single]($cx - $rx), [single]($cy - $ry), [single](2 * $rx), [single](2 * $ry))
        $pgb = New-Object Drawing.Drawing2D.PathGradientBrush($path)
        $pgb.CenterColor = $col
        $pgb.SurroundColors = [Drawing.Color[]]@([Drawing.Color]::FromArgb(0, $col.R, $col.G, $col.B))
        $g.FillPath($pgb, $path)
        $pgb.Dispose(); $path.Dispose()
    }
    $g.Dispose()
    $script:bgCache = $bmp
}

# ---------------------------------------------------------------- window
$form = New-Object Windows.Forms.Form
$form.Text = $AppName
$form.FormBorderStyle = 'FixedSingle'
$form.MaximizeBox = $false
$form.ClientSize = New-Object Drawing.Size(1100, 664)
$form.StartPosition = 'CenterScreen'
$form.Font = $fontButton
$form.GetType().GetProperty('DoubleBuffered', [Reflection.BindingFlags]'Instance,NonPublic').SetValue($form, $true, $null)

# solid cards (x, y, width, height). Controls use the card colour behind them, so nothing shows a seam.
$cardInputs  = New-Object Drawing.Rectangle(32, 112, 512, 296)
$cardOptions = New-Object Drawing.Rectangle(556, 112, 512, 296)
$cardStatus  = New-Object Drawing.Rectangle(32, 424, 1036, 118)
$cardDock    = New-Object Drawing.Rectangle(349, 566, 402, 74)

Build-Backdrop

$form.Add_Paint({
    $g = $_.Graphics
    $g.DrawImageUnscaled($script:bgCache, 0, 0)
    [Ui]::Card($g, $cardInputs,  18, $T.CardFill, $T.Border)
    [Ui]::Card($g, $cardOptions, 18, $T.CardFill, $T.Border)
    [Ui]::Card($g, $cardStatus,  18, $T.CardFill, $T.Border)
    [Ui]::Card($g, $cardDock,    24, $T.CardFill, $T.Border)
})

# ---------------------------------------------------------------- control helpers
function Add-Ctl($ctl, $x, $y, $w, $h, $text = $null, $parent = $form) {
    $ctl.Location = New-Object Drawing.Point($x, $y)
    $ctl.Size = New-Object Drawing.Size($w, $h)
    if ($null -ne $text) { $ctl.Text = $text }
    $parent.Controls.Add($ctl)
    return $ctl
}
function New-Label($text, $x, $y, $w, $role, $parent = $form, $font = $null) {
    $l = Add-Ctl (New-Object Windows.Forms.Label) $x $y $w 20 $text $parent
    $l.BackColor = [Drawing.Color]::Transparent
    $l.Tag = $role
    $l.ForeColor = $T[$role]
    if ($font) { $l.Font = $font; $l.AutoSize = $true }
    return $l
}
# the colour behind a control: the card it sits on, otherwise the window colour
function Get-Origin($c) {
    $x = 0; $y = 0; $p = $c
    while ($null -ne $p -and -not [object]::ReferenceEquals($p, $form)) { $x += $p.Left; $y += $p.Top; $p = $p.Parent }
    return New-Object Drawing.Point($x, $y)
}
function Get-Backdrop($c) {
    $o = Get-Origin $c
    $mid = New-Object Drawing.Point(($o.X + [int]($c.Width / 2)), ($o.Y + [int]($c.Height / 2)))
    foreach ($card in $cardInputs, $cardOptions, $cardStatus, $cardDock) {
        if ($card.Contains($mid)) { return $T.CardFill }
    }
    return $T.Bg
}
function Set-InputStyle($c) { $c.Apply($T.Input, $T.Border, $T.Text, $T.Accent, (Get-Backdrop $c)) }
function Set-CheckStyle($c) { $c.Apply($T.Gate, $T.Border, $T.Input, $T.Text, (Get-Backdrop $c)) }
# roles: Primary (the main action, Golden Gate red), Secondary (neutral face with a border)
function Set-ButtonStyle($b, $role) {
    $b.Tag = $role
    $primary = $role -eq 'Primary'
    $b.Primary = $primary
    $b.Accent = $T.Accent
    $b.Fill = $T.Glass
    $b.Border = $T.Border
    $b.TextColor = if ($primary) { [Drawing.Color]::White } else { $T.Text }
    $b.Backdrop = Get-Backdrop $b
    $b.Font = if ($primary) { $fontStart } else { $fontButton }
    $b.Invalidate()
}
function New-Button($text, $x, $y, $w, $h, $icon, $role, $parent = $form) {
    $b = Add-Ctl (New-Object MacButton) $x $y $w $h $text $parent
    $b.Icon = $icon
    $b.Radius = 14.0
    Set-ButtonStyle $b $role
    return $b
}

# ---------------------------------------------------------------- header
$picLogo = Add-Ctl (New-Object Windows.Forms.PictureBox) 40 30 56 56
$picLogo.Image = $logoImg
$picLogo.SizeMode = 'Zoom'
$picLogo.BackColor = [Drawing.Color]::Transparent
New-Label 'XiaoEr USB-Maker' 112 32 0 'Text' $form $fontTitle | Out-Null
New-Label 'Bootable Windows USB for little geniuses  (v3.0.0)' 114 70 600 'Dim' $form $fontSub | Out-Null

# ---------------------------------------------------------------- target (left card)
New-Label 'USB drive' 52 130 0 'Text' $form $fontLabel | Out-Null
$cmbDisk = Add-Ctl (New-Object MacCombo) 52 152 472 32
$cmbDisk.Font = $fontButton
Set-InputStyle $cmbDisk

New-Label 'Windows ISO' 52 198 0 'Text' $form $fontLabel | Out-Null
$txtIso = Add-Ctl (New-Object MacField) 52 220 472 32
$txtIso.Font = $fontButton
Set-InputStyle $txtIso

New-Label 'Partition' 52 266 0 'Text' $form $fontLabel | Out-Null
$cmbScheme = Add-Ctl (New-Object MacCombo) 52 288 226 32
$cmbScheme.Font = $fontButton
Set-InputStyle $cmbScheme
$cmbScheme.AddItems(@('GPT  (UEFI, most PCs)', 'MBR  (BIOS, older PCs)'))
$cmbScheme.SelectedIndex = 0

New-Label 'CPU' 298 266 0 'Text' $form $fontLabel | Out-Null
$cmbArch = Add-Ctl (New-Object MacCombo) 298 288 226 32
$cmbArch.Font = $fontButton
Set-InputStyle $cmbArch
$cmbArch.AddItems(@('amd64  (Intel / AMD)', 'arm64  (Snapdragon)'))
$cmbArch.SelectedIndex = 0

New-Label 'Everything on the USB drive will be erased.' 52 362 472 'Warn' $form $fontSub | Out-Null

# ---------------------------------------------------------------- setup options (right card)
$pnl = Add-Ctl (New-Object Windows.Forms.Panel) 576 120 480 288
$pnl.BackColor = [Drawing.Color]::Transparent
New-Label 'Setup options' 0 0 0 'Text' $pnl $fontLabel | Out-Null

$chkLocal = Add-Ctl (New-Object MacCheck) 0 28 468 24 'Create a local account and skip Microsoft account sign-in' $pnl
$chkLocal.Font = $fontButton
Set-CheckStyle $chkLocal; $chkLocal.Checked = $true
New-Label 'User name' 20 64 76 'Dim' $pnl | Out-Null
$txtUser = Add-Ctl (New-Object MacField) 96 60 120 28 'XiaoEr' $pnl
$txtUser.Font = $fontButton
Set-InputStyle $txtUser
New-Label 'Password' 230 64 66 'Dim' $pnl | Out-Null
$txtPass = Add-Ctl (New-Object MacField) 298 60 110 28 '' $pnl
$txtPass.Font = $fontButton
Set-InputStyle $txtPass; $txtPass.UseSystemPasswordChar = $true
New-Label 'optional' 414 64 60 'Dim' $pnl | Out-Null
(New-Object Windows.Forms.ToolTip).SetToolTip($txtPass, 'Leave empty for no password')

$chkPrivacy = Add-Ctl (New-Object MacCheck) 0 96 468 24 'Skip the privacy questions (send minimum data)' $pnl
$chkPrivacy.Font = $fontButton
Set-CheckStyle $chkPrivacy; $chkPrivacy.Checked = $true
$chkBypass = Add-Ctl (New-Object MacCheck) 0 124 468 24 'Remove Windows 11 TPM / Secure Boot / 4 GB RAM requirement' $pnl
$chkBypass.Font = $fontButton
Set-CheckStyle $chkBypass
$chkEdition = Add-Ctl (New-Object MacCheck) 0 152 468 24 "Let me choose the edition (ignore the laptop's built-in Home key)" $pnl
$chkEdition.Font = $fontButton
Set-CheckStyle $chkEdition; $chkEdition.Checked = $true

New-Label 'Product key (optional)' 0 190 146 'Dim' $pnl | Out-Null
$txtKey = Add-Ctl (New-Object MacField) 152 186 316 28 '' $pnl
$txtKey.Font = $fontButton
Set-InputStyle $txtKey; $txtKey.CharacterCasing = 'Upper'; $txtKey.MaxLength = 29
(New-Object Windows.Forms.ToolTip).SetToolTip($txtKey, 'Your own key, e.g. a Windows Pro key. Leave empty to choose the edition in Setup.')

$chkRst = Add-Ctl (New-Object MacCheck) 0 226 468 24 "Add Intel RST / VMD storage driver (fixes 'no drives found')" $pnl
$chkRst.Font = $fontButton
Set-CheckStyle $chkRst
$cmbRst = Add-Ctl (New-Object MacCombo) 20 258 170 30 $null $pnl
$cmbRst.Font = $fontButton
Set-InputStyle $cmbRst
$cmbRst.AddItems(@('From this PC', 'From SetupRST.exe (Intel)', 'From a driver folder'))
$cmbRst.SelectedIndex = 1
$txtRst = Add-Ctl (New-Object MacField) 196 258 180 30 '' $pnl
$txtRst.Font = $fontButton
Set-InputStyle $txtRst
$btnRst = New-Button 'Browse' 386 257 72 30 'folder' 'Secondary' $pnl
(New-Object Windows.Forms.ToolTip).SetToolTip($chkRst, 'For Intel 11th gen and newer laptops where Windows Setup shows no disk. Works with all Intel RST / VMD / VROC driver versions.')

function Update-RstControls {
    $cmbRst.Visible = $chkRst.Checked
    $txtRst.Visible = $chkRst.Checked -and $cmbRst.SelectedIndex -gt 0
    $btnRst.Visible = $chkRst.Checked -and $cmbRst.SelectedIndex -gt 0
}
$chkRst.Add_CheckedChanged({ Update-RstControls })
$cmbRst.Add_SelectedIndexChanged({ $txtRst.Text = ''; Update-RstControls })
$btnRst.Add_Click({
    if ($cmbRst.SelectedIndex -eq 1) {
        $dlg = New-Object Windows.Forms.OpenFileDialog
        $dlg.Filter = 'Intel RST installer (SetupRST*.exe)|SetupRST*.exe|All programs (*.exe)|*.exe'
        if ($dlg.ShowDialog($form) -eq 'OK') { $txtRst.Text = $dlg.FileName }
    } else {
        $dlg = New-Object Windows.Forms.FolderBrowserDialog
        $dlg.Description = 'Choose the folder with the Intel RST / VMD driver files (.inf)'
        if ($dlg.ShowDialog($form) -eq 'OK') { $txtRst.Text = $dlg.SelectedPath }
    }
})
Update-RstControls

# ---------------------------------------------------------------- progress + log (bottom card)
$script:pctTarget = 0.0; $script:pctShown = 0.0
$script:running = $false; $script:status = 'Ready'
if (-not $script:IsAdmin) { $script:status = 'Standard account: Make USB will ask for administrator rights' }

# status text, percentage, and a pill-shaped bar that fills in
$picProg = Add-Ctl (New-Object Windows.Forms.PictureBox) 52 436 996 40
$picProg.BackColor = [Drawing.Color]::Transparent
$picProg.Add_Paint({
    $g = $_.Graphics
    $g.TextRenderingHint = 'ClearTypeGridFit'
    $W = $picProg.Width
    $pct = $script:pctShown
    $textBrush = New-Object Drawing.SolidBrush($T.Text)
    $sf = New-Object Drawing.StringFormat
    $sf.Trimming = 'EllipsisCharacter'; $sf.FormatFlags = 'NoWrap'

    $g.DrawString($script:status, $fontStatus, $textBrush, (New-Object Drawing.RectangleF(0, 0, ($W - 70), 20)), $sf)
    $ptxt = '{0}%' -f [int][Math]::Round($pct)
    $psz = $g.MeasureString($ptxt, $fontPct)
    $g.DrawString($ptxt, $fontPct, $textBrush, ($W - $psz.Width), 0)

    [Ui]::Bar($g, (New-Object Drawing.RectangleF(0, 28, ($W - 1), 8)), $T.Track)
    $fw = ($W - 1) * $pct / 100
    [Ui]::Bar($g, (New-Object Drawing.RectangleF(0, 28, [single]$fw, 8)), $T.Accent)

    $textBrush.Dispose(); $sf.Dispose()
})

$animTimer = New-Object Windows.Forms.Timer
$animTimer.Interval = 40
$animTimer.Add_Tick({
    if (-not $script:running -and $script:pctShown -eq $script:pctTarget) { return }   # idle: nothing to redraw
    $d = $script:pctTarget - $script:pctShown
    if ([Math]::Abs($d) -gt 0.1) { $script:pctShown += $d * 0.18 } else { $script:pctShown = $script:pctTarget }
    $picProg.Invalidate()
})
$animTimer.Start()

$txtLog = Add-Ctl (New-Object Windows.Forms.TextBox) 52 482 996 50
$txtLog.Multiline = $true; $txtLog.ReadOnly = $true; $txtLog.ScrollBars = 'None'
$txtLog.BorderStyle = 'None'
$txtLog.Tag = 'Log'
$txtLog.Font = $fontLog

function Write-Log($m) { $txtLog.AppendText("$m`r`n"); $txtLog.SelectionStart = $txtLog.TextLength; $txtLog.ScrollToCaret() }
$txtLog.Text = "XiaoEr USB-Maker ready.`r`n"

function Handle-JobLine($line) {
    $s = [string]$line
    if ($s -match '^PROGRESS:(\d+)$') { $script:pctTarget = [double]$Matches[1]; return }
    Write-Log $s
    $script:status = ($s -replace '^\[[\d:]+\]\s*', '')
}

# ---------------------------------------------------------------- dock (icon buttons, same card colour)
$btnRefresh = New-Button '' 367 577 52 52 'refresh' 'Secondary'
$btnIso     = New-Button '' 429 577 52 52 'folder' 'Secondary'
$btnStart   = New-Button 'Make USB' 491 577 180 52 'usb' 'Primary'
$btnMode    = New-Button '' 681 577 52 52 'sun' 'Secondary'
$tipDock = New-Object Windows.Forms.ToolTip
$tipDock.SetToolTip($btnRefresh, 'Refresh the USB drive list')
$tipDock.SetToolTip($btnIso, 'Choose a Windows ISO')
$tipDock.SetToolTip($btnMode, 'Switch between light and dark mode')

$lblWm = New-Label 'Power by NEKOFLY' 0 612 0 'Dim' $form $fontSub
$lblWm.Left = 1068 - $lblWm.PreferredWidth

function Set-ControlTheme($ctl) {
    foreach ($c in $ctl.Controls) {
        if ($c -is [MacButton])                  { Set-ButtonStyle $c $c.Tag }
        elseif ($c -is [MacCheck])               { Set-CheckStyle $c }
        elseif ($c -is [MacField] -or $c -is [MacCombo]) { Set-InputStyle $c }
        elseif ($c -is [Windows.Forms.Label])    { if ($c.Tag) { $c.ForeColor = $T[$c.Tag] } }
        elseif ($c -is [Windows.Forms.TextBox] -and $c.Tag -eq 'Log') { $c.BackColor = $T.LogBg; $c.ForeColor = $T.Dim }
        elseif ($c -is [Windows.Forms.Panel])    { $c.BackColor = [Drawing.Color]::Transparent; Set-ControlTheme $c }
    }
}
function Set-Theme([string]$mode) {
    $script:Mode = $mode
    $script:T = if ($mode -eq 'Light') { $Light } else { $Dark }
    Build-Backdrop
    $form.SuspendLayout()
    $form.BackColor = $T.Bg
    $form.ForeColor = $T.Text
    [MenuPalette]::Back = $T.CardFill
    [MenuPalette]::Sel = $T.Accent
    [MenuPalette]::Text = $T.Text
    [MenuPalette]::Border = $T.Border
    Set-ControlTheme $form
    # the button names the mode it switches to
    $btnMode.Text = ''   # icon only in the dock; the tooltip explains it
    $btnMode.Icon = if ($mode -eq 'Light') { 'moon' } else { 'sun' }
    $form.ResumeLayout()
    try { [Ui]::DarkTitleBar($form.Handle, $mode -eq 'Dark') } catch {}
    $form.Invalidate($true)
    $picProg.Invalidate()
    try {
        if (-not (Test-Path $RegPath)) { New-Item -Path $RegPath -Force | Out-Null }
        Set-ItemProperty -Path $RegPath -Name Mode -Value $mode
    } catch {}
}
$btnMode.Add_Click({ if ($script:Mode -eq 'Dark') { Set-Theme 'Light' } else { Set-Theme 'Dark' } })
Set-Theme $script:Mode

# ---------------------------------------------------------------- logic
$script:disks = @()
function Update-Disks {
    $cmbDisk.Items.Clear()
    $script:disks = @(Get-Disk | Where-Object { $_.BusType -eq 'USB' -and -not $_.IsBoot -and -not $_.IsSystem } | Sort-Object Number)
    foreach ($d in $script:disks) {
        [void]$cmbDisk.Items.Add(("Disk {0}  -  {1}  -  {2:N1} GB" -f $d.Number, $d.FriendlyName, ($d.Size / 1GB)))
    }
    if ($script:disks.Count -gt 0) { $cmbDisk.SelectedIndex = 0 }
    else { Write-Log 'No USB drive found. Plug one in and press Refresh.' }
}

function Set-Busy([bool]$busy) {
    foreach ($c in $cmbDisk, $btnRefresh, $txtIso, $btnIso, $cmbScheme, $cmbArch, $pnl, $btnStart) { $c.Enabled = -not $busy }
    $btnStart.Text = if ($busy) { 'Making USB, please wait...' } else { 'Make USB' }
    Set-ButtonStyle $btnStart 'Primary'
    $form.UseWaitCursor = $busy
    $script:running = $busy
    $picProg.Invalidate()
}

function Show-Msg($text, $icon = 'Information', $buttons = 'OK') {
    return [Windows.Forms.MessageBox]::Show($form, $text, $AppName, $buttons, $icon)
}

$chkLocal.Add_CheckedChanged({ $txtUser.Enabled = $chkLocal.Checked; $txtPass.Enabled = $chkLocal.Checked })
$btnRefresh.Add_Click({ Update-Disks })
$btnIso.Add_Click({
    $dlg = New-Object Windows.Forms.OpenFileDialog
    $dlg.Filter = 'ISO images (*.iso)|*.iso'
    if ($dlg.ShowDialog($form) -eq 'OK') { $txtIso.Text = $dlg.FileName }
})

$script:job = $null
$timer = New-Object Windows.Forms.Timer
$timer.Interval = 500
$timer.Add_Tick({
    if (-not $script:job) { return }
    foreach ($line in (Receive-Job $script:job)) { Handle-JobLine $line }
    if ($script:job.State -ne 'Running') {
        foreach ($line in (Receive-Job $script:job)) { Handle-JobLine $line }
        Remove-Job $script:job -Force
        $script:job = $null
        $timer.Stop()
        Set-Busy $false
        if ($txtLog.Text -match 'ERROR:') { $script:status = 'Failed - see the log below'; $picProg.Invalidate(); [void](Show-Msg 'Failed - see the log.' 'Error') }
        else {
            # finish the loading bar at 100% before the message box blocks the window
            $script:pctTarget = 100; $script:pctShown = 100
            $script:status = 'Loading complete: 100%'
            $picProg.Invalidate()
            [void](Show-Msg "USB is ready!")
        }
    }
})

$btnStart.Add_Click({
    if (-not $script:IsAdmin) {
        $ans = Show-Msg "Making a USB needs administrator rights.`r`n`r`nClick Yes to restart XiaoEr USB-Maker as administrator. On a standard account, Windows will ask for an administrator user name and password." 'Warning' 'YesNo'
        if ($ans -eq 'Yes') {
            try { Restart-AsAdmin; $form.Close() } catch { [void](Show-Msg 'Administrator sign-in was cancelled.' 'Warning') }
        }
        return
    }
    if ($cmbDisk.SelectedIndex -lt 0) { [void](Show-Msg 'Choose a USB drive.' 'Warning'); return }
    if (-not (Test-Path -LiteralPath $txtIso.Text)) { [void](Show-Msg 'Choose a Windows ISO file.' 'Warning'); return }

    $user = ''
    if ($chkLocal.Checked) {
        $user = $txtUser.Text.Trim()
        if ($user -notmatch '^[^\\/\[\]:;|=,+*?<>"@%]{1,20}$' -or $user -match '^\.+$') {
            [void](Show-Msg 'User name must be 1-20 characters and cannot contain \ / [ ] : ; | = , + * ? < > " @ %' 'Warning'); return
        }
        if ($user -in @('Administrator', 'Guest', 'DefaultAccount', 'WDAGUtilityAccount', 'System')) {
            [void](Show-Msg "'$user' is a reserved Windows name. Choose another." 'Warning'); return
        }
    }
    $key = $txtKey.Text.Trim()
    if ($key -and $key -notmatch '^([A-Z0-9]{5}-){4}[A-Z0-9]{5}$') {
        [void](Show-Msg 'Product key must look like XXXXX-XXXXX-XXXXX-XXXXX-XXXXX' 'Warning'); return
    }

    $rstMode = ''; $rstPath = ''
    if ($chkRst.Checked) {
        $rstMode = @('pc', 'exe', 'folder')[$cmbRst.SelectedIndex]
        $rstPath = $txtRst.Text.Trim()
        if ($rstMode -eq 'exe' -and -not (Test-Path -LiteralPath $rstPath -PathType Leaf)) {
            [void](Show-Msg 'Choose the SetupRST.exe file you downloaded from Intel.' 'Warning'); return
        }
        if ($rstMode -eq 'folder') {
            if (-not (Test-Path -LiteralPath $rstPath -PathType Container) -or
                -not (Get-ChildItem -LiteralPath $rstPath -Recurse -Filter *.inf -ErrorAction SilentlyContinue | Select-Object -First 1)) {
                [void](Show-Msg 'Choose a folder that contains the driver .inf files.' 'Warning'); return
            }
        }
    }

    $disk = $script:disks[$cmbDisk.SelectedIndex]
    $ans = Show-Msg ("ALL DATA on Disk {0} ({1}, {2:N1} GB) will be erased.`r`n`r`nContinue?" -f $disk.Number, $disk.FriendlyName, ($disk.Size / 1GB)) 'Warning' 'YesNo'
    if ($ans -ne 'Yes') { return }

    $scheme = @('GPT', 'MBR')[$cmbScheme.SelectedIndex]
    $arch   = @('amd64', 'arm64')[$cmbArch.SelectedIndex]

    $xml = $null
    if ($user -or $chkPrivacy.Checked -or $chkBypass.Checked -or $key) {
        $xml = New-UnattendXml -Arch $arch -UserName $user -Password $txtPass.Text `
                               -SkipPrivacy $chkPrivacy.Checked -BypassChecks $chkBypass.Checked -ProductKey $key
    }

    $txtLog.Clear()
    $script:pctTarget = 0; $script:pctShown = 0; $script:status = 'Starting...'
    Set-Busy $true
    $script:job = Start-Job -ScriptBlock $worker -ArgumentList $disk.Number, $txtIso.Text, $scheme, $xml, $chkEdition.Checked, $rstMode, $rstPath
    $timer.Start()
})

$form.Add_Shown({ Update-Disks; [void]$cmbDisk.Focus() })
$form.Add_FormClosing({
    if ($script:job) {
        [void](Show-Msg 'Please wait until the USB is finished.' 'Warning')
        $_.Cancel = $true
    }
})
[void]$form.ShowDialog()
