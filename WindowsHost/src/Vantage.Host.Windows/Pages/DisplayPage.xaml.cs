using System.Globalization;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Navigation;
using Vantage.Host.Windows.Capture;
using Vantage.Host.Windows.Capture.VirtualDisplay;

namespace Vantage.Host.Windows.App.Pages;

/// <summary>The display being shared (the primary one), whether devices may change its mode, and, under Advanced, how it's captured and encoded.</summary>
public sealed partial class DisplayPage : Page
{
    private AppController? _controller;
    private bool _updating;

    /// <summary>Creates the page.</summary>
    public DisplayPage()
    {
        InitializeComponent();
        Loaded += async (_, _) => await UpdateAsync();
    }

    /// <inheritdoc />
    protected override void OnNavigatedTo(NavigationEventArgs e)
    {
        _controller = e.Parameter as AppController;
        base.OnNavigatedTo(e);
    }

    private async Task UpdateAsync()
    {
        if (_controller?.Runtime is not { } runtime) return;
        _updating = true;
        FitSwitch.IsOn = runtime.Settings.Current.AllowDisplayFitting;
        FitSwitch.IsEnabled = runtime.DisplayFitter is not null; // synthetic runs never change modes
        ExclusiveSwitch.IsOn = runtime.Settings.Current.VirtualDisplayOnly;
        ExclusiveSwitch.IsEnabled = FitSwitch.IsOn;
        _updating = false;
        await UpdateVirtualDisplayAsync(runtime.DisplayFitter);
        var displays = await runtime.Environment.Screen.GetDisplaysAsync(CancellationToken.None);
        var main = displays.FirstOrDefault(d => d.IsMain) ?? displays.FirstOrDefault();
        if (main is null)
        {
            SharedCard.Header = "No display is active";
            SharedCard.Description = "The monitor may be asleep or switched off.";
            DeviceSizeCard.Visibility = Visibility.Collapsed;
        }
        else
        {
            SharedCard.Header = $"Sharing {main.Name}";
            SharedCard.Description = string.Create(CultureInfo.CurrentCulture,
                $"{main.PixelWidth} × {main.PixelHeight} at {main.Scale * 100:0}% scale, {main.RefreshRate:0} Hz");
            DeviceSizeCard.Description = string.Create(CultureInfo.CurrentCulture, $"{main.PointWidth} × {main.PointHeight} points");
            DeviceSizeCard.Visibility = Visibility.Visible;
        }
        CaptureCard.Description = "Windows Graphics Capture";
        ChangeCard.Description = runtime.Screen.DirtyRegions switch
        {
            DirtyRegionSource.Native => "Windows reports which parts of the screen changed, so a still screen costs almost nothing.",
            DirtyRegionSource.Compare => "The graphics card compares each frame with the last, so a still screen costs almost nothing.",
            _ => "Every frame counts as changed, so a still screen streams at the full frame rate.",
        };
        EncoderCard.Description = runtime.Encoders.CurrentEncoderName ?? "Chosen when a device first connects: the graphics card's HEVC or H.264 encoder when it has one.";
    }

    /// <summary>The virtual display row: shown when this copy ships the driver or it's installed.</summary>
    private async Task UpdateVirtualDisplayAsync(VirtualDisplayFitter? fitter)
    {
        // Driver discovery can wait for a fit or rotation and probe the render adapter.
        var (installed, driverName) = await Task.Run(() => (VirtualDisplayInstall.IsInstalled, fitter?.DriverName));
        ExclusiveCard.Visibility = driverName is not null ? Visibility.Visible : Visibility.Collapsed;
        VirtualDisplayCard.Visibility = fitter is not null && (installed || AppController.HasVirtualDisplayPackage) ? Visibility.Visible : Visibility.Collapsed;
        VirtualDisplayCard.Description = installed ? "Installed" : "Not installed";
        VirtualDisplayButton.Content = installed ? "Remove…" : "Install…";
        AutomationProperties.SetName(VirtualDisplayButton, installed ? "Remove the virtual display" : "Install the virtual display");
    }

    private async void OnVirtualDisplayClick(object sender, RoutedEventArgs e)
    {
        if (_controller is null) return;
        var install = !VirtualDisplayInstall.IsInstalled;
        VirtualDisplayButton.IsEnabled = false;
        try
        {
            if (!await _controller.SetVirtualDisplayInstalledAsync(install))
                VirtualDisplayCard.Description = install
                    ? "Not installed. Try again and accept the Windows permission prompt."
                    : "Not removed. Try again and accept the Windows permission prompt.";
            else await UpdateAsync();
        }
        finally
        {
            VirtualDisplayButton.IsEnabled = true;
        }
    }

    private void OnExclusiveToggled(object sender, RoutedEventArgs e)
    {
        if (_updating) return;
        var on = ExclusiveSwitch.IsOn;
        _controller?.Runtime?.Settings.Update(s => s with { VirtualDisplayOnly = on });
    }

    private void OnFitToggled(object sender, RoutedEventArgs e)
    {
        if (_updating) return;
        var on = FitSwitch.IsOn;
        ExclusiveSwitch.IsEnabled = on;
        _controller?.Runtime?.Settings.Update(s => s with { AllowDisplayFitting = on });
    }
}
