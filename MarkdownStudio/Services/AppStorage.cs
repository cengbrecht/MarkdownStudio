using System.Diagnostics;
using System.Diagnostics.CodeAnalysis;
using System.Text.Json;
using Windows.Storage;

namespace MarkdownStudio.Services;

internal static class AppStorage
{
#if MARKDOWNSTUDIO_STANDALONE
    internal static bool IsStandalone => true;
#else
    internal static bool IsStandalone => false;
#endif

    private static readonly Lazy<string> StandaloneFolder = new(() =>
    {
        var localAppData = Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData);
        if (string.IsNullOrEmpty(localAppData))
            throw new InvalidOperationException("The current account has no local application data folder.");

        return Path.Combine(localAppData, "MarkdownStudio", "Standalone");
    });

    internal static string LocalFolder =>
        IsStandalone ? StandaloneFolder.Value : ApplicationData.Current.LocalFolder.Path;

    internal static bool TryGetValue<T>(string key, [MaybeNullWhen(false)] out T value)
    {
        if (!IsStandalone)
        {
            if (ApplicationData.Current.LocalSettings.Values.TryGetValue(key, out var stored) && stored is T setting)
            {
                value = setting;
                return true;
            }
        }
        else
        {
            try
            {
                using var file = new FileStream(GetSettingPath(key), FileMode.Open, FileAccess.Read,
                    FileShare.Read | FileShare.Delete);
                if (JsonSerializer.Deserialize<T>(file) is T setting)
                {
                    value = setting;
                    return true;
                }
            }
            catch (Exception ex) when (ex is FileNotFoundException or DirectoryNotFoundException)
            {
                // A new profile has no saved value yet.
            }
            catch (Exception ex) when (ex is IOException or UnauthorizedAccessException or JsonException)
            {
                Debug.WriteLine($"Could not read setting '{key}': {ex.Message}");
            }
        }

        value = default;
        return false;
    }

    internal static void SetValue<T>(string key, T value) where T : notnull
    {
        if (!IsStandalone)
        {
            ApplicationData.Current.LocalSettings.Values[key] = value;
            return;
        }

        // One file per key keeps simultaneous edits to different settings independent.
        var path = GetSettingPath(key);
        Directory.CreateDirectory(Path.GetDirectoryName(path)!);
        var temporaryPath = $"{path}.{Guid.NewGuid():N}.tmp";

        try
        {
            File.WriteAllBytes(temporaryPath, JsonSerializer.SerializeToUtf8Bytes(value));
            File.Move(temporaryPath, path, overwrite: true);
        }
        finally
        {
            try { File.Delete(temporaryPath); }
            catch (Exception ex) when (ex is IOException or UnauthorizedAccessException)
            {
                Debug.WriteLine($"Could not remove a temporary setting file: {ex.Message}");
            }
        }
    }

    private static string GetSettingPath(string key) =>
        Path.Combine(StandaloneFolder.Value, "Settings", $"{key}.json");
}
