# Generates the 1024x1024 app icon. Requires no external tooling: GDI+ ships
# with Windows PowerShell.
Add-Type -AssemblyName System.Drawing

$out = Join-Path $PSScriptRoot "..\R2Client\Assets.xcassets\AppIcon.appiconset\icon-1024.png"
$out = [System.IO.Path]::GetFullPath($out)

$size = 1024
$bmp = New-Object System.Drawing.Bitmap $size, $size
$g = [System.Drawing.Graphics]::FromImage($bmp)
$g.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
$g.TextRenderingHint = [System.Drawing.Text.TextRenderingHint]::AntiAliasGridFit

$bg = New-Object System.Drawing.SolidBrush ([System.Drawing.Color]::FromArgb(10, 132, 255))
$g.FillRectangle($bg, 0, 0, $size, $size)

# Two stacked arrows: upload above download, the app's core action.
$pen = New-Object System.Drawing.Pen ([System.Drawing.Color]::White), 64
$pen.StartCap = [System.Drawing.Drawing2D.LineCap]::Round
$pen.EndCap = [System.Drawing.Drawing2D.LineCap]::Round

# Up arrow
$g.DrawLine($pen, 380, 470, 380, 250)
$g.DrawLine($pen, 380, 250, 290, 340)
$g.DrawLine($pen, 380, 250, 470, 340)

# Down arrow
$g.DrawLine($pen, 644, 554, 644, 774)
$g.DrawLine($pen, 644, 774, 554, 684)
$g.DrawLine($pen, 644, 774, 734, 684)

$g.Dispose()
$bmp.Save($out, [System.Drawing.Imaging.ImageFormat]::Png)
$bmp.Dispose()

Write-Output "icon written: $out"
