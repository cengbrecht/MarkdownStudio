using System.Diagnostics;
using System.Runtime.InteropServices;
using Microsoft.UI.Dispatching;
using Microsoft.UI.Xaml;
using Microsoft.Windows.AppLifecycle;

namespace MarkdownStudio;

internal static class Program
{
    private static readonly TimeSpan ActivationWait = TimeSpan.FromSeconds(10);

    [STAThread]
    private static int Main()
    {
        var routingActivation = true;
        try
        {
            WinRT.ComWrappersSupport.InitializeComWrappers();
            using var activation = new ActivationCoordinator();
            var isPrimary = activation.BecomePrimaryOrForward();
            routingActivation = false;
            if (!isPrimary)
                return 0;

            App? app = null;
            Application.Start(_ =>
            {
                var dispatcher = DispatcherQueue.GetForCurrentThread();
                SynchronizationContext.SetSynchronizationContext(new DispatcherQueueSynchronizationContext(dispatcher));
                app = new App(activation);
            });

            return app?.StartupFailed == true ? 1 : 0;
        }
        catch (Exception ex)
        {
            var stage = routingActivation ? "activation routing" : "startup";
            Trace.TraceError($"Markdown Studio {stage} failed: {ex}");
            if (routingActivation)
            {
                // An unsuccessful sender can have an uncertain delivery outcome.
                // Report the failure after the transition mutex has been released.
                ShowInteractiveError(
                    "Markdown Studio couldn't confirm the open request. If Markdown Studio is already open, check that window before trying again.");
            }
            return 1;
        }
    }

    internal static void ShowInteractiveError(string message)
    {
        if (Environment.UserInteractive)
        {
            const uint errorIcon = 0x10;
            _ = MessageBoxW(nint.Zero, message, "Markdown Studio", errorIcon);
        }
    }

    internal static void ForwardActivation(AppInstance instance, AppActivationArguments arguments)
    {
        // The operation must complete before this process exits. Run it off the
        // STA and keep COM calls dispatchable while waiting for the result.
        var ownerProcessId = instance.ProcessId;
        var operation = Task.Run(async () => await instance.RedirectActivationToAsync(arguments));
        var completion = ((IAsyncResult)operation).AsyncWaitHandle;
        var handles = new[] { completion.SafeWaitHandle.DangerousGetHandle() };
        var result = CoWaitForMultipleHandles(0, (uint)ActivationWait.TotalMilliseconds, 1, handles, out _);
        GC.KeepAlive(completion);

        if (result == unchecked((int)0x80010115)) // RPC_S_CALLPENDING
            throw new TimeoutException("The running Markdown Studio instance did not acknowledge activation.");
        Marshal.ThrowExceptionForHR(result);
        try { operation.GetAwaiter().GetResult(); }
        finally { operation.Dispose(); }

        TryRaiseOwnerWindow(ownerProcessId);
    }

    private static void TryRaiseOwnerWindow(uint ownerProcessId)
    {
        // The losing launch may still have foreground rights from Explorer.
        // Windows can decline the request, and the owner may still be loading.
        try
        {
            using var owner = Process.GetProcessById((int)ownerProcessId);
            var window = owner.MainWindowHandle;
            if (window != nint.Zero &&
                GetWindowThreadProcessId(window, out var windowProcessId) != 0 &&
                windowProcessId == ownerProcessId)
            {
                _ = SetForegroundWindow(window);
            }
        }
        catch (Exception ex) when (ex is ArgumentException or InvalidOperationException or System.ComponentModel.Win32Exception)
        {
            Trace.TraceInformation($"Markdown Studio foreground handoff was unavailable: {ex.Message}");
        }
    }

    [DllImport("user32.dll", ExactSpelling = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool SetForegroundWindow(nint window);

    [DllImport("user32.dll", ExactSpelling = true)]
    private static extern uint GetWindowThreadProcessId(nint window, out uint processId);

    [DllImport("user32.dll", CharSet = CharSet.Unicode, ExactSpelling = true)]
    private static extern int MessageBoxW(nint window, string text, string caption, uint type);

    [DllImport("ole32.dll", ExactSpelling = true)]
    private static extern int CoWaitForMultipleHandles(
        uint flags, uint milliseconds, uint handleCount, nint[] handles, out uint signaledIndex);
}
