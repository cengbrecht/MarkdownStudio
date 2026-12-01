using System.Diagnostics;
using System.IO;
using System.Runtime.InteropServices;
using System.Security.Cryptography;
using System.Security.Principal;
using System.Text;
using Microsoft.Windows.AppLifecycle;
using Windows.ApplicationModel.Activation;
using Windows.Storage;

namespace MarkdownStudio;

internal sealed class ActivationCoordinator : IDisposable
{
    private const string PrimaryKey = "MarkdownStudio.Primary";
    private static readonly TimeSpan TransitionWait = TimeSpan.FromSeconds(12);

    private readonly AppInstance _current = AppInstance.GetCurrent();
    private readonly Mutex _transition = new(false, GetTransitionName());
    private readonly object _queueGate = new();
    private readonly Queue<Request> _pending = new();
    private MainWindow? _window;
    private bool _primary;
    private bool _paused;
    private bool _draining;
    private bool _closing;

    private sealed record Request(IReadOnlyList<string> Paths, bool HasUnsupportedFiles);

    internal bool BecomePrimaryOrForward()
    {
        var arguments = _current.GetActivatedEventArgs();
        var cold = ReadRequest(arguments);
        if (cold.Paths.Count != 0 || cold.HasUnsupportedFiles)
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

    private void Enqueue(Request request)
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
            Request request;
            lock (_queueGate)
            {
                if (_paused || _closing || !_pending.TryDequeue(out request!))
                {
                    _draining = false;
                    return;
                }
            }

            try
            {
                await window.OpenActivationAsync(request.Paths, request.HasUnsupportedFiles);
            }
            catch (Exception ex)
            {
                Trace.TraceError($"Markdown Studio could not process an activation: {ex}");
            }
        }
    }

    private static Request ReadRequest(AppActivationArguments arguments)
    {
        var paths = new List<string>();
        var unsupported = false;
        try
        {
            if (arguments.Kind == ExtendedActivationKind.File && arguments.Data is IFileActivatedEventArgs files)
            {
                foreach (var item in files.Files)
                {
                    if (item is StorageFile file && IsSupportedFile(file.Path))
                        paths.Add(file.Path);
                    else
                        unsupported = true;
                }
            }
        }
        catch (Exception ex)
        {
            Trace.TraceWarning($"Markdown Studio could not read a file activation: {ex.Message}");
            unsupported = true;
        }

        return new Request(paths, unsupported);
    }

    private static bool IsSupportedFile(string path)
    {
        if (!Path.IsPathFullyQualified(path))
            return false;

        // Match the packaged shell association. The in-app picker also accepts
        // .txt, but the shell activation should keep its narrower file set.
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
