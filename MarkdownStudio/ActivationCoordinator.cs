using System.Diagnostics;
using System.IO;
using System.Runtime.InteropServices;
using System.Security.Cryptography;
using System.Security.Principal;
using System.Text;
using MarkdownStudio.Services;
using Microsoft.Web.WebView2.Core;
using Microsoft.Windows.AppLifecycle;
using Windows.ApplicationModel.Activation;
using Windows.ApplicationModel.DataTransfer;
using Windows.Storage;

namespace MarkdownStudio;

internal sealed class ActivationCoordinator : IDisposable
{
    private const string PrimaryKey = "MarkdownStudio.Primary";
    private static readonly TimeSpan TransitionWait = TimeSpan.FromSeconds(12);

    private readonly AppInstance _current = AppInstance.GetCurrent();
    private readonly Mutex _transition = new(false, GetTransitionName());
    private readonly object _queueGate = new();
    private readonly Queue<Task<Request>> _pending = new();
    private MainWindow? _window;
    private bool _primary;
    private bool _paused;
    private bool _draining;
    private bool _closing;

    private sealed record Request(IReadOnlyList<string> Paths, string? Warning);

    internal bool BecomePrimaryOrForward()
    {
        var arguments = _current.GetActivatedEventArgs();
        var cold = ReadRequest(arguments);
        if (cold.Paths.Count != 0 || cold.Warning is not null)
            Enqueue(cold);
        _current.Activated += OnActivated;

        if (!AcquireTransition(TransitionWait))
            throw new TimeoutException("Timed out waiting to open Markdown Studio.");

        try
        {
            // A process can disappear between key lookup and delivery. Only
            // retry when the old target can no longer handle the request.
            for (var attempt = 0; attempt < 3; attempt++)
            {
                var owner = AppInstance.FindOrRegisterForKey(PrimaryKey);
                if (owner is null)
                    continue;

                if (owner.IsCurrent)
                {
                    _primary = true;
                    return true;
                }

                try
                {
                    Program.ForwardActivation(owner, arguments);
                    return false;
                }
                catch (Exception ex) when ((ex is COMException or TimeoutException) && HasExited(owner.ProcessId))
                {
                    Trace.TraceWarning($"Markdown Studio activation owner exited during redirection: {ex.Message}");
                }
            }

            throw new InvalidOperationException("No Markdown Studio instance could accept activation.");
        }
        finally
        {
            _transition.ReleaseMutex();
        }
    }

    internal void SetWindowReady(MainWindow window)
    {
        lock (_queueGate)
        {
            _window = window;
            ScheduleDrain();
        }
    }

    internal bool Pause()
    {
        lock (_queueGate)
        {
            _paused = true;
            return _draining || _pending.Count != 0;
        }
    }

    internal void Resume()
    {
        lock (_queueGate)
        {
            _paused = false;
            ScheduleDrain();
        }
    }

    internal bool TryCommitClose()
    {
        // The SDK acknowledges delivery after Activated returns. Keep the key
        // and the window if any sender may still have this owner's address.
        if (!AcquireTransition(TimeSpan.Zero))
            return false;

        lock (_queueGate)
        {
            if (!_draining && _pending.Count == 0)
            {
                _closing = true;
                // Keep the mutex through the end of Application.Start. A new
                // starter then sees the released SDK key after this UI exits.
                return true;
            }
        }

        _transition.ReleaseMutex();
        return false;
    }

    internal void CancelCommittedClose()
    {
        lock (_queueGate)
            _closing = false;
        _transition.ReleaseMutex();
    }

    private void OnActivated(object? sender, AppActivationArguments arguments) => Enqueue(ReadRequest(arguments));

    internal Task EnqueueDroppedFilesAsync(DataPackageView data)
    {
        // Reserve a queue entry before the asynchronous storage lookup can yield
        // control to the window's close flow.
        var request = ReadDroppedFilesAsync(data);
        Enqueue(request);
        return request;
    }

    internal void EnqueueDroppedFiles(IEnumerable<object> items) => Enqueue(ReadFiles(items));

    private void Enqueue(Request request) => Enqueue(Task.FromResult(request));

    private void Enqueue(Task<Request> request)
    {
        // Never take the transition mutex in this callback. The sender holds
        // it until the SDK has finished dispatching this exact request.
        lock (_queueGate)
        {
            _pending.Enqueue(request);
            ScheduleDrain();
        }
    }

    // Called with _queueGate held. DispatcherQueue callbacks themselves are
    // serial, but one drain must also own the queue across asynchronous reads.
    private void ScheduleDrain()
    {
        if (_window is null || _paused || _draining || _closing || _pending.Count == 0)
            return;

        var window = _window;
        _draining = window.DispatcherQueue.TryEnqueue(() => _ = DrainAsync(window));
        if (!_draining)
            Trace.TraceError("The Markdown Studio window could not receive a queued activation.");
    }

    private async Task DrainAsync(MainWindow window)
    {
        while (true)
        {
            Task<Request> queued;
            lock (_queueGate)
            {
                if (_paused || _closing || !_pending.TryDequeue(out queued!))
                {
                    _draining = false;
                    return;
                }
            }

            try
            {
                var request = await queued;
                await window.OpenActivationAsync(request.Paths, request.Warning);
            }
            catch (Exception ex)
            {
                Trace.TraceError($"Markdown Studio could not process an activation: {ex}");
            }
        }
    }

    private static Request ReadRequest(AppActivationArguments arguments)
    {
        try
        {
            if (arguments.Kind == ExtendedActivationKind.File && arguments.Data is IFileActivatedEventArgs files)
                return ReadFiles(files.Files);

            if (AppStorage.IsStandalone && arguments.Kind == ExtendedActivationKind.Launch &&
                arguments.Data is ILaunchActivatedEventArgs launch)
            {
                var paths = new List<string>();
                var warning = ReadStandaloneLaunchPaths(launch.Arguments, paths);
                return new Request(paths, warning);
            }

            return new Request(Array.Empty<string>(), null);
        }
        catch (Exception ex)
        {
            Trace.TraceWarning($"Markdown Studio could not read a file activation: {ex.Message}");
            return new Request(Array.Empty<string>(), UnsupportedFileWarning(null));
        }
    }

    private static async Task<Request> ReadDroppedFilesAsync(DataPackageView data)
    {
        try
        {
            return ReadFiles(await data.GetStorageItemsAsync());
        }
        catch (Exception ex)
        {
            Trace.TraceWarning($"Markdown Studio could not read dropped files: {ex.Message}");
            return new Request(Array.Empty<string>(), UnsupportedFileWarning(null));
        }
    }

    private static Request ReadFiles(IEnumerable<object> items)
    {
        var paths = new List<string>();
        string? warning = null;
        try
        {
            foreach (var item in items)
            {
                var path = item switch
                {
                    StorageFile file => file.Path,
                    CoreWebView2File file => file.Path,
                    _ => null,
                };
                if (path is not null && IsSupportedFile(path))
                    paths.Add(path);
                else
                {
                    var fileName = item is IStorageItem storageItem ? storageItem.Name : Path.GetFileName(path);
                    warning = UnsupportedFileWarning(fileName, warning);
                }
            }
        }
        catch (Exception ex)
        {
            Trace.TraceWarning($"Markdown Studio could not read the supplied file objects: {ex.Message}");
            warning ??= UnsupportedFileWarning(null);
        }

        return new Request(paths, warning);
    }

    private static string UnsupportedFileWarning(string? fileName, string? previousWarning = null) =>
        string.IsNullOrEmpty(fileName)
            ? previousWarning ?? "Couldn't open an unsupported file."
            : $"Couldn't open {fileName}: unsupported file type.";

    private static string? ReadStandaloneLaunchPaths(string commandLine, List<string> paths)
    {
        if (string.IsNullOrWhiteSpace(commandLine))
            return null;

        // The unpackaged SDK launch payload preserves the sender's command
        // line. Parse it using Windows quoting rules instead of splitting on
        // spaces or reading the receiving process's command line.
        var arguments = CommandLineToArgvW(commandLine.TrimStart(), out var count);
        if (arguments == nint.Zero)
            return UnsupportedFileWarning(null);

        string? warning = null;
        try
        {
            for (var index = 0; index < count; index++)
            {
                var argument = Marshal.PtrToStringUni(Marshal.ReadIntPtr(arguments, index * nint.Size)) ?? "";
                if (index == 0 && IsOwnExecutableArgument(argument))
                    continue;

                // The original working directory is not in the activation
                // payload, so cold and forwarded launches both use absolute paths.
                if (IsSupportedFile(argument))
                    paths.Add(argument);
                else
                {
                    var fileName = Path.IsPathFullyQualified(argument) ? Path.GetFileName(argument) : null;
                    warning = UnsupportedFileWarning(fileName, warning);
                }
            }
        }
        finally
        {
            _ = LocalFree(arguments);
        }

        return warning;
    }

    private static bool IsOwnExecutableArgument(string argument)
    {
        if (Environment.ProcessPath is not { } executable)
            return false;

        var name = Path.GetFileName(argument);
        var executableName = Path.GetFileName(executable);
        var hasExtension = string.Equals(name, executableName, StringComparison.OrdinalIgnoreCase);
        if (!hasExtension &&
            !string.Equals(name, Path.GetFileNameWithoutExtension(executableName), StringComparison.OrdinalIgnoreCase))
        {
            return false;
        }

        // Windows may retain a relative executable spelling in argv[0].
        if (!Path.IsPathFullyQualified(argument))
            return true;

        try
        {
            var path = Path.GetFullPath(argument);
            if (!hasExtension)
                path += Path.GetExtension(executable);

            return string.Equals(path, executable, StringComparison.OrdinalIgnoreCase);
        }
        catch (Exception ex) when (ex is ArgumentException or NotSupportedException or PathTooLongException)
        {
            return false;
        }
    }

    [DllImport("shell32.dll", CharSet = CharSet.Unicode, ExactSpelling = true)]
    private static extern nint CommandLineToArgvW(string commandLine, out int argumentCount);

    [DllImport("kernel32.dll", ExactSpelling = true)]
    private static extern nint LocalFree(nint memory);

    private static bool IsSupportedFile(string path)
    {
        if (!Path.IsPathFullyQualified(path))
            return false;

        // Shell activations and drops use the packaged Markdown association.
        // The in-app picker also accepts .txt.
        return Path.GetExtension(path).ToLowerInvariant() is ".md" or ".markdown" or ".mdown" or ".mkd" or ".mdx";
    }

    private bool AcquireTransition(TimeSpan timeout)
    {
        try { return _transition.WaitOne(timeout); }
        catch (AbandonedMutexException)
        {
            // Windows transfers ownership when an earlier process dies.
            return true;
        }
    }

    private static bool HasExited(uint processId)
    {
        try
        {
            using var process = Process.GetProcessById((int)processId);
            return process.HasExited;
        }
        catch (ArgumentException) { return true; }
        catch (InvalidOperationException) { return true; }
        catch (System.ComponentModel.Win32Exception) { return false; }
    }

    private static string GetTransitionName()
    {
        // Match the SDK's per-executable namespace and keep the mutex specific
        // to this Windows user and session. Each package layout stays separate.
        using var identity = WindowsIdentity.GetCurrent();
        var scope = $"{Environment.ProcessPath?.ToUpperInvariant()}|{identity.User?.Value}";
        var digest = Convert.ToHexString(SHA256.HashData(Encoding.UTF8.GetBytes(scope)));
        return $@"Local\MarkdownStudio-Activation-{digest}";
    }

    public void Dispose()
    {
        try
        {
            if (_primary)
                _current.UnregisterKey();
        }
        finally
        {
            _current.Activated -= OnActivated;
            if (_closing)
                _transition.ReleaseMutex();
            _transition.Dispose();
        }
    }
}
