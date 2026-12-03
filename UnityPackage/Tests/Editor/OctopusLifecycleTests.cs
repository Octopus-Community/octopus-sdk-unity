using System.Reflection;
using NUnit.Framework;
using UnityEngine;

public class OctopusLifecycleTests
{
    private static void Drain()
    {
        OctopusMainThread.Drain();
    }

    [SetUp]
    public void SetUp()
    {
        OctopusSDK.Mock.Enabled = true;
        OctopusSDK.Stop();
        Drain();
        OctopusSDK.Mock.Reset();
    }

    [TearDown]
    public void TearDown()
    {
        Drain();
        OctopusSDK.Stop();
        Drain();
        OctopusSDK.Mock.Enabled = true;
        OctopusSDK.Mock.Reset();
    }

    [TestCase(null)]
    [TestCase("")]
    [TestCase("1")]
    [TestCase("0\n")]
    [TestCase("-1\n")]
    [TestCase("abc\n")]
    [TestCase("2147483648\n")]
    public void MalformedPayloadIsRejected(string payload)
    {
        int id;
        string message;
        Assert.IsFalse(OctopusSDK.TryParseLifecycleResponse(payload, out id, out message));
    }

    [Test]
    public void ParsePreservesMultilineError()
    {
        int id;
        string message;
        Assert.IsTrue(OctopusSDK.TryParseLifecycleResponse("42\nfirst\nsecond", out id, out message));
        Assert.AreEqual(42, id);
        Assert.AreEqual("first\nsecond", message);
    }

    [Test]
    public void SwitchColdStartsAndClearsOldScreenWithoutLoggingCredential()
    {
        OctopusSDK.Mock.CurrentScreen = "old screen";
        int completions = 0;
        OctopusSDK.SwitchCommunity("YOUR_API_KEY", ConnectionMode.SSO(ProfileField.BIO), () => completions++);
        Assert.AreEqual(0, completions);
        Drain();
        Assert.AreEqual(1, completions);
        Assert.IsTrue(OctopusSDK.MockBackend.LifecycleInitialized);
        Assert.IsNull(OctopusSDK.Mock.CurrentScreen);
        var call = OctopusSDK.Mock.LastCall("SwitchCommunity").Value;
        Assert.AreEqual("sso", call.Args[0]);
        CollectionAssert.AreEqual(new[] { (int)ProfileField.BIO }, (int[])call.Args[1]);
        StringAssert.DoesNotContain("YOUR_API_KEY", call.ToString());
    }

    [Test]
    public void SwitchWithoutHostTargetsTheDefaultServer()
    {
        OctopusSDK.SwitchCommunity("YOUR_API_KEY", ConnectionMode.SSO());
        Drain();
        var call = OctopusSDK.Mock.LastCall("SwitchCommunity").Value;
        Assert.AreEqual("", call.Args[2]);
    }

    [Test]
    public void SwitchHostOverloadForwardsTheServer()
    {
        int completions = 0;
        OctopusSDK.SwitchCommunity("YOUR_API_KEY", ConnectionMode.SSO(), "api.example.test", 8443,
            () => completions++);
        Drain();
        Assert.AreEqual(1, completions);
        var call = OctopusSDK.Mock.LastCall("SwitchCommunity").Value;
        Assert.AreEqual("sso", call.Args[0]);
        Assert.AreEqual("api.example.test", call.Args[2]);
        Assert.AreEqual(8443, call.Args[3]);
        StringAssert.DoesNotContain("YOUR_API_KEY", call.ToString());
    }

    [Test]
    public void SwitchHostOverloadStillRejectsAMissingKey()
    {
        string error = null;
        OctopusSDK.SwitchCommunity("", ConnectionMode.SSO(), "api.example.test", 443,
            () => Assert.Fail(), e => error = e);
        Drain();
        Assert.AreEqual("apiKey and mode are required.", error);
        Assert.IsFalse(OctopusSDK.Mock.LastCall("SwitchCommunity").HasValue);
    }

    [Test]
    public void SsoSwitchUsesSsoMode()
    {
        OctopusSDK.SwitchCommunity("YOUR_API_KEY", ConnectionMode.SSO());
        Drain();
        Assert.AreEqual("sso", OctopusSDK.Mock.LastCall("SwitchCommunity").Value.Args[0]);
    }

    [Test]
    public void ResetKeepsInitializationAndCallHistoryStopReleasesInitialization()
    {
        OctopusSDK.SwitchCommunity("YOUR_API_KEY", ConnectionMode.SSO());
        Drain();
        OctopusSDK.Reset();
        Drain();
        Assert.IsTrue(OctopusSDK.MockBackend.LifecycleInitialized);
        Assert.IsTrue(OctopusSDK.Mock.LastCall("SwitchCommunity").HasValue);
        Assert.IsTrue(OctopusSDK.Mock.LastCall("Reset").HasValue);
        OctopusSDK.Stop();
        Drain();
        Assert.IsFalse(OctopusSDK.MockBackend.LifecycleInitialized);
        OctopusSDK.SwitchCommunity("YOUR_API_KEY", ConnectionMode.SSO());
        Drain();
        Assert.IsTrue(OctopusSDK.MockBackend.LifecycleInitialized);
    }

    [Test]
    public void StopClearsSessionSnapshotsBeforeCompletionAndInvalidatesQueuedProfile()
    {
        OctopusSDK.Mock.EmitProfileChanged(new OctopusProfile(clientUserId: "previous"));
        OctopusSDK.Mock.EmitHasAccessToCommunity(true);
        OctopusSDK.Mock.EmitCommunityAccessDeniedReason(OctopusCommunityAccessDeniedReason.AccountBanned);
        OctopusSDK.Mock.EmitNotSeenCount(5);
        Drain();
        Assert.IsNotNull(OctopusSDK.CurrentProfile);
        Assert.IsTrue(OctopusSDK.HasAccessToCommunity);
        OctopusSDK.Mock.EmitProfileChanged(new OctopusProfile(clientUserId: "late"));
        bool clearedAtCompletion = false;
        OctopusSDK.Stop(() => clearedAtCompletion = OctopusSDK.CurrentProfile == null && !OctopusSDK.HasAccessToCommunity);
        Drain();
        Assert.IsTrue(clearedAtCompletion);
        Assert.IsNull(OctopusSDK.CommunityAccessDeniedReason);

        int? replay = null;
        System.Action<int> handler = value => replay = value;
        OctopusSDK.OnNotSeenNotificationsCount += handler;
        try { Assert.IsNull(replay); }
        finally { OctopusSDK.OnNotSeenNotificationsCount -= handler; }
    }

    [Test]
    public void AndroidProfileFromRetiredCollectorCannotOverwriteNextSession()
    {
        int oldGeneration = OctopusSDK.SnapshotGeneration;
        OctopusSDK.ReceiveAndroidProfile(oldGeneration + "\n{\"clientUserId\":\"queued\"}");
        OctopusSDK.SwitchCommunity("YOUR_API_KEY", ConnectionMode.SSO());
        Drain();
        Assert.IsNull(OctopusSDK.CurrentProfile);
        OctopusSDK.ReceiveAndroidProfile(OctopusSDK.SnapshotGeneration + "\n{\"clientUserId\":\"current\"}");
        OctopusSDK.ReceiveAndroidProfile(oldGeneration + "\n{\"clientUserId\":\"late\"}");
        Drain();
        Assert.AreEqual("current", OctopusSDK.CurrentProfile.ClientUserId);
    }

    [Test]
    public void RefusedInitializationPreservesCurrentAndFutureSessionSnapshots()
    {
        int generation = OctopusSDK.SnapshotGeneration;
        OctopusSDK.ReceiveAndroidProfile(generation + "\n{\"clientUserId\":\"current\"}");
        Drain();
        Assert.Throws<System.InvalidOperationException>(() => OctopusSDK.InitializeSessionSnapshots(
            proposed => { throw new System.InvalidOperationException(); }));
        OctopusSDK.InitializeSessionSnapshots(proposed => generation);
        Assert.AreEqual("current", OctopusSDK.CurrentProfile.ClientUserId);
        OctopusSDK.ReceiveAndroidProfile(generation + "\n{\"clientUserId\":\"updated\"}");
        Drain();
        Assert.AreEqual("updated", OctopusSDK.CurrentProfile.ClientUserId);
    }

    [TestCase(false, false)]
    [TestCase(true, false)]
    [TestCase(false, true)]
    public void FailedTransitionOnlyRetiresSnapshotsWhenTheNativeSessionEnded(bool stop, bool retired)
    {
        int generation = OctopusSDK.SnapshotGeneration;
        OctopusSDK.ReceiveAndroidProfile(generation + "\n{\"clientUserId\":\"current\"}");
        Drain();
        // Deliver the failure first. The editor mock's automatic success then serves as a duplicate reply.
        var counter = typeof(OctopusSDK).GetField("_nextLifecycleRequestId", BindingFlags.Static | BindingFlags.NonPublic);
        int next = (int)counter.GetValue(null);
        int id = next == int.MaxValue ? 1 : next + 1;
        OctopusSDK.QueueLifecycleResponse(id + "\n" + (retired ? "session-retired\n" : "") + "failed", true);
        string error = null;
        if (stop) OctopusSDK.Stop(null, e => error = e);
        else OctopusSDK.SwitchCommunity("YOUR_API_KEY", ConnectionMode.SSO(), null, e => error = e);
        Drain();

        Assert.AreEqual("failed", error);
        if (retired) Assert.IsNull(OctopusSDK.CurrentProfile);
        else Assert.AreEqual("current", OctopusSDK.CurrentProfile.ClientUserId);
        OctopusSDK.ReceiveAndroidProfile(generation + "\n{\"clientUserId\":\"updated\"}");
        Drain();
        if (retired) Assert.IsNull(OctopusSDK.CurrentProfile);
        else Assert.AreEqual("updated", OctopusSDK.CurrentProfile.ClientUserId);
    }

    [Test]
    public void ResetBeforeInitializationAndRepeatedStopComplete()
    {
        int count = 0;
        OctopusSDK.Reset(() => count++);
        Drain();
        Assert.IsFalse(OctopusSDK.MockBackend.LifecycleInitialized);
        OctopusSDK.Stop(() => count++);
        Drain();
        OctopusSDK.Stop(() => count++);
        Drain();
        Assert.AreEqual(3, count);
    }

    [Test]
    public void CloseOnlyDismissesAndIsIdempotent()
    {
        OctopusSDK.SwitchCommunity("YOUR_API_KEY", ConnectionMode.SSO());
        Drain();
        OctopusSDK.Mock.CurrentScreen = "Main feed";
        OctopusSDK.Close();
        OctopusSDK.Close();
        Assert.IsNull(OctopusSDK.Mock.CurrentScreen);
        Assert.IsTrue(OctopusSDK.MockBackend.LifecycleInitialized);
        Assert.IsFalse(OctopusSDK.Mock.LastCall("Stop").HasValue);
    }

    [Test]
    public void DisabledMockStillCompletesLifecycleOperations()
    {
        OctopusSDK.Mock.Enabled = false;
        int count = 0;
        OctopusSDK.SwitchCommunity("YOUR_API_KEY", ConnectionMode.SSO(), () => count++);
        Drain();
        OctopusSDK.Reset(() => count++);
        Drain();
        OctopusSDK.Stop(() => count++);
        Drain();
        Assert.AreEqual(3, count);
        Assert.AreEqual(0, OctopusSDK.Mock.Calls.Count);
    }

    [Test]
    public void OverlapIsRejectedWithoutReplacingFirstCallback()
    {
        int completed = 0;
        string error = null;
        OctopusSDK.Reset(() => completed++);
        OctopusSDK.Stop(() => Assert.Fail("Overlapping stop must not complete"), e => error = e);
        Drain();
        Assert.AreEqual(1, completed);
        StringAssert.Contains("already in progress", error);
        Assert.IsFalse(OctopusSDK.Mock.LastCall("Stop").HasValue);
    }

    [Test]
    public void CompletionCanStartNextOperation()
    {
        int completed = 0;
        OctopusSDK.Reset(() => OctopusSDK.Stop(() => completed++));
        Drain();
        Assert.AreEqual(1, completed);
    }

    [Test]
    public void InvalidArgumentsFailAsynchronouslyWithoutDispatch()
    {
        string error = null;
        OctopusSDK.SwitchCommunity("YOUR_API_KEY", null, () => Assert.Fail(), e => error = e);
        Assert.IsNull(error);
        Drain();
        Assert.IsNotNull(error);
        Assert.IsFalse(OctopusSDK.Mock.LastCall("SwitchCommunity").HasValue);
    }

    [TestCase("first\nsecond")]
    [TestCase("Reset failed.")]
    [TestCase("Reset failed. Details: IllegalArgumentException")]
    [TestCase("Reset failed. Details: IllegalStateException")]
    [TestCase("Reset failed. Details: IOException")]
    [TestCase("Reset failed. Details: SecurityException")]
    [TestCase("Reset failed. Details: Native disconnection failed")]
    [TestCase("Reset failed. Details: Native disconnection failed\nRetry later")]
    public void NativeLandingPadsIgnoreUnknownAndDuplicateResponsesAndReleaseErrors(string nativeMessage)
    {
        // Register without the Mock's automatic success so the native failure lane is exercised.
        var begin = typeof(OctopusSDK).GetMethod("BeginLifecycleRequest", BindingFlags.NonPublic | BindingFlags.Static);
        int completed = 0;
        string error = null;
        int id = (int)begin.Invoke(null, new object[] { new System.Action(() => completed++),
            new System.Action<string>(e => error = e) });
        var go = new GameObject("LifecycleTestChannel");
        try
        {
            var channel = go.AddComponent<OctopusSDK.OctopusChannel>();
            channel.OnLifecycleResult((id + 1) + "\n");
            channel.OnLifecycleError(null);
            Drain();
            Assert.IsNull(error);
            channel.OnLifecycleError(id + "\n" + nativeMessage);
            channel.OnLifecycleResult(id + "\n");
            Drain();
            Assert.AreEqual(nativeMessage, error);
            Assert.AreEqual(0, completed);
            OctopusSDK.Reset(() => completed++);
            Drain();
            Assert.AreEqual(1, completed);
        }
        finally { Object.DestroyImmediate(go); }
    }
    [TestCase(typeof(OctopusScreen), "SettingsList", 13)]
    [TestCase(typeof(OctopusScreen), "SettingsAccount", 14)]
    [TestCase(typeof(OctopusScreen), "DeleteAccount", 16)]
    [TestCase(typeof(OctopusIconSlot), "SettingsAccount", 60)]
    [TestCase(typeof(OctopusIconSlot), "SettingsLogout", 63)]
    [TestCase(typeof(OctopusIconSlot), "SettingsDeleteAccountWarning", 64)]
    public void LegacyScreensAndIconsKeepValuesAndWarn(System.Type type, string member, int value)
    {
        var field = type.GetField(member);
        Assert.AreEqual(value, System.Convert.ToInt32(field.GetValue(null)));
        var obsolete = (System.ObsoleteAttribute)System.Attribute.GetCustomAttribute(
            field, typeof(System.ObsoleteAttribute));
        Assert.IsNotNull(obsolete);
        Assert.IsFalse(obsolete.IsError);
        Assert.IsNotEmpty(obsolete.Message);
    }

}
