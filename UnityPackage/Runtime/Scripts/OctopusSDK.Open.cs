using System.Runtime.InteropServices;
using UnityEngine;

public partial class OctopusSDK
{
    /// <summary>Opens the Octopus UI. Pass a notification to navigate to its content
    /// (post / comment / reply / group), or null for the main feed.</summary>
    public static void Open(OctopusNotification notification = null)
    {
        Open(notification, null);
    }

    /// <summary>Open the requested screen with an optional iOS navigation container.
    /// Null preserves the native default; Android ignores navigationMode.</summary>
    public static void Open(OctopusNotification notification = null, OctopusNavigationMode? navigationMode = null)
    {
        NavigationModeCode(navigationMode);
        SetBridgeShareSigner(null);
#if UNITY_EDITOR
        MockBackend.Open(notification, navigationMode);
#elif UNITY_ANDROID
        using (AndroidJavaClass plugin = new AndroidJavaClass("com.octopuscommunity.bridge.Bridge"))
        {
            plugin.CallStatic("open", notification?.DeepLink ?? "", NavigationModeCode(navigationMode));
        }
#elif UNITY_IOS
        // Forward the octopus payload as JSON; native wraps it as userInfo["data"]
        // and lets OctopusHomeScreen(notificationUserInfo:) navigate. Empty = main feed.
        OctopusSdkOpen(notification != null ? notification.DataAsJson : "", NavigationModeCode(navigationMode));
#endif
    }

    /// <summary>Open the main feed with the native default navigation container.</summary>
    public static void Open()
    {
        Open(null, null);
    }

    /// <summary>Open a blank post editor with the native default navigation container.</summary>
    public static void OpenCreatePost()
    {
        OpenCreatePost(null, null);
    }

    /// <summary>Opens the Octopus UI directly on a specific group's feed.</summary>
    public static void OpenGroup(string groupId)
    {
        OpenGroup(groupId, null);
    }

    /// <summary>Open the requested screen with an optional iOS navigation container.
    /// Null preserves the native default; Android ignores navigationMode.</summary>
    public static void OpenGroup(string groupId, OctopusNavigationMode? navigationMode = null)
    {
        NavigationModeCode(navigationMode);
        SetBridgeShareSigner(null);
#if UNITY_EDITOR
        MockBackend.OpenGroup(groupId, navigationMode);
#elif UNITY_ANDROID
        using (AndroidJavaClass plugin = new AndroidJavaClass("com.octopuscommunity.bridge.Bridge"))
        {
            plugin.CallStatic("openGroup", groupId ?? "", NavigationModeCode(navigationMode));
        }
#elif UNITY_IOS
        OctopusSdkOpenGroup(groupId ?? "", NavigationModeCode(navigationMode));
#endif
    }

    /// <summary>Opens the Octopus UI directly on a specific post's detail screen.
    /// An empty/null postId falls back to the main feed.</summary>
    public static void OpenPost(string postId)
    {
        OpenPost(postId, null);
    }

    /// <summary>Open the requested screen with an optional iOS navigation container.
    /// Null preserves the native default; Android ignores navigationMode.</summary>
    public static void OpenPost(string postId, OctopusNavigationMode? navigationMode = null)
    {
        NavigationModeCode(navigationMode);
        SetBridgeShareSigner(null);
#if UNITY_EDITOR
        MockBackend.OpenPost(postId, navigationMode);
#elif UNITY_ANDROID
        using (AndroidJavaClass plugin = new AndroidJavaClass("com.octopuscommunity.bridge.Bridge"))
        {
            plugin.CallStatic("openPost", postId ?? "", NavigationModeCode(navigationMode));
        }
#elif UNITY_IOS
        OctopusSdkOpenPost(postId ?? "", NavigationModeCode(navigationMode));
#endif
    }

    /// <summary>Opens the Octopus UI on the post editor, optionally prefilled.
    /// Pass null (or an all-empty prefill) to open a blank editor. A CTA label the native SDK refuses is
    /// logged and the CTA left out, as a CTA label was before. Throws an ArgumentException when
    /// the prefill sets both ImagePath and ImagePaths, and an OctopusPrefilledPostTooManyImagesException
    /// when it carries more than OctopusPrefilledPost.MaxImageCount images; nothing opens then.</summary>
    public static void OpenCreatePost(OctopusPrefilledPost prefilled = null)
    {
        OpenCreatePost(prefilled, null);
    }

    /// <summary>Open the requested screen with an optional iOS navigation container.
    /// Null preserves the native default; Android ignores navigationMode. Throws on the same
    /// image errors as OpenCreatePost(OctopusPrefilledPost).</summary>
    public static void OpenCreatePost(OctopusPrefilledPost prefilled = null, OctopusNavigationMode? navigationMode = null)
    {
        NavigationModeCode(navigationMode);
        OctopusPrefilledPostMarshal.ToArgs(prefilled, out string text, out string topicId,
            out string imagePathsJson, out string ctaLabelJson, out string ctaUrl);
        string signerId = SetBridgeShareSigner(prefilled);
#if UNITY_EDITOR
        MockBackend.OpenCreatePost(prefilled, navigationMode);
#elif UNITY_ANDROID
        using (AndroidJavaClass plugin = new AndroidJavaClass("com.octopuscommunity.bridge.Bridge"))
        {
            plugin.CallStatic("openCreatePost", text, topicId, imagePathsJson, ctaLabelJson, ctaUrl,
                signerId, NavigationModeCode(navigationMode));
        }
#elif UNITY_IOS
        OctopusSdkOpenCreatePost(text, topicId, imagePathsJson, ctaLabelJson, ctaUrl,
            signerId, NavigationModeCode(navigationMode));
#endif
    }

    /// <summary>Open the connected user's profile when clientUserId is null or blank.
    /// Otherwise clientUserId is the host app's client user ID (not an Octopus profile ID),
    /// requiring a community that exposes client user IDs. Unknown IDs show native unavailable UI.
    /// Null navigationMode preserves the native profile default (`NavigationStack`); Android ignores it.
    /// When the user cannot access the community, the access denied screen is displayed instead.</summary>
    public static void OpenProfile(string clientUserId = null, OctopusNavigationMode? navigationMode = null)
    {
        NavigationModeCode(navigationMode);
        SetBridgeShareSigner(null);
#if UNITY_EDITOR
        MockBackend.OpenProfile(clientUserId, navigationMode);
#elif UNITY_ANDROID
        using (var plugin = new AndroidJavaClass("com.octopuscommunity.bridge.Bridge"))
        {
            plugin.CallStatic("openProfile", clientUserId ?? "", NavigationModeCode(navigationMode));
        }
#elif UNITY_IOS
        OctopusSdkOpenProfile(clientUserId ?? "", NavigationModeCode(navigationMode));
#endif
    }

    /// <summary>Open the connected user's activity. Without a connected profile, open the main feed.
    /// Null navigationMode preserves the native home-screen default; Android ignores it.</summary>
    public static void OpenActivity(OctopusNavigationMode? navigationMode = null)
    {
        NavigationModeCode(navigationMode);
        SetBridgeShareSigner(null);
#if UNITY_EDITOR
        MockBackend.OpenActivity(navigationMode);
#elif UNITY_ANDROID
        using (var plugin = new AndroidJavaClass("com.octopuscommunity.bridge.Bridge"))
        {
            plugin.CallStatic("openActivity", NavigationModeCode(navigationMode));
        }
#elif UNITY_IOS
        OctopusSdkOpenActivity(NavigationModeCode(navigationMode));
#endif
    }

    /// <summary>Open one member's activity (posts-only) screen, identified by
    /// <see cref="OctopusCommunityMemberId.FromProfileId"/> or
    /// <see cref="OctopusCommunityMemberId.FromClientUserId"/>. A client user id is resolved to its
    /// Octopus profile natively and requires a community that exposes client user ids; an unknown
    /// id shows the native unavailable state. A member that is the connected user opens their own
    /// activity. Null navigationMode preserves the native home-screen default; Android ignores it.
    /// Use <see cref="OpenActivity(OctopusNavigationMode?)"/> for the connected user's activity.</summary>
    /// <param name="memberId">The member whose activity to open.</param>
    /// <param name="navigationMode">iOS navigation container, or null for the native default.</param>
    /// <exception cref="System.ArgumentNullException">memberId is null.</exception>
    public static void OpenActivity(OctopusCommunityMemberId memberId, OctopusNavigationMode? navigationMode = null)
    {
        if (memberId == null) throw new System.ArgumentNullException("memberId");
        NavigationModeCode(navigationMode);
        SetBridgeShareSigner(null);
#if UNITY_EDITOR
        MockBackend.OpenMemberActivity(memberId, navigationMode);
#elif UNITY_ANDROID
        using (var plugin = new AndroidJavaClass("com.octopuscommunity.bridge.Bridge"))
        {
            plugin.CallStatic("openMemberActivity", memberId.ProfileId ?? "", memberId.ClientUserId ?? "",
                NavigationModeCode(navigationMode));
        }
#elif UNITY_IOS
        OctopusSdkOpenMemberActivity(memberId.ProfileId ?? "", memberId.ClientUserId ?? "",
            NavigationModeCode(navigationMode));
#endif
    }

    internal static int NavigationModeCode(OctopusNavigationMode? mode)
    {
        if (!mode.HasValue) return -1;
        if (mode != OctopusNavigationMode.NavigationStack && mode != OctopusNavigationMode.Automatic)
            throw new System.ArgumentOutOfRangeException("navigationMode");
        return (int)mode.Value;
    }

#if UNITY_IOS && !UNITY_EDITOR
    [DllImport("__Internal")]
    private static extern void OctopusSdkOpen(string payloadJson, int navigationMode);

    [DllImport("__Internal")]
    private static extern void OctopusSdkOpenGroup(string groupId, int navigationMode);

    [DllImport("__Internal")]
    private static extern void OctopusSdkOpenPost(string postId, int navigationMode);

    [DllImport("__Internal")]
    private static extern void OctopusSdkOpenCreatePost(
        string text, string topicId, string imagePathsJson, string ctaLabelJson, string ctaUrl, string signerId, int navigationMode);
    [DllImport("__Internal")]
    private static extern void OctopusSdkOpenProfile(string clientUserId, int navigationMode);

    [DllImport("__Internal")]
    private static extern void OctopusSdkOpenActivity(int navigationMode);

    [DllImport("__Internal")]
    private static extern void OctopusSdkOpenMemberActivity(string profileId, string clientUserId, int navigationMode);
#endif
}
