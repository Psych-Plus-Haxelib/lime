param(
    [string]$Video,
    [string]$Title,
    [string]$CausePath
)
Add-Type -AssemblyName PresentationCore
Add-Type -AssemblyName PresentationFramework
Add-Type -AssemblyName WindowsBase
if ([string]::IsNullOrWhiteSpace($Title)) { $Title = 'Lime build failed' }
$cause = 'No error details were captured.'
if (![string]::IsNullOrWhiteSpace($CausePath) -and (Test-Path -LiteralPath $CausePath)) {
    $cause = Get-Content -LiteralPath $CausePath -Raw -Encoding UTF8
}
$window = New-Object Windows.Window
$window.Title = $Title
$window.Width = 854
$window.Height = 620
$window.MinWidth = 640
$window.MinHeight = 420
$window.ResizeMode = 'CanResize'
$window.WindowStartupLocation = 'CenterScreen'
$window.Topmost = $true
$window.Background = [Windows.Media.Brushes]::Black
$panel = New-Object Windows.Controls.DockPanel
$panel.LastChildFill = $true
$media = New-Object Windows.Controls.MediaElement
$media.LoadedBehavior = 'Manual'
$media.UnloadedBehavior = 'Stop'
$media.Stretch = 'Uniform'
$media.Source = [Uri]::new((Resolve-Path -LiteralPath $Video).Path)
$causeBorder = New-Object Windows.Controls.Border
$causeBorder.Background = [Windows.Media.SolidColorBrush]::new([Windows.Media.Color]::FromRgb(12, 12, 12))
$causeBorder.BorderBrush = [Windows.Media.SolidColorBrush]::new([Windows.Media.Color]::FromRgb(70, 70, 70))
$causeBorder.BorderThickness = [Windows.Thickness]::new(0, 1, 0, 0)
$causeBorder.Padding = [Windows.Thickness]::new(12, 9, 12, 10)
$scroll = New-Object Windows.Controls.ScrollViewer
$scroll.Height = 132
$scroll.VerticalScrollBarVisibility = 'Auto'
$scroll.HorizontalScrollBarVisibility = 'Disabled'
$text = New-Object Windows.Controls.TextBlock
$text.Text = $cause
$text.Foreground = [Windows.Media.SolidColorBrush]::new([Windows.Media.Color]::FromRgb(255, 95, 95))
$text.FontFamily = [Windows.Media.FontFamily]::new('Consolas')
$text.FontSize = 13
$text.TextWrapping = 'Wrap'
$scroll.Content = $text
$causeBorder.Child = $scroll
[Windows.Controls.DockPanel]::SetDock($causeBorder, [Windows.Controls.Dock]::Bottom)
$panel.Children.Add($causeBorder) | Out-Null
$panel.Children.Add($media) | Out-Null
$window.Content = $panel
$media.add_MediaEnded({ $window.Close() })
$media.add_MediaFailed({ $window.Close() })
$window.add_ContentRendered({ $media.Play() })
$window.add_Closed({ $media.Stop() })
$window.ShowDialog() | Out-Null