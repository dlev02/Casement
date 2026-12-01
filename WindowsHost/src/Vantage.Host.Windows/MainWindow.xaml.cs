using System.Runtime.InteropServices;
using Microsoft.UI.Windowing;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Media;
using Vantage.Host.Windows.App.Pages;
using WinRT.Interop;

namespace Vantage.Host.Windows.App;

/// <summary>
/// The settings window: Mica, content in the title bar, a NavigationView with General, Devices,
/// Files, Display and About. Closing it only hides it; the host keeps running in the tray.
/// </summary>
public sealed partial class MainWindow : Window
{
    private const int DefaultWidth = 1000;
    private const int DefaultHeight = 720;
    private const int MinimumWidth = 560;
    private const int MinimumHeight = 480;

    private readonly AppController _controller;
    private bool _closingForQuit;

    /// <param name="controller">The app.</param>
    public MainWindow(AppController controller)
    {
        _controller = controller;
        InitializeComponent();

        ExtendsContentIntoTitleBar = true;
        SetTitleBar(AppTitleBar);
        AppWindow.TitleBar.PreferredHeightOption = TitleBarHeightOption.Tall;
        var icon = Path.Combine(AppContext.BaseDirectory, "Assets", "Vantage.ico");
        if (File.Exists(icon)) AppWindow.SetIcon(icon);

        var scale = GetDpiForWindow(WindowNative.GetWindowHandle(this)) / 96.0;
        AppWindow.Resize(new global::Windows.Graphics.SizeInt32((int)(DefaultWidth * scale), (int)(DefaultHeight * scale)));
        // Below this a row's text and its control no longer fit side by side, even stacked.
        if (AppWindow.Presenter is OverlappedPresenter presenter)
        {
            presenter.PreferredMinimumWidth = (int)(MinimumWidth * scale);
            presenter.PreferredMinimumHeight = (int)(MinimumHeight * scale);
        }
        AppWindow.Closing += OnClosing;
        NavView.AddHandler(UIElement.PointerWheelChangedEvent, new PointerEventHandler(OnUnusedWheel), handledEventsToo: false);
    }

    /// <summary>
    /// A wheel nothing in the window used scrolls the page. Windows sends the wheel to whatever is
    /// under the pointer, and a device's two-finger scroll leaves the pointer where it was: after
    /// a tap on a page's name that's the navigation pane, which can't scroll, so the page didn't
    /// move. A scroller that can move (the page, or a pane too long for the window) takes the wheel
    /// first and marks it handled, so this only sees wheels that would otherwise do nothing.
    /// </summary>
    private void OnUnusedWheel(object sender, PointerRoutedEventArgs e)
    {
        if (PageScroller(ContentFrame.Content as DependencyObject) is not { } scroller) return;
        var wheel = e.GetCurrentPoint(scroller).Properties;
        if (wheel.IsHorizontalMouseWheel || wheel.MouseWheelDelta == 0) return;
        // Half the page per notch: what the page's own scroller does with a notch on the test PC.
        var offset = scroller.VerticalOffset - wheel.MouseWheelDelta / 120.0 * scroller.ViewportHeight / 2;
        scroller.ChangeView(null, Math.Clamp(offset, 0, scroller.ScrollableHeight), null, disableAnimation: true);
        e.Handled = true;
    }

    /// <summary>The first scroller in the page that has somewhere to go (the page's own column).</summary>
    private static ScrollViewer? PageScroller(DependencyObject? element)
    {
        if (element is null) return null;
        if (element is ScrollViewer { ScrollableHeight: > 0 } scroller) return scroller;
        for (var i = 0; i < VisualTreeHelper.GetChildrenCount(element); i++)
        {
            if (PageScroller(VisualTreeHelper.GetChild(element, i)) is { } found) return found;
        }
        return null;
    }

#if DEBUG
    /// <summary>Sets the help query for a repeatable UI capture.</summary>
    public void SearchHelpForPreview(string query)
    {
        if (ContentFrame.Content is HelpPage help) help.SearchForPreview(query);
    }

    /// <summary><c>--window-size</c>: a size in DIPs, to check narrow layouts.</summary>
    public void ResizeForPreview(int width, int height)
    {
        var scale = GetDpiForWindow(WindowNative.GetWindowHandle(this)) / 96.0;
        AppWindow.Resize(new global::Windows.Graphics.SizeInt32((int)(width * scale), (int)(height * scale)));
    }

    /// <summary><c>--pane-closed</c>: the title bar's menu button, pressed.</summary>
    public void ClosePaneForPreview() => NavView.IsPaneOpen = false;
#endif

    /// <summary>Shows the window (bringing it to the front) on <paramref name="page"/>, or where it was.</summary>
    public void ShowAndActivate(string? page)
    {
        AppWindow.Show();
        Activate();
        if (page is not null || ContentFrame.Content is null) Select(page ?? "general");
    }

    /// <summary>Lets the window really close (Quit).</summary>
    public void CloseForQuit()
    {
        _closingForQuit = true;
        Close();
    }

    private void OnClosing(AppWindow sender, AppWindowClosingEventArgs args)
    {
        if (_closingForQuit) return;
        args.Cancel = true;
        sender.Hide();
        _controller.OnWindowHidden();
    }

    private void Select(string tag)
    {
        foreach (var item in NavView.MenuItems.Concat(NavView.FooterMenuItems).OfType<NavigationViewItem>())
        {
            if (item.Tag as string == tag)
            {
                NavView.SelectedItem = item;
                return;
            }
        }
    }

    private void OnSelectionChanged(NavigationView sender, NavigationViewSelectionChangedEventArgs args)
    {
        if (args.SelectedItem is not NavigationViewItem item) return;
        var page = (item.Tag as string) switch
        {
            "devices" => typeof(DevicesPage),
            "files" => typeof(FilesPage),
            "display" => typeof(DisplayPage),
            "about" => typeof(AboutPage),
            "help" => typeof(HelpPage),
            _ => typeof(GeneralPage),
        };
        if (ContentFrame.CurrentSourcePageType != page) ContentFrame.Navigate(page, _controller);
    }

    private void OnPaneToggleRequested(TitleBar sender, object args) => NavView.IsPaneOpen = !NavView.IsPaneOpen;

    [DllImport("user32.dll", ExactSpelling = true)]
    private static extern uint GetDpiForWindow(nint hwnd);
}
