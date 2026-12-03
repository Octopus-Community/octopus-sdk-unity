using System.Reflection;
using System.Threading.Tasks;
using UnityEngine;
using NUnit.Framework;

public class OctopusMockAuthTests
{
    [SetUp]
    public void SetUp() { OctopusSDK.Mock.Enabled = true; OctopusSDK.Mock.Reset(); }

    private static void Drain()
    {
        OctopusMainThread.EnsureExists();
        var dispatcher = Object.FindObjectOfType<OctopusMainThread>();
        typeof(OctopusMainThread).GetMethod("Update", BindingFlags.Instance | BindingFlags.NonPublic)
            .Invoke(dispatcher, null);
    }

    [Test]
    public void ConnectUser_InvokesTokenProviderOnce_AndCompletes()
    {
        int calls = 0;
        var task = OctopusSDK.ConnectUser("u1", "nick", "bio", "pic",
            () => { calls++; return Task.FromResult("token-123"); });
        Drain();
        Assert.AreEqual(TaskStatus.RanToCompletion, task.Status);
        Assert.AreEqual(1, calls);
        Assert.IsTrue(OctopusSDK.Mock.LastCall("ConnectUser").HasValue);
    }

    [Test]
    public void ConnectUser_AcceptsNullProfileFields_CoalescesToEmpty_AndCompletes()
    {
        // null nickname/bio/picture must be accepted: the bridges can't marshal null (iOS crashes,
        // Android hangs), so ConnectUser coalesces to "". Verify it completes and the recorded
        // nickname is empty, not null.
        var task = OctopusSDK.ConnectUser("u1", null, null, null,
            () => Task.FromResult("token-123"));
        Drain();
        Assert.AreEqual(TaskStatus.RanToCompletion, task.Status);
        var call = OctopusSDK.Mock.LastCall("ConnectUser");
        Assert.IsTrue(call.HasValue);
        Assert.AreEqual("", call.Value.Args[1], "null nickname should be coalesced to empty string");
    }

    [TestCase("")]
    [TestCase("Disconnect failed.")]
    public void OverlappingDisconnectsShareNativeCompletionAndCanRetry(string error)
    {
        var go = new GameObject("DisconnectTestChannel");
        var channel = go.AddComponent<OctopusSDK.OctopusChannel>();
        try
        {
            int calls = 0;
            int requestId = 0;
            var first = OctopusSDK.BeginDisconnect(id => { calls++; requestId = id; });
            var second = OctopusSDK.BeginDisconnect(id => calls++);
            Assert.AreSame(first, second);
            Assert.AreEqual(1, calls);
            channel.OnDisconnectUserCompleted(requestId + "\n" + error);
            channel.OnDisconnectUserCompleted(requestId + "\n" + error);
            if (error.Length == 0) Assert.AreEqual(TaskStatus.RanToCompletion, first.Status);
            else Assert.AreEqual(error, first.Exception.InnerException.Message);
            Assert.IsTrue(OctopusSDK.DisconnectUser().IsCompleted);
        }
        finally
        {
            Object.DestroyImmediate(go);
        }
    }

    [Test]
    public void ConnectBetweenDisconnectsDispatchesAgainAndCorrelatesReversedReplies()
    {
        int oldId = 0, newId = 0;
        var oldLogout = OctopusSDK.BeginDisconnect(id => oldId = id);
        OctopusSDK.ConnectUser("user", "", "", "", () => Task.FromResult("dummy"));
        var newLogout = OctopusSDK.BeginDisconnect(id => newId = id);
        Assert.AreNotEqual(oldId, newId);
        var go = new GameObject("DisconnectChannel");
        try
        {
            var channel = go.AddComponent<OctopusSDK.OctopusChannel>();
            channel.OnDisconnectUserCompleted(newId + "\n");
            Assert.IsTrue(newLogout.IsCompleted);
            Assert.IsFalse(oldLogout.IsCompleted);
            channel.OnDisconnectUserCompleted(oldId + "\nold failure");
            Assert.AreEqual("old failure", oldLogout.Exception.InnerException.Message);
        }
        finally { Object.DestroyImmediate(go); }
    }

    [Test]
    public void DisconnectUser_Completes()
    {
        var task = OctopusSDK.DisconnectUser();
        Assert.IsTrue(task.Wait(2000), "DisconnectUser did not complete (hang)");
        Assert.IsTrue(OctopusSDK.Mock.LastCall("DisconnectUser").HasValue);
    }
}
