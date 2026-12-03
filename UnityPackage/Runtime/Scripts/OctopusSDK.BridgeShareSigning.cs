using System;
using System.Runtime.InteropServices;
using System.Threading.Tasks;
using UnityEngine;

public partial class OctopusSDK
{
    // Reverse callbacks can arrive while the player loop is paused, on another thread.
    private sealed class BridgeShareSigner
    {
        internal readonly string Id = Guid.NewGuid().ToString("N");
        internal readonly Func<string, Task<string>> Sign;

        internal BridgeShareSigner(Func<string, Task<string>> sign)
        {
            Sign = sign;
        }
    }

    private static volatile BridgeShareSigner _activeBridgeShareSigner;

    internal static string SetBridgeShareSigner(OctopusPrefilledPost prefilled)
    {
        var signer = prefilled?.SignBridgeShare == null ? null : new BridgeShareSigner(prefilled.SignBridgeShare);
#if UNITY_EDITOR
        Mock.RetireBridgeShareRequest();
#endif
        _activeBridgeShareSigner = signer;
        return signer?.Id ?? "";
    }

    // Wire format: editor id, request id, and the unmodified fingerprint, separated by newlines.
    internal static void RequestBridgeShareSignature(string payload)
    {
        // Host code may block before it even returns a Task. Free the native callback so its
        // timeout and cancellation handlers can complete independently of the host.
        Task.Run(() => TriggerBridgeShareSign(payload));
    }

    private static async Task TriggerBridgeShareSign(string payload)
    {
        var fields = payload?.Split(new[] { '\n' }, 3);
        if (fields == null || fields.Length != 3) return;
        var signer = _activeBridgeShareSigner;
        string jwt = null;
        if (signer != null && signer.Id == fields[0])
        {
            try
            {
                jwt = await signer.Sign(fields[2]).ConfigureAwait(false);
            }
            catch (Exception e)
            {
                Debug.LogException(e);
            }
        }
        try { SetBridgeShareSignature(fields[1], jwt ?? ""); }
        catch (Exception)
        {
            // A disappearing native transport is covered by the request timeout.
            Debug.LogWarning("[Octopus SDK] Could not deliver the bridge-share signature.");
        }
    }

    private static void SetBridgeShareSignature(string requestId, string jwt)
    {
#if UNITY_EDITOR
        Mock.RecordBridgeShareSignature(requestId, jwt);
#elif UNITY_ANDROID
        EnsureJniAttached();
        using (var plugin = new AndroidJavaClass("com.octopuscommunity.bridge.Bridge"))
        {
            plugin.CallStatic("setBridgeShareSignature", requestId, jwt);
        }
#elif UNITY_IOS
        OctopusSdkSetBridgeShareSignature(requestId, jwt);
#endif
    }

#if UNITY_ANDROID && !UNITY_EDITOR
    // A lane reply (sign/token) can resume on a .NET thread-pool thread when the host provider is
    // async (e.g. an HttpClient call) — that thread is NOT attached to the JVM, so a JNI call from
    // it is dropped and the native await hangs forever. Attach the current thread first; this is
    // idempotent and a no-op on the already-attached Unity main / JNI callback threads.
    // We deliberately do NOT detach: the thread pool is bounded and long-lived, so leaving these
    // threads attached costs a JNIEnv per pooled thread for the process lifetime — safer than
    // detaching a thread that may be reused mid-flight for another attached JNI operation.
    internal static void EnsureJniAttached() => AndroidJNI.AttachCurrentThread();
#endif

#if UNITY_IOS && !UNITY_EDITOR
    [DllImport("__Internal")]
    private static extern void OctopusSdkSetBridgeShareSignature(string requestId, string jwt);
#endif
}
