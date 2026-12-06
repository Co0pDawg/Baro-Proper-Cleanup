# Draws the Workshop preview image (512x512 PNG) with System.Drawing shapes and text only.
# Run from anywhere: pwsh -NoProfile -File docs/workshop/make_preview.ps1
# Output: docs/workshop/previews/proper-cleanup.png (next to this script).
$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Drawing

$outDir = Join-Path $PSScriptRoot 'previews'
New-Item -ItemType Directory -Force -Path $outDir | Out-Null
$outFile = Join-Path $outDir 'proper-cleanup.png'

function New-Color([string]$hex) { [System.Drawing.ColorTranslator]::FromHtml($hex) }
function New-Brush([string]$hex) { New-Object System.Drawing.SolidBrush (New-Color $hex) }

$bmp = New-Object System.Drawing.Bitmap 512, 512
$g = [System.Drawing.Graphics]::FromImage($bmp)
$g.SmoothingMode = 'AntiAlias'
$g.TextRenderingHint = 'AntiAliasGridFit'

# Background: dark blue-green, slightly lighter toward the bottom.
$rect = New-Object System.Drawing.Rectangle 0, 0, 512, 512
$bg = New-Object System.Drawing.Drawing2D.LinearGradientBrush $rect, (New-Color '#0b2a33'), (New-Color '#123f45'), 90
$g.FillRectangle($bg, $rect)

# Floor strip behind the diagram.
$g.FillRectangle((New-Brush '#0a2229'), 0, 400, 512, 112)

# Title and subtitle, centered.
$center = New-Object System.Drawing.StringFormat
$center.Alignment = 'Center'
$titleFont = New-Object System.Drawing.Font 'Segoe UI', 54, ([System.Drawing.FontStyle]::Bold), 'Pixel'
$subFont = New-Object System.Drawing.Font 'Segoe UI', 26, ([System.Drawing.FontStyle]::Regular), 'Pixel'
$g.DrawString('Proper Cleanup', $titleFont, (New-Brush '#f2f7f5'), (New-Object System.Drawing.RectangleF 0, 34, 512, 70), $center)
$g.DrawString('Bots gather a batch,', $subFont, (New-Brush '#8fd3c4'), (New-Object System.Drawing.RectangleF 0, 112, 512, 36), $center)
$g.DrawString('then put it away', $subFont, (New-Brush '#8fd3c4'), (New-Object System.Drawing.RectangleF 0, 144, 512, 36), $center)

# Diagram, centered at y = 290.
$itemColors = '#e8b04a', '#d9695f', '#6fb6e8', '#e8b04a', '#8fd36f', '#d9695f'
$outline = New-Object System.Drawing.Pen (New-Color '#0b2a33'), 2

# Loose items: 2 columns x 3 rows of squares on the left.
for ($i = 0; $i -lt 6; $i++) {
    $x = 28 + ($i % 2) * 40
    $y = 274 + [math]::Floor($i / 2) * 40
    $g.FillRectangle((New-Brush $itemColors[$i]), $x, $y, 30, 30)
    $g.DrawRectangle($outline, $x, $y, 30, 30)
}

# Arrow helper: a thick line with a triangular head, pointing right.
function Draw-Arrow($graphics, [int]$x1, [int]$x2, [int]$y) {
    $pen = New-Object System.Drawing.Pen (New-Color '#f2f7f5'), 6
    $graphics.DrawLine($pen, $x1, $y, ($x2 - 12), $y)
    $head = [System.Drawing.Point[]]@(
        (New-Object System.Drawing.Point $x2, $y),
        (New-Object System.Drawing.Point ($x2 - 22), ($y - 15)),
        (New-Object System.Drawing.Point ($x2 - 22), ($y + 15)))
    $graphics.FillPolygon((New-Brush '#f2f7f5'), $head)
    $pen.Dispose()
}
Draw-Arrow $g 124 186 300

# Bot figure: head, body with a pocket, legs.
$g.FillEllipse((New-Brush '#f0c9a0'), 215, 232, 44, 44)
$g.FillRectangle((New-Brush '#3f8fd0'), 208, 280, 58, 70)
$g.FillRectangle((New-Brush '#27659a'), 216, 312, 20, 24)
$g.FillRectangle((New-Brush '#e8b04a'), 220, 316, 12, 12)
$g.FillRectangle((New-Brush '#2c4a66'), 212, 350, 20, 44)
$g.FillRectangle((New-Brush '#2c4a66'), 242, 350, 20, 44)

Draw-Arrow $g 280 342 300

# Two cabinets on the right, each with drawers.
foreach ($cx in 358, 428) {
    $g.FillRectangle((New-Brush '#6b7f86'), $cx, 236, 60, 158)
    $g.DrawRectangle((New-Object System.Drawing.Pen (New-Color '#0b2a33'), 2), $cx, 236, 60, 158)
    foreach ($dy in 244, 292, 340) {
        $g.FillRectangle((New-Brush '#8ea3aa'), ($cx + 6), $dy, 48, 44)
        $g.FillRectangle((New-Brush '#0b2a33'), ($cx + 20), ($dy + 18), 20, 6)
    }
}

# Ground line.
$g.FillRectangle((New-Brush '#3a6b70'), 0, 394, 512, 6)

$bmp.Save($outFile, [System.Drawing.Imaging.ImageFormat]::Png)
$g.Dispose()
$bmp.Dispose()
Write-Output "wrote $outFile"
