using System.Diagnostics;
using MarkdownStudio.Services;
using Microsoft.UI.Xaml;

namespace MarkdownStudio;

public partial class App : Application
{
    private readonly ActivationCoordinator _activation;
    private MainWindow? _window;
    private bool _startingStandalone;

    internal bool StartupFailed { get; private set; }

    internal App(ActivationCoordinator activation)
    {
        _activation = activation;
        InitializeComponent();
        UnhandledException += (_, e) =>
        {
            System.Diagnostics.Debug.WriteLine($"Unhandled: {e.Exception}");
            e.Handled = true;
        };
    }

    protected override void OnLaunched(LaunchActivatedEventArgs args)
    {
        if (AppStorage.IsStandalone && _window is null)
        {
            if (!_startingStandalone)
            {
                _startingStandalone = true;
                _ = LaunchStandaloneAsync();
            }
            return;
        }

        ShowMainWindow();
    }

    private async Task LaunchStandaloneAsync()
    {
        try
        {
            await WebViewInitialization.PrepareStandaloneAsync();
            ShowMainWindow();
        }
        catch (Exception ex)
        {
            StartupFailed = true;
            Trace.TraceError($"Markdown Studio standalone startup failed: {ex}");
            Program.ShowInteractiveError($"Markdown Studio couldn't start.\n\n{ex.Message}");
            Exit();
        }
    }

    private void ShowMainWindow()
    {
        _window ??= new MainWindow(_activation);
        _window.Activate();
    }
}
