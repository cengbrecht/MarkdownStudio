using Microsoft.UI.Xaml;

namespace MarkdownStudio;

public partial class App : Application
{
    private readonly ActivationCoordinator _activation;
    private MainWindow? _window;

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
        _window ??= new MainWindow(_activation);
        _window.Activate();
    }
}
