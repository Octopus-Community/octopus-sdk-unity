using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;
using System.Threading.Tasks;
using UnityEngine;

public partial class OctopusSDK
{
    private static readonly object _disconnectLock = new object();
    private static readonly Dictionary<int, TaskCompletionSource<bool>> _disconnectRequests =
        new Dictionary<int, TaskCompletionSource<bool>>();
    private static int _nextDisconnectId;
    private static int _sessionDisconnectId;

    private static void StartDisconnectSession()
    {
        lock (_disconnectLock) _sessionDisconnectId = 0;
    }

    /// <summary>Disconnects the current user. Calls for the same session share the pending native operation.
    /// An error reported by the native bridge faults the returned task.</summary>
    public static Task DisconnectUser()
    {
        return BeginDisconnect(DispatchDisconnect);
    }

    internal static Task BeginDisconnect(Action<int> dispatch)
    {
        TaskCompletionSource<bool> pending;
        int id;
        lock (_disconnectLock)
        {
            if (_disconnectRequests.TryGetValue(_sessionDisconnectId, out pending)) return pending.Task;
            do
            {
                _nextDisconnectId = _nextDisconnectId == int.MaxValue ? 1 : _nextDisconnectId + 1;
                id = _nextDisconnectId;
            } while (_disconnectRequests.ContainsKey(id));
            _sessionDisconnectId = id;
            pending = new TaskCompletionSource<bool>(TaskCreationOptions.RunContinuationsAsynchronously);
            _disconnectRequests.Add(id, pending);
        }
        try { dispatch(id); }
        catch (Exception e) { CompleteDisconnect(id, e); }
        return pending.Task;
    }

    private static void DispatchDisconnect(int id)
    {
        SetBridgeShareSigner(null);
#if UNITY_EDITOR
        MockBackend.DisconnectUser(id);
#elif UNITY_ANDROID
        OctopusChannel.Initialize();
        using (var plugin = new AndroidJavaClass("com.octopuscommunity.bridge.Bridge"))
        {
            plugin.CallStatic("disconnectUser", id);
        }
#elif UNITY_IOS
        OctopusChannel.Initialize();
        OctopusSdkDisconnectUser(id);
#else
        throw new PlatformNotSupportedException();
#endif
    }

    private static void CompleteDisconnect(int id, Exception error)
    {
        TaskCompletionSource<bool> pending;
        lock (_disconnectLock)
        {
            if (!_disconnectRequests.TryGetValue(id, out pending)) return;
            _disconnectRequests.Remove(id);
            if (_sessionDisconnectId == id) _sessionDisconnectId = 0;
        }
        if (error == null) pending.TrySetResult(true);
        else pending.TrySetException(error);
    }

    public partial class OctopusChannel : MonoBehaviour
    {
        /// <summary>Completes the matching disconnection. The request ID precedes a newline and any error.</summary>
        public void OnDisconnectUserCompleted(string _)
        {
            int id;
            string error;
            if (TryParseLifecycleResponse(_, out id, out error))
                CompleteDisconnect(id, error.Length == 0 ? null : new InvalidOperationException(error));
        }
    }

#if UNITY_IOS && !UNITY_EDITOR
    [DllImport("__Internal")]
    private static extern void OctopusSdkDisconnectUser(int requestId);
#endif
}
