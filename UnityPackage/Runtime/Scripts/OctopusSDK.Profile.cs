using System;
using System.Collections.Generic;
using UnityEngine;

/// <summary>The connected user's public profile, shared by Android and iOS.</summary>
public sealed class OctopusProfile
{
    /// <summary>Held entitlement identifiers, unique and unordered. Display only; access is resolved by the backend.</summary>
    public IReadOnlyCollection<string> Entitlements { get; private set; }

    /// <summary>The host user id supplied through ConnectUser; null for guests and restored sessions without a host identity.
    /// Independent of the setting that exposes other members' client user ids.</summary>
    public string ClientUserId { get; private set; }

    /// <summary>Whether this profile belongs to an anonymous guest rather than a real, authenticated user.
    /// In forced-login communities a guest session is re-established right after DisconnectUser, so
    /// CurrentProfile becomes non-null again without the user having authenticated: check this flag to
    /// gate real-user features. Mirrors iOS <c>OctopusProfile.isGuest</c> and Android
    /// <c>ConnectionState.Connected.isGuest</c>.</summary>
    public bool IsGuest { get; private set; }

    /// <summary>Creates an immutable profile snapshot. Null entitlements become an empty collection.</summary>
    public OctopusProfile(IEnumerable<string> entitlements = null, string clientUserId = null, bool isGuest = false)
    {
        var unique = new HashSet<string>(entitlements ?? new string[0]);
        unique.Remove(null);
        Entitlements = new List<string>(unique).AsReadOnly();
        ClientUserId = clientUserId;
        IsGuest = isGuest;
    }
}

internal static class OctopusProfileParsing
{
    internal static OctopusProfile FromJson(string json)
    {
        if (string.IsNullOrEmpty(json) || json.Trim() == "null") return null;
        if (!json.TrimStart().StartsWith("{", StringComparison.Ordinal)) return null;
        try
        {
            var fields = OctopusJson.ParseRawObject(json);
            string raw;
            var entitlements = fields.TryGetValue("entitlements", out raw)
                ? OctopusJson.ParseStringArray(raw) : new List<string>();
            string clientUserId = fields.TryGetValue("clientUserId", out raw)
                ? OctopusJson.StringFromRaw(raw) : null;
            // Only a JSON `true` marks a guest; a missing or non-boolean value reads as authenticated.
            bool isGuest = fields.TryGetValue("isGuest", out raw) && raw != null && raw.Trim() == "true";
            return new OctopusProfile(entitlements, clientUserId, isGuest);
        }
        catch (FormatException) { return null; }
        catch (ArgumentException) { return null; }
        catch (OverflowException) { return null; }
    }
}

public partial class OctopusSDK
{
    /// <summary>Latest profile delivered on the Unity thread; null before observation or when native has no profile.
    /// A non-null profile may represent a guest.</summary>
    public static OctopusProfile CurrentProfile { get; private set; }

    /// <summary>Raised on the Unity main thread after CurrentProfile is updated. The argument may be null.
    /// Subscribe before Initialize to receive the initial native value; late subscribers can read CurrentProfile.</summary>
    public static event Action<OctopusProfile> OnProfileChanged;

    internal static void ReceiveProfile(string json)
    {
        var profile = OctopusProfileParsing.FromJson(json);
        QueueProfile(profile);
    }

    internal static int SnapshotGeneration { get; private set; }

    private static int _nextSnapshotGeneration;
    private static int _pendingSnapshotGeneration;

    private static int NextSnapshotGeneration()
    {
        if (_nextSnapshotGeneration == int.MaxValue) _nextSnapshotGeneration = 0;
        return ++_nextSnapshotGeneration;
    }

    private static void ReplaceSessionSnapshots(int generation)
    {
        if (SnapshotGeneration == generation) return;
        SnapshotGeneration = generation;
        CurrentProfile = null;
        HasAccessToCommunity = false;
        CommunityAccessDeniedReason = null;
        ResetNotSeenNotificationsCount();
    }

    // A refused switch or a JNI failure leaves the previous collector and its snapshots valid.
    // The new collector may emit before its lifecycle completion reaches the Unity main thread.
    private static bool TryReadAndroidSnapshot(string payload, out string value)
    {
        int generation;
        if (!TryParseLifecycleResponse(payload, out generation, out value)) return false;
        if (generation == _pendingSnapshotGeneration) ReplaceSessionSnapshots(generation);
        return generation == SnapshotGeneration;
    }

    internal static void ResetProfileObservation()
    {
        SnapshotGeneration = NextSnapshotGeneration();
        CurrentProfile = null;
    }

    private static void QueueProfile(OctopusProfile profile)
    {
        int generation = SnapshotGeneration;
        OctopusMainThread.Post(() =>
        {
            if (generation != SnapshotGeneration) return;
            CurrentProfile = profile;
            OnProfileChanged?.Invoke(profile);
        });
    }

#if UNITY_ANDROID && !UNITY_EDITOR
    private partial class OctopusBridgeListenerProxy
    {
        /// <summary>Receives the Android observer snapshot and queues Unity-thread delivery.</summary>
        public void onProfileChanged(string json) { ReceiveAndroidProfile(json); }
    }
#endif

    internal static void ReceiveAndroidProfile(string payload)
    {
        // The listener proxy can run on Android's thread. Validate after reaching the Unity thread.
        OctopusMainThread.Post(() =>
        {
            string json;
            if (!TryReadAndroidSnapshot(payload, out json)) return;
            CurrentProfile = OctopusProfileParsing.FromJson(json);
            OnProfileChanged?.Invoke(CurrentProfile);
        });
    }

    public partial class OctopusChannel : MonoBehaviour
    {
        /// <summary>Native profile observer landing pad. Android prefixes the profile JSON with its session generation.</summary>
        public void OnProfileChanged(string json)
        {
#if UNITY_ANDROID && !UNITY_EDITOR
            ReceiveAndroidProfile(json);
#else
            ReceiveProfile(json);
#endif
        }
    }
}
