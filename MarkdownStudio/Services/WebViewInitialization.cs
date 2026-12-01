using Microsoft.UI.Xaml.Controls;
using Microsoft.Web.WebView2.Core;

namespace MarkdownStudio.Services;

internal static class WebViewInitialization
{
    private static Task<CoreWebView2Environment>? _standaloneEnvironment;

    // Startup and all four WebView controls share this environment on the UI thread.
    internal static Task<CoreWebView2Environment> PrepareStandaloneAsync() =>
        _standaloneEnvironment ??= CreateStandaloneEnvironmentAsync();

    internal static async Task EnsureAsync(WebView2 view)
    {
        if (!AppStorage.IsStandalone)
        {
            await view.EnsureCoreWebView2Async();
            return;
        }

        var environment = await PrepareStandaloneAsync();
        await view.EnsureCoreWebView2Async(environment);
    }

    private static async Task<CoreWebView2Environment> CreateStandaloneEnvironmentAsync()
    {
        const string redirectMessage =
            "Markdown Studio needs its own WebView2 data folder. Remove the WEBVIEW2_USER_DATA_FOLDER override for this launch, " +
            "or ask your administrator to check the WebView2 UserDataFolder policy. Then restart Markdown Studio.";

        var profile = Path.Combine(AppStorage.LocalFolder, "WebView2");
        var overridePath = Environment.GetEnvironmentVariable("WEBVIEW2_USER_DATA_FOLDER");
        if (!string.IsNullOrEmpty(overridePath) && !UsesProfile(overridePath, profile))
            throw new InvalidOperationException(redirectMessage);

        CoreWebView2Environment environment;
        try
        {
            Directory.CreateDirectory(profile);
            // The folder may already exist but be read-only for the current user.
            using (new FileStream(Path.Combine(profile, $"{Guid.NewGuid():N}.tmp"),
                FileMode.CreateNew, FileAccess.Write, FileShare.None, 1, FileOptions.DeleteOnClose))
            {
            }

            environment = await CoreWebView2Environment.CreateWithOptionsAsync(null, profile, null);
        }
        catch (Exception ex)
        {
            throw new InvalidOperationException(
                "Install or repair Microsoft Edge WebView2 Evergreen Runtime and make sure your Windows account " +
                "can write to its local application data folder. Then restart Markdown Studio.", ex);
        }

        // A policy can redirect the profile even without an environment override.
        if (!UsesProfile(environment.UserDataFolder, profile))
            throw new InvalidOperationException(redirectMessage);

        return environment;
    }

    private static bool UsesProfile(string path, string profile) =>
        string.Equals(Path.TrimEndingDirectorySeparator(path), profile, StringComparison.OrdinalIgnoreCase);
}
