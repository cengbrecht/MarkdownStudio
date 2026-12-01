using Microsoft.UI.Xaml.Controls;
using Microsoft.Web.WebView2.Core;

namespace MarkdownStudio.Services;

internal static class WebViewInitialization
{
    private static Task<CoreWebView2Environment>? _standaloneEnvironment;

    internal static async Task EnsureAsync(WebView2 view)
    {
        if (!AppStorage.IsStandalone)
        {
            await view.EnsureCoreWebView2Async();
            return;
        }

        // All these controls initialize on the app's UI thread.
        var environment = await (_standaloneEnvironment ??= CreateStandaloneEnvironmentAsync());
        await view.EnsureCoreWebView2Async(environment);
    }

    private static async Task<CoreWebView2Environment> CreateStandaloneEnvironmentAsync()
    {
        var profile = Path.Combine(AppStorage.LocalFolder, "WebView2");
        var environment = await CoreWebView2Environment.CreateWithOptionsAsync(null, profile, null);

        // WebView2 policies and environment variables can redirect a requested profile.
        if (!string.Equals(Path.TrimEndingDirectorySeparator(environment.UserDataFolder), profile,
            StringComparison.OrdinalIgnoreCase))
        {
            throw new InvalidOperationException("WebView2 redirected the Markdown Studio standalone profile.");
        }

        return environment;
    }
}
