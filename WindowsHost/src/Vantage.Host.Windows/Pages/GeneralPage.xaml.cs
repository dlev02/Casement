using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Navigation;
using Vantage.Host.Windows.Audio;
using Vantage.Host.Windows.Startup;
using Vantage.Host.Windows.Tray;
using Vantage.Host.Windows.Updates;

namespace Vantage.Host.Windows.App.Pages;

/// <summary>The host's status, its Tailscale address, start at login and the tray icon, and what happens while a device is connected.</summary>
public sealed partial class GeneralPage : Page
{
    private AppController? _controller;
    private bool _updating;
    private bool _adminBusy;
    private bool _liveMicLoaded;
    private sealed record LiveMicOption(string? Id, string Label)
    {
        public override string ToString() => Label;
    }

    /// <summary>Creates the page.</summary>
    public GeneralPage()
    {
        InitializeComponent();
        Loaded += (_, _) =>
        {
            if (_controller is not null) _controller.StateChanged += Update;
            PopulateLiveMicEndpoints();
            Update();
        };
        Unloaded += (_, _) =>
        {
            if (_controller is not null) _controller.StateChanged -= Update;
        };
    }

    /// <inheritdoc />
    protected override void OnNavigatedTo(NavigationEventArgs e)
    {
        _controller = e.Parameter as AppController;
        base.OnNavigatedTo(e);
    }

    private void Update()
    {
        if (_controller is null) return;
        _updating = true;

        // Visibility too: a closed InfoBar still takes the StackPanel's spacing.
        ProblemBar.IsOpen = _controller.Problem is not null;
        ProblemBar.Visibility = _controller.Problem is null ? Visibility.Collapsed : Visibility.Visible;
        ProblemBar.Message = _controller.Problem ?? "";
        StatusCard.Visibility = _controller.Problem is null ? Visibility.Visible : Visibility.Collapsed;

        var hostName = _controller.Runtime?.Environment.HostName;
        var screens = _controller.Sessions.Where(s => !s.IsFilesOnly).ToList();
        StatusCard.Header = screens.Count switch
        {
            _ when !_controller.IsListening => "Starting…",
            0 => "Ready to connect",
            1 => $"Connected to {screens[0].ClientName}",
            _ => $"{screens.Count} devices connected",
        };
        StatusCard.Description = _controller.IsListening ? $"Your devices can connect to {hostName}." : "";
        StatusIcon.Glyph = _controller.IsListening ? "" : ""; // CompletedSolid, Stopwatch
        StatusIcon.Foreground = UiHelpers.StatusBrush(_controller.Status);
        PairButton.Visibility = _controller.IsListening && _controller.PairedDevices.Count == 0 ? Visibility.Visible : Visibility.Collapsed;

        UpdateAddress();

        StartAtLoginSwitch.IsOn = StartAtLogin.IsEnabled(AppController.ExecutablePath);
        var iconShown = TrayIconVisibility.Shown(AppController.ExecutablePath);
        TrayIconSwitch.IsEnabled = iconShown is not null;
        TrayIconSwitch.IsOn = iconShown == true;
        TrayIconCard.Description = iconShown is null
            ? "Windows lists the icon once it has appeared. Until then, find it behind the ^ next to the clock."
            : "Otherwise Windows keeps it behind the ^ next to the clock.";
        var asks = _controller.AsksBeforeRestart;
        RestartGuardSwitch.IsEnabled = asks is not null;
        RestartGuardSwitch.IsOn = asks ?? false;
        if (!_adminBusy)
        {
            AdminSwitch.IsOn = _controller.ControlsAdminApps;
            AdminSwitch.IsEnabled = _controller.Runtime is not null;
        }
        AdminCard.Description = _controller.UsesLegacyAdminTask
            ? "On through an older elevated launch task, which other programs running as you could also start. Turn this off and on again to switch to Casement Host Service."
            : _controller.ControlsAdminApps
                ? _controller.HelperConnected
                    ? "On. Paired devices can answer administrator prompts, unlock this PC at its lock screen, and use apps such as Task Manager. Programs running as you could also answer administrator prompts through it."
                    : "On, but Casement Host Service isn't reachable yet. It starts with Windows; if this stays, turn the setting off and on again."
                : AppController.IsElevated
                    ? "This copy was started as administrator. Quit Casement Host and reopen it normally to stop administrator access."
                    : "Lets paired devices answer administrator prompts, unlock this PC at its lock screen, and use apps such as Task Manager. Windows asks once, to install Casement Host Service.";
        UpdateLiveMicSelection();
        UpdateUpdates();
        _updating = false;
    }

    private void PopulateLiveMicEndpoints()
    {
        _liveMicLoaded = true;
        var wasUpdating = _updating;
        _updating = true;
        var saved = _controller?.LiveMicDeviceId;
        var options = new List<LiveMicOption> { new(null, "Off") };
        foreach (var endpoint in WasapiLiveMicOutput.ListRenderEndpoints())
            options.Add(new LiveMicOption(endpoint.Id, endpoint.LooksVirtual ? $"{endpoint.Name} (Virtual)" : endpoint.Name));
        if (!string.IsNullOrWhiteSpace(saved) && options.All(o => !string.Equals(o.Id, saved, StringComparison.OrdinalIgnoreCase)))
            options.Add(new LiveMicOption(saved, "Unavailable device"));
        LiveMicCombo.ItemsSource = options;
        var enabled = _controller?.Runtime is { Options.Synthetic: false };
        LiveMicCombo.IsEnabled = enabled;
        RefreshLiveMicButton.IsEnabled = enabled;
        LiveMicCombo.SelectedItem = options.FirstOrDefault(o => string.Equals(o.Id, saved, StringComparison.OrdinalIgnoreCase)) ?? options[0];
        _updating = wasUpdating;
    }

    private void UpdateLiveMicSelection()
    {
        if (!_liveMicLoaded) return;
        var enabled = _controller?.Runtime is { Options.Synthetic: false };
        LiveMicCombo.IsEnabled = enabled;
        RefreshLiveMicButton.IsEnabled = enabled;
        if (LiveMicCombo.ItemsSource is IReadOnlyList<LiveMicOption> options)
        {
            var saved = _controller?.LiveMicDeviceId;
            var match = options.FirstOrDefault(o => string.Equals(o.Id, saved, StringComparison.OrdinalIgnoreCase)) ?? options[0];
            if (!Equals(LiveMicCombo.SelectedItem, match)) LiveMicCombo.SelectedItem = match;
        }
    }

    private void OnRefreshLiveMic(object sender, RoutedEventArgs e) => PopulateLiveMicEndpoints();

    private void OnLiveMicSelectionChanged(object sender, SelectionChangedEventArgs e)
    {
        if (_updating || LiveMicCombo.SelectedItem is not LiveMicOption option) return;
        _controller?.SetLiveMicDeviceId(option.Id);
    }

    private void UpdateUpdates()
    {
        if (_controller?.Updater is not { } updater)
        {
            UpdatesSection.Visibility = Visibility.Collapsed;
            return;
        }
        UpdatesSection.Visibility = Visibility.Visible;
        var status = updater.Status;
        var automatic = _controller.InstallsUpdatesAutomatically;
        var row = UpdateRow.For(status, automatic, _controller.Runtime?.Settings.Current.LastUpdateCheck, DateTimeOffset.Now);
        UpdateCard.Header = $"Casement Host {AppController.VersionNumber}";
        UpdateCard.Description = row.Description;
        AutoUpdateSwitch.IsOn = automatic;

        var downloading = status.Stage == UpdateStage.Downloading;
        var working = downloading || status.Stage == UpdateStage.Checking;
        UpdateProgress.Visibility = working ? Visibility.Visible : Visibility.Collapsed;
        UpdateProgress.IsActive = working;
        UpdateProgress.IsIndeterminate = !downloading;
        UpdateProgress.Value = status.Fraction * 100;

        WhatsNewLink.Visibility = status.NotesUrl is not null && status.Stage is UpdateStage.Ready or UpdateStage.ManualOnly
            ? Visibility.Visible : Visibility.Collapsed;
        UpdateButton.Visibility = row.Action == UpdateRowAction.None ? Visibility.Collapsed : Visibility.Visible;
        UpdateButton.Content = row.ActionLabel;
        // One prominent thing on the page at a time: only a restart that's waiting earns the accent.
        UpdateButton.Style = UiHelpers.Resource<Style>(row.Action == UpdateRowAction.Restart ? "AccentButtonStyle" : "DefaultButtonStyle");
    }

    private async void OnUpdateButton(object sender, RoutedEventArgs e)
    {
        if (_controller?.Updater is not { } updater) return;
        var row = UpdateRow.For(updater.Status, _controller.InstallsUpdatesAutomatically, null, DateTimeOffset.Now);
        switch (row.Action)
        {
            case UpdateRowAction.Check or UpdateRowAction.TryAgain:
                await _controller.CheckForUpdatesAsync();
                break;
            case UpdateRowAction.Download:
                OnWhatsNew(sender, e);
                break;
            case UpdateRowAction.Restart:
                var connected = _controller.Sessions.Count;
                var moving = _controller.Transfers.Items.Count(t => t.IsActive);
                if (connected > 0 || moving > 0)
                {
                    var confirm = new ContentDialog
                    {
                        XamlRoot = XamlRoot,
                        Title = "Restart to update?",
                        Content = moving > 0
                            ? "Connected devices will drop until Casement Host is back, and files still moving will pause."
                            : "Connected devices will drop until Casement Host is back, which takes a few seconds.",
                        PrimaryButtonText = "Restart",
                        CloseButtonText = "Not now",
                        DefaultButton = ContentDialogButton.Close,
                    };
                    if (await confirm.ShowAsync() != ContentDialogResult.Primary) return;
                }
                await _controller.InstallUpdateNowAsync();
                break;
        }
    }

    private async void OnWhatsNew(object sender, RoutedEventArgs e)
    {
        if (_controller?.Updater?.Status.NotesUrl is { } url) await global::Windows.System.Launcher.LaunchUriAsync(new Uri(url));
    }

    private void OnAutoUpdateToggled(object sender, RoutedEventArgs e)
    {
        if (_updating) return;
        _controller?.SetInstallsUpdatesAutomatically(AutoUpdateSwitch.IsOn);
    }

    private void UpdateAddress()
    {
        var port = _controller?.Runtime?.ListenerOptions.Port ?? Protocol.VantageProtocol.DefaultPort;
        var tailnet = _controller?.Tailnet;
        if (tailnet is { IsRunning: true, PrimaryAddress: { } address })
        {
            AddressText.Text = tailnet.DnsName is { } dns ? $"{dns} · {address} · port {port}" : $"{address} · port {port}";
            CopyAddressButton.Visibility = Visibility.Visible;
        }
        else
        {
            AddressText.Text = tailnet is not null
                ? $"Tailscale is {tailnet.BackendState.ToLowerInvariant()}. Casement only connects over Tailscale, so open it and sign in."
                : "Tailscale wasn't found. Install it on this PC and sign in with the same account as your devices.";
            CopyAddressButton.Visibility = Visibility.Collapsed;
        }
    }

    private void OnPair(object sender, RoutedEventArgs e) => _controller?.ShowPairingCode();

    private void OnCopyAddress(object sender, RoutedEventArgs e)
    {
        if (_controller?.Tailnet is { } tailnet && (tailnet.DnsName ?? tailnet.PrimaryAddress) is { } address)
            UiHelpers.Copy(address, CopyAddressButton);
    }

    private void OnStartAtLoginToggled(object sender, RoutedEventArgs e)
    {
        if (_updating) return;
        try
        {
            StartAtLogin.SetEnabled(AppController.ExecutablePath, StartAtLoginSwitch.IsOn);
            _controller?.Runtime?.Settings.Update(s => s with { StartAtLoginSettled = true });
        }
        catch (Exception ex) when (ex is UnauthorizedAccessException or System.Security.SecurityException or IOException)
        {
            _updating = true;
            StartAtLoginSwitch.IsOn = !StartAtLoginSwitch.IsOn;
            _updating = false;
            StartAtLoginCard.Description = $"Windows wouldn't change the startup entry: {ex.Message}";
        }
    }

    private void OnTrayIconToggled(object sender, RoutedEventArgs e)
    {
        if (_updating) return;
        if (TrayIconVisibility.SetShown(AppController.ExecutablePath, TrayIconSwitch.IsOn)) return;
        _updating = true;
        TrayIconSwitch.IsOn = !TrayIconSwitch.IsOn;
        _updating = false;
        TrayIconCard.Description = "Windows wouldn't change it here. Drag the icon onto the taskbar, or choose it under Settings › Personalization › Taskbar › Other system tray icons.";
    }

    private void OnRestartGuardToggled(object sender, RoutedEventArgs e)
    {
        if (_updating) return;
        _controller?.SetAsksBeforeRestart(RestartGuardSwitch.IsOn);
    }

    private async void OnAdminToggled(object sender, RoutedEventArgs e)
    {
        if (_updating || _controller is null) return;
        var on = AdminSwitch.IsOn;
        _adminBusy = true;
        AdminSwitch.IsEnabled = false;
        try
        {
            if (!on && _controller.UsesLegacyAdminTask && AppController.IsElevated)
            {
                var confirm = new ContentDialog
                {
                    XamlRoot = XamlRoot,
                    Title = "Turn off administrator access?",
                    Content = "The elevated launch task will be removed and Casement Host will close to release its administrator rights. Connected devices will disconnect and file transfers will pause. Reopen Casement Host from Start to run without administrator rights.",
                    PrimaryButtonText = "Turn off and close",
                    CloseButtonText = "Cancel",
                    DefaultButton = ContentDialogButton.Close,
                };
                if (await confirm.ShowAsync() != ContentDialogResult.Primary)
                {
                    _updating = true;
                    AdminSwitch.IsOn = true;
                    _updating = false;
                    return;
                }
            }
            if (!await _controller.SetControlsAdminAppsAsync(on))
            {
                _updating = true;
                AdminSwitch.IsOn = !on;
                _updating = false;
                AdminFeedback.Severity = InfoBarSeverity.Error;
                AdminFeedback.Message = on
                    ? "Casement Host Service wasn't installed. Try again and accept the Windows permission prompt."
                    : "Casement Host Service wasn't removed. Try again and accept the Windows permission prompt.";
                AdminFeedback.Visibility = Visibility.Visible;
                AdminFeedback.IsOpen = true;
            }
            else if (!on && !AppController.IsElevated)
            {
                AdminFeedback.Severity = InfoBarSeverity.Success;
                AdminFeedback.Message = "Administrator access is off. Casement Host Service has been removed.";
                AdminFeedback.Visibility = Visibility.Visible;
                AdminFeedback.IsOpen = true;
            }
        }
        finally
        {
            _adminBusy = false;
            AdminSwitch.IsEnabled = true;
            Update();
        }
    }
}
