using System;
using System.Runtime.InteropServices;
using System.Threading.Tasks;
using UnityEngine;

public partial class OctopusSDK
{
    private static Func<Task<string>> TokenProvider;
    /// <summary>
    /// Connects a user. Connection and token provider failures fault the returned Task with
    /// InvalidOperationException. Unanswered token requests are treated as missing after 60 seconds.
    /// Stopping or replacing the SDK session cancels pending token requests.
    /// A null provider faults with InvalidOperationException ("A token
    /// provider is required"); use the callback overload for typed error codes. Await the Task;
    /// never block the main thread on it, since on iOS the native result arrives through a Unity message.
    /// <paramref name="tokenProvider"/> mints a fresh client token on demand from
    /// your backend. <paramref name="nickname"/>, <paramref name="bio"/> and <paramref name="picture"/>
    /// are optional — pass null (or "") for any you don't have.
    ///
    /// IMPORTANT: it may be invoked on a BACKGROUND THREAD while the game loop is suspended (the
    /// Octopus UI is treated like backgrounding the game, and the SDK re-pulls the token mid-session
    /// when the JWT expires). It must therefore complete WITHOUT the Unity player loop: use
    /// loop-independent I/O (System.Net.Http), never UnityWebRequest, and do not await continuations
    /// that marshal back to the main thread. Do not cache tokens — mint on demand.
    /// </summary>
    public static Task ConnectUser(string userId, string nickname, string bio, string picture, Func<Task<string>> tokenProvider)
    {
        var completion = new TaskCompletionSource<bool>(TaskCreationOptions.RunContinuationsAsynchronously);
        try
        {
            ConnectUserCore(userId, nickname, bio, picture, tokenProvider,
                () => completion.TrySetResult(true),
                error => completion.TrySetException(new InvalidOperationException(error.Message)), false);
        }
        catch (Exception e)
        {
            completion.TrySetException(e);
        }
        return completion.Task;
    }

    // The bridges send the connection id, token request id and whether the request
    // belongs to the initial connection, each separated by a newline.
    private static async void TriggerOnTokenRequested(string payload)
    {
        if (string.IsNullOrEmpty(payload)) return;
        string[] fields = payload.Split('\n');
        int connectionId;
        int tokenRequestId;
        bool connecting;
        if (fields.Length != 3 || !int.TryParse(fields[0], out connectionId)
            || !int.TryParse(fields[1], out tokenRequestId) || !bool.TryParse(fields[2], out connecting)) return;
        Func<Task<string>> provider = TokenProviderForConnection(connectionId);
        string token = "";
        try
        {
            // Release the native callback before running host code, including any work
            // the provider does synchronously before returning its task.
            if (provider != null)
                token = await Task.Run(() => GetTokenForRequest(connectionId, provider, connecting)).ConfigureAwait(false);
        }
        catch (Exception)
        {
            // A failure to schedule the provider still answers the native request.
        }
        try
        {
            SetUserToken(token, tokenRequestId);
        }
        catch (Exception)
        {
            // A lifecycle change retires the native request if the JNI transport is unavailable.
        }
    }

    private static void SetUserToken(string token, int tokenRequestId)
    {
#if UNITY_ANDROID && !UNITY_EDITOR
        EnsureJniAttached();
        using (AndroidJavaClass plugin = new AndroidJavaClass("com.octopuscommunity.bridge.Bridge"))
        {
            plugin.CallStatic("setUserTokenForRequest", tokenRequestId, token);
        }
#elif UNITY_IOS && !UNITY_EDITOR
        OctopusSdkSetUserToken(tokenRequestId, token);
#endif
    }

    public partial class OctopusChannel : MonoBehaviour
    {
        public void OnTokenRequested(string _)
        {
            OctopusSDK.TriggerOnTokenRequested(_);
        }

        /// <summary>Legacy native completion pad. Current connections use correlated success/error pads.</summary>
        public void OnConnectUserCompleted(string _)
        {
            // Retained for the bridge contract; no current Task is completed by this message.
        }
    }
    
#if UNITY_IOS && !UNITY_EDITOR
    [DllImport("__Internal")]
    private static extern void OctopusSdkConnectUser(string userId, string nickname, string bio, string picture);

    [DllImport("__Internal")]
    private static extern void OctopusSdkSetUserToken(int requestId, string token);
#endif
}
