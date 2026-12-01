using System;
using MarkdownStudio.Models;

namespace MarkdownStudio.Services;

public sealed class EditorPreferencesService
{
    // Editor keys
    private const string FontPresetKey     = "editor.fontPreset.v1";
    private const string FontSizeKey       = "editor.fontSize.v1";
    private const string TabSizeKey        = "editor.tabSize.v1";
    private const string ShowWhitespaceKey = "editor.showWhitespace.v1";

    // Preview keys
    private const string PreviewFontKey       = "preview.fontPreset.v1";
    private const string PreviewSizeKey       = "preview.fontSize.v1";
    private const string PreviewLineHeightKey = "preview.lineHeight.v1";
    private const string PreviewWidthKey      = "preview.width.v1";
    private const string PreviewHeadingKey    = "preview.headingStyle.v1";

    private readonly EditorPreferences _prefs;

    public event Action<EditorPreferences>? Changed;

    public EditorPreferencesService()
    {
        _prefs = Load();
    }

    public EditorPreferences Preferences => _prefs;

    private static EditorPreferences Load()
    {
        var prefs = new EditorPreferences();

        if (AppStorage.TryGetValue<string>(FontPresetKey, out var fontId) && !string.IsNullOrEmpty(fontId))
            prefs.FontPresetId = fontId;
        if (AppStorage.TryGetValue<int>(FontSizeKey, out var size) && size > 0)
            prefs.FontSize = Clamp(size, 10, 28);
        if (AppStorage.TryGetValue<int>(TabSizeKey, out var tab) && tab > 0)
            prefs.TabSize = Clamp(tab, 1, 8);
        if (AppStorage.TryGetValue<bool>(ShowWhitespaceKey, out var showWhitespace))
            prefs.ShowWhitespace = showWhitespace;

        if (AppStorage.TryGetValue<string>(PreviewFontKey, out var previewFontId) && !string.IsNullOrEmpty(previewFontId))
            prefs.PreviewFontPresetId = previewFontId;
        if (AppStorage.TryGetValue<int>(PreviewSizeKey, out var previewSize) && previewSize > 0)
            prefs.PreviewFontSize = Clamp(previewSize, 13, 22);
        if (AppStorage.TryGetValue<double>(PreviewLineHeightKey, out var lineHeight) && lineHeight > 0)
            prefs.PreviewLineHeight = ClampD(lineHeight, 1.3, 2.2);
        if (AppStorage.TryGetValue<string>(PreviewWidthKey, out var widthId) && !string.IsNullOrEmpty(widthId))
            prefs.PreviewWidthId = widthId;
        if (AppStorage.TryGetValue<string>(PreviewHeadingKey, out var headingId) && !string.IsNullOrEmpty(headingId))
            prefs.PreviewHeadingId = headingId;

        return prefs;
    }

    // -------- Editor setters --------

    public void SetFontPreset(string id)
    {
        if (_prefs.FontPresetId == id) return;
        _prefs.FontPresetId = id;
        AppStorage.SetValue(FontPresetKey, id);
        Changed?.Invoke(_prefs);
    }

    public void SetFontSize(int size)
    {
        size = Clamp(size, 10, 28);
        if (_prefs.FontSize == size) return;
        _prefs.FontSize = size;
        AppStorage.SetValue(FontSizeKey, size);
        Changed?.Invoke(_prefs);
    }

    public void SetTabSize(int tab)
    {
        tab = Clamp(tab, 1, 8);
        if (_prefs.TabSize == tab) return;
        _prefs.TabSize = tab;
        AppStorage.SetValue(TabSizeKey, tab);
        Changed?.Invoke(_prefs);
    }

    public void SetShowWhitespace(bool show)
    {
        if (_prefs.ShowWhitespace == show) return;
        _prefs.ShowWhitespace = show;
        AppStorage.SetValue(ShowWhitespaceKey, show);
        Changed?.Invoke(_prefs);
    }

    // -------- Preview setters --------

    public void SetPreviewFontPreset(string id)
    {
        if (_prefs.PreviewFontPresetId == id) return;
        _prefs.PreviewFontPresetId = id;
        AppStorage.SetValue(PreviewFontKey, id);
        Changed?.Invoke(_prefs);
    }

    public void SetPreviewFontSize(int size)
    {
        size = Clamp(size, 13, 22);
        if (_prefs.PreviewFontSize == size) return;
        _prefs.PreviewFontSize = size;
        AppStorage.SetValue(PreviewSizeKey, size);
        Changed?.Invoke(_prefs);
    }

    public void SetPreviewLineHeight(double lh)
    {
        lh = ClampD(lh, 1.3, 2.2);
        if (Math.Abs(_prefs.PreviewLineHeight - lh) < 0.001) return;
        _prefs.PreviewLineHeight = lh;
        AppStorage.SetValue(PreviewLineHeightKey, lh);
        Changed?.Invoke(_prefs);
    }

    public void SetPreviewWidth(string id)
    {
        if (_prefs.PreviewWidthId == id) return;
        _prefs.PreviewWidthId = id;
        AppStorage.SetValue(PreviewWidthKey, id);
        Changed?.Invoke(_prefs);
    }

    public void SetPreviewHeadingStyle(string id)
    {
        if (_prefs.PreviewHeadingId == id) return;
        _prefs.PreviewHeadingId = id;
        AppStorage.SetValue(PreviewHeadingKey, id);
        Changed?.Invoke(_prefs);
    }

    private static int    Clamp (int    v, int    lo, int    hi) => v < lo ? lo : (v > hi ? hi : v);
    private static double ClampD(double v, double lo, double hi) => v < lo ? lo : (v > hi ? hi : v);
}
