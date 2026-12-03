import Foundation
@_spi(OctopusWrapper) @_spi(OctopusInternalTesting) import Octopus
import OctopusCore
import OctopusUI
import SwiftUI
import UIKit
import Combine

private let COLOR_SCHEME_TYPE_LIGHT: Int32 = 1
private let COLOR_SCHEME_TYPE_DARK: Int32 = 2
private let PROFILE_FIELD_NICKNAME: Int32 = 0
private let PROFILE_FIELD_BIO: Int32 = 1
private let PROFILE_FIELD_PICTURE: Int32 = 2

private func redactedNativeErrorMessage(_ firstSentence: String, _ failure: Error) -> String {
    // Only fixed enum-case labels may cross the bridge. Never inspect associated values,
    // descriptions, NSError userInfo, or custom type names.
    let category: String?
    switch failure {
    case let error as OctopusConnectUserError:
        switch error {
        case .userBanned: category = "userBanned"
        case .profileError: category = "profileError"
        case .jwtError: category = "jwtError"
        case .communityAccessDenied: category = "communityAccessDenied"
        default: category = nil
        }
    case let error as OctopusSetReactionError:
        switch error {
        case .unknownReaction: category = "unknownReaction"
        case .postNotFound: category = "postNotFound"
        case .notConnected: category = "notConnected"
        case .noNetwork: category = "noNetwork"
        case .serverError: category = "serverError"
        case .other: category = "other"
        @unknown default: category = nil
        }
    case let error as OctopusRefreshEntitlementsError:
        switch error {
        case .noClientTokenProvider: category = "noClientTokenProvider"
        case .userNotConnected: category = "userNotConnected"
        case .noNetwork: category = "noNetwork"
        case .userBanned: category = "userBanned"
        case .serverError: category = "serverError"
        }
    case let error as ClientPostError:
        switch error {
        case .validation: category = "validation"
        case .noNetwork: category = "noNetwork"
        case .serverError: category = "serverError"
        case .other: category = "other"
        }
    default: category = nil
    }
    return category.map { "\(firstSentence) Details: \($0)" } ?? firstSentence
}

private var octopus: OctopusSDK?
// Snapshot of the last successful initialization; community switches keep the host's audio policy.
private var initializedAppManagedAudioSession = false
private weak var presentedViewController: UIViewController?
private let clientUserTokenTimeout: TimeInterval = 60
private let tokenRequestLock = NSLock()
private var nextTokenRequestId: Int32 = 0
// One entry per outstanding request, as on Android: overlapping requests (a connect and a native
// refresh) each wait for their own reply. Removing the entry under the lock lets exactly one of
// the reply, the timeout and a session change resume its continuation.
// Bumped by every session change (initialize, connect, disconnect, reset, stop, community switch):
// a provider handed out before the change answers "" instead of asking the host for a token.
private var tokenSessionGeneration: UInt64 = 0
private var pendingTokenRequests: [Int32: (continuation: CheckedContinuation<String, Never>, timer: DispatchSourceTimer)] = [:]
private var lightColorScheme: OctopusTheme.Colors?
private var darkColorScheme: OctopusTheme.Colors?

private var colorSchemeType: Int32 = 0  // 0 = System, 1 = Light, 2 = Dark
private var navBarUsesPrimaryColor: Bool = false
private var logo: UIImage?
private var appName: String?
private var fonts: OctopusTheme.Fonts?
// Icon overrides from OctopusSDK.SetIcons; nil keeps every native default.
private var icons: OctopusTheme.Assets.Icons?

// Orientation forced on the Octopus UI. 0 = None (follow the game/device), 1 = Portrait, 2 = Landscape.
// Mirrors OctopusThemeSettings.ForcedOrientationType. Read by OctopusHostingController on present.
private var forcedOrientation: Int32 = 0
// Records that we actually armed the forced orientation for the CURRENT presentation. The dismiss-time
// cleanup keys off this, NOT off the mutable forcedOrientation global — otherwise a mid-session change
// to forcedOrientation would skip the cleanup and leave the app mask stuck widened (game never restored).
private var didForceOrientation = false
// The window's interface orientation captured just before forcing, so we can restore the game's own
// orientation on dismiss — correct whether the game is landscape or portrait.
private var preForcedInterfaceOrientation: UIInterfaceOrientation = .unknown

private var octopusController: OctopusHostingController?
// Tracks whether the retained controller currently hosts the main feed. Used to decide
// whether an Open()/OpenPost("") (main-feed) request can reuse it or must rebuild.
private var octopusControllerShowsMainFeed = false
var notSeenNotifCancellable: AnyCancellable?
var groupsCancellable: AnyCancellable?
private var profileCancellable: AnyCancellable?
var eventsCancellable: AnyCancellable?
var communityAccessCancellable: AnyCancellable?
var communityAccessDeniedReasonCancellable: AnyCancellable?

// Toggled from C# (OctopusSdkSetUrlInterceptionEnabled). When false the SDK opens URLs
// itself (in-app browser); when true taps are forwarded to Unity for the host to decide.
private var urlInterceptionEnabled = false
private var profileInterceptionEnabled = false
// Toggled from C# (OctopusSdkSetHasModifyUserHandler) when a host subscribes to or unsubscribes
// from OctopusSDK.OnModifyUser. Gates the activity screen's "Edit my profile" item (#280).
private var modifyUserHandlerPresent = false
private var octopusControllerNavigationMode: Int32 = -1

@_cdecl("OctopusSdkSetProfileInterceptionEnabled")
public func OctopusSdkSetProfileInterceptionEnabled(enabled: Int32) {
    DispatchQueue.main.async {
        profileInterceptionEnabled = enabled != 0
        configureProfileInterception()
    }
}

@_cdecl("OctopusSdkSetHasModifyUserHandler")
public func OctopusSdkSetHasModifyUserHandler(present: Int32) {
    DispatchQueue.main.async {
        modifyUserHandlerPresent = present != 0
        configureProfileEditInterception()
    }
}

private func configureProfileInterception() {
    guard profileInterceptionEnabled else {
        octopus?.set(onNavigateToProfileCallback: nil)
        return
    }
    octopus?.set(onNavigateToProfileCallback: { clientUserId in
        // Dismiss completely so Unity's player loop is resumed before delivering the tap.
        Task { @MainActor in
            await discardLifecycleUI()
            let data = try? JSONSerialization.data(withJSONObject: ["clientUserId": clientUserId])
            if let data, let json = String(data: data, encoding: .utf8) {
                sendUnityMessage("OctopusChannel", "OnNavigateToProfile", json)
            }
        }
    })
}

// "Edit my profile" in the activity screen's overflow menu (#280). The native SDK keeps this hook
// deliberately separate from SSO's `modifyUser`: it is nil-checkable, and the activity screen hides
// the item while it is nil so the entry point never dead-ends. Honour that instead of defeating it
// — wire it only when the host actually subscribed to OctopusSDK.OnModifyUser, otherwise the item
// would render, dismiss the community on tap and deliver to nobody.
//
// This is the choice the Flutter wrapper already ships for the same native hook
// (`hasModifyUserHandler`). Android stays unconditional: one native parameter serves both edit
// paths there, and the native Android SDK requires it in SSO mode with app-managed fields — so a
// Unity host with no OnModifyUser subscriber can still see the item on Android. Documented as a
// known divergence in CHANGELOG.md, exactly as Flutter documents it.
//
// The native SDK applies its own gate on top (Unified Profile active, i.e. the host also set
// NavigateToProfileHandler, and a non-guest connected user).
private func configureProfileEditInterception() {
    guard modifyUserHandlerPresent else {
        octopus?.set(onNavigateToProfileEditCallback: nil)
        return
    }
    octopus?.set(onNavigateToProfileEditCallback: { fieldToEdit in
        // Same shape as the SSO `modifyUser` closure, and as Android, which foregrounds the Unity
        // activity without finishing OctopusUIActivity: leave the community keeping its state,
        // then deliver the field over the OnModifyUser landing pad both callers already use.
        OctopusSdkClose(keepState: true)
        sendUnityMessage("OctopusChannel", "OnModifyUser", fieldToString(fieldToEdit) ?? "")
    })
}

private func decodeNavigationMode(_ code: Int32, profile: Bool = false) -> OctopusNavigationMode {
    // -1 preserves each screen's own default. Unity `Automatic` names the automatic container, `NavigationStack` the navigationStack one.
    if code == 0 || (code == -1 && profile) { return .navigationStack }
    return .automatic
}

// MARK: - Loop-independent lane (reverse P/Invoke)
// The Swift→C# direction. C# registers these once at Initialize; we call them directly (off the
// Unity player loop) for events and the token request, so they work while the loop is paused.
// Signatures must match OctopusSDK.IosBridgeCallbacks.cs (see plan Global Constraints ABI).
// public (not private): these are parameter types of the public @_cdecl OctopusSdkSetBridgeCallbacks,
// and Swift requires a public function's parameter types to be at least as accessible as the function.
public typealias EventCallback = @convention(c) (UnsafePointer<CChar>?) -> Void
public typealias TokenRequestCallback = @convention(c) (UnsafePointer<CChar>?) -> Void
public typealias BridgeShareSignCallback = @convention(c) (UnsafePointer<CChar>?) -> Void
// Synchronous (returns a value): resolves the host's URL-interception strategy off the player loop.
// 0 = HandledByApp, 1 = HandledByOctopus. Mirrors Android's loop-independent resolveUrlStrategy.
public typealias UrlStrategyCallback = @convention(c) (UnsafePointer<CChar>?) -> Int32
private var eventCallback: EventCallback?
private var tokenRequestCallback: TokenRequestCallback?
private var bridgeShareSignCallback: BridgeShareSignCallback?
private var urlStrategyCallback: UrlStrategyCallback?
private enum BridgeShareSignError: Error { case noCallback, hostFailed }

@_cdecl("OctopusSdkSetBridgeCallbacks")
public func OctopusSdkSetBridgeCallbacks(eventCb: EventCallback?, tokenCb: TokenRequestCallback?, signCb: BridgeShareSignCallback?, urlStrategyCb: UrlStrategyCallback?) {
    eventCallback = eventCb
    tokenRequestCallback = tokenCb
    bridgeShareSignCallback = signCb
    urlStrategyCallback = urlStrategyCb
}

// MARK: - Bridge Root View

private struct OctopusBridgeRootView: View {
    let octopus: OctopusSDK
    let navBarTitle: OctopusMainFeedTitle?
    let coloredNavBar: Bool
    let initialScreen: OctopusInitialScreen
    let navigationMode: OctopusNavigationMode
    @Binding var notificationUserInfo: [AnyHashable: Any]?

    var body: some View {
        OctopusHomeScreen(
            octopus: octopus,
            mainFeedNavBarTitle: navBarTitle,
            mainFeedColoredNavBar: coloredNavBar,
            initialScreen: initialScreen,
            navigationMode: navigationMode,
            notificationUserInfo: $notificationUserInfo
        )
    }
}

// Resolve dynamic colors from SwiftUI's effective appearance, including system changes while
// a cached controller is open. A forced appearance is applied outside this environment reader.
private struct OctopusBridgeAppearance: View {
    let content: AnyView
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        content.environment(\.octopusTheme, OctopusTheme(
            colors: resolveColorScheme(useDark: colorScheme == .dark),
            fonts: fonts ?? OctopusTheme.Fonts(),
            assets: .init(logo: logo, icons: icons ?? .init())))
    }
}

// Holds the userInfo for the next presentation. The SwiftUI binding is reset to nil
// by the SDK once the notification has been consumed.
private var pendingNotificationUserInfo: [AnyHashable: Any]?

@_cdecl("OctopusSdkInitialize")
public func OctopusSdkInitialize(
    apiKey: UnsafePointer<Int8>, connectionMode: UnsafePointer<Int8>,
    appManagedFields: UnsafePointer<Int32>, appManagedFieldsCount: Int32,
    apiServerHost: UnsafePointer<Int8>, apiServerPort: Int32,
    initializationOptionsJson: UnsafePointer<Int8>, observationId: Int32, wrapperVersion: UnsafePointer<Int8>
) {
    let key = String(cString: apiKey)
    retireTokenRequests()
    communityDataObservationId = observationId
    guard let connMode = parseConnectionMode(connectionMode, appManagedFields, appManagedFieldsCount) else {
        bindCommunityDataObservation()
        print("[Octopus SDK] Initialization requires SSO connection mode.")
        return
    }
    let hostStr = String(cString: apiServerHost)
    do {
        let optionsJson = String(cString: initializationOptionsJson)
        let optionsData = Data(optionsJson.utf8)
        // Invalid or empty options keep the native default instead of aborting initialization.
        let options = (try? JSONSerialization.jsonObject(with: optionsData)) as? [String: Any]
        let appManagedAudioSession = options?["appManagedAudioSession"] as? Bool ?? false
        let invalidAudioSessionOption = options?["appManagedAudioSession"].map { value in
            guard let number = value as? NSNumber else { return true }
            // NSNumber also bridges JSON numbers to Bool; only JSON booleans are valid options.
            return CFGetTypeID(number) != CFBooleanGetTypeID()
        } ?? false
        if !optionsJson.isEmpty && (options == nil || invalidAudioSessionOption) {
            print("[Octopus SDK] Invalid initialization options; check the C#/Swift bridge.")
        }
        // Custom server host (e.g. a staging endpoint) when provided; otherwise the SDK default (prod).
        let configuration: OctopusSDK.Configuration =
            hostStr.isEmpty ? .init(appManagedAudioSession: appManagedAudioSession)
                            : .init(apiServer: try .init(host: hostStr, port: Int(apiServerPort)),
                                    appManagedAudioSession: appManagedAudioSession)
        communityDataCancellable = nil
        OctopusSDK.setSdkFamily(.unity, version: String(cString: wrapperVersion))
        octopus = try OctopusSDK(apiKey: key, connectionMode: connMode, configuration: configuration)
        initializedAppManagedAudioSession = appManagedAudioSession
        configureLifecycleBridge()
    } catch {
        // Do not echo exception text that may contain a supplied credential.
        bindCommunityDataObservation()
        print("[Octopus SDK] Initialization failed.")
    }
}

private func configureLifecycleBridge() {
    bindCommunityDataObservation()
    configureProfileInterception()
    clearClientPostSession()
    octopus?.set(onNavigateToURLCallback: { url in
        // Resolve the strategy SYNCHRONOUSLY over the loop-independent lane (mirrors Android's
        // resolveUrlStrategy): the host's NavigateToUrlHandler runs in C# off the player loop, so
        // it works while Octopus is shown and the loop is paused — no UnitySendMessage round-trip,
        // no tearing down the UI to flush it. Codes match UrlOpeningStrategy.
        guard urlInterceptionEnabled, let resolve = urlStrategyCallback else {
            return .handledByOctopus
        }
        let urlString = url.absoluteString
        let strategy = urlString.withCString { resolve($0) }
        if strategy == 0 {
            // HandledByApp → the host takes over: leave the community (dismiss resumes the loop).
            OctopusSdkClose(keepState: true)
        } else {
            // HandledByOctopus → open the device's system browser; the community STAYS open
            // (matches Android's openUrlInOctopus). Return .handledByApp below so the SDK does not
            // also open its own in-app browser.
            urlString.withCString { OctopusSdkOpenUrlInOctopus(url: $0) }
        }
        return .handledByApp
    })
    octopus?.set(displayClientObjectCallback: { objectId in
        // Always a "leave Octopus" action → dismiss (resumes the loop), then notify.
        OctopusSdkClose(keepState: true)
        sendUnityMessage("OctopusChannel", "OnNavigateToClientObject", objectId)
    })
    octopus?.set(groupAccessDeniedCallback: { groupId in
        sendUnityMessage("OctopusChannel", "OnGroupAccessDenied", groupId)
    })
    configureProfileEditInterception()
    // Unity's Bundle.main doesn't include .lproj folders for all languages,
    // so the SDK's default language detection (Bundle.main.preferredLocalizations)
    // returns "en" regardless of the device language.
    // Override with the actual device locale so gRPC Accept-Language header is correct.
    octopus?.overrideDefaultLocale(with: Locale.current)
    notSeenNotifCancellable = octopus?.$notSeenNotificationsCount.sink { count in
        sendUnityMessage("OctopusChannel", "OnNotSeenNotificationsCount", String(count) )
    }
    profileCancellable?.cancel()
    profileCancellable = octopus?.$profile.sink { profile in
        sendUnityMessage("OctopusChannel", "OnProfileChanged", profileToJson(profile))
    }
    groupsCancellable = octopus?.$groups.sink { groups in
        sendUnityMessage("OctopusChannel", "OnGroupsChanged", groupsToJson(groups))
    }
    communityAccessCancellable = octopus?.$hasAccessToCommunity.sink { hasAccess in
        sendUnityMessage("OctopusChannel", "OnHasAccessToCommunity", hasAccess ? "true" : "false")
    }
    communityAccessDeniedReasonCancellable = octopus?.$communityAccessDeniedReason.sink { reason in
        sendUnityMessage("OctopusChannel", "OnCommunityAccessDeniedReason",
                         communityAccessDeniedReasonWireValue(reason))
    }
    eventsCancellable = octopus?.eventPublisher.sink { event in
        let json = eventToJson(event)
        // Loop-independent lane: delivers even while the Octopus UI is up and the loop is paused.
        if let cb = eventCallback {
            json.withCString { cb($0) }
        } else {
            sendUnityMessage("OctopusChannel", "OnOctopusEventJson", json)
        }
    }
}

private func parseConnectionMode(
    _ connectionMode: UnsafePointer<Int8>, _ fieldsPtr: UnsafePointer<Int32>, _ fieldsCount: Int32
) -> Octopus.ConnectionMode? {
    guard String(cString: connectionMode) == "sso" else { return nil }
    let fieldsBuf = UnsafeBufferPointer(
        start: fieldsPtr,
        count: Int(fieldsCount)
    )
    let fields: Set<Octopus.ConnectionMode.SSOConfiguration.ProfileField> =
        Set(
            fieldsBuf.compactMap { fieldValue in
                switch fieldValue {
                case PROFILE_FIELD_NICKNAME:
                    return .nickname
                case PROFILE_FIELD_BIO:
                    return .bio
                case PROFILE_FIELD_PICTURE:
                    return .picture
                default:
                    return nil
                }
            })
    return .sso(
        .init(
            appManagedFields: fields,
            loginRequired: {
                OctopusSdkClose(keepState: true)
                sendUnityMessage("OctopusChannel", "OnLoginRequired", "")
            },
            modifyUser: { fieldToEdit in
                let field = fieldToString(fieldToEdit) ?? ""
                OctopusSdkClose(keepState: true)
                sendUnityMessage("OctopusChannel", "OnModifyUser", field)
            },
        )
    )
}

private func fieldToString(_ profileField: Octopus.ConnectionMode.SSOConfiguration.ProfileField?) -> String?
{
    switch profileField {
    case .nickname:
        return "NICKNAME"
    case .bio:
        return "BIO"
    case .picture:
        return "PICTURE"
    default:
        return nil
    }
}

@_cdecl("OctopusSdkOpen")
public func OctopusSdkOpen(payloadJson: UnsafePointer<Int8>, navigationMode: Int32) {
    let json = String(cString: payloadJson)
    presentHome(initialScreen: .mainFeed, payloadJson: json.isEmpty ? nil : json, navigationMode: navigationMode)
}

@_cdecl("OctopusSdkOpenGroup")
public func OctopusSdkOpenGroup(groupId: UnsafePointer<Int8>, navigationMode: Int32) {
    let gid = String(cString: groupId)
    presentHome(initialScreen: gid.isEmpty ? .mainFeed : .group(.init(groupId: gid)), payloadJson: nil, navigationMode: navigationMode)
}

@_cdecl("OctopusSdkOpenPost")
public func OctopusSdkOpenPost(postId: UnsafePointer<Int8>, navigationMode: Int32) {
    let pid = String(cString: postId)
    presentHome(initialScreen: pid.isEmpty ? .mainFeed : .post(.init(postId: pid)), payloadJson: nil, navigationMode: navigationMode)
}

// Entry points, reverse callbacks and image loading run on different threads. A presentation
// owns both its cancellable preparation task and every signing continuation it has registered.
private final class ComposerPresentation: @unchecked Sendable {
    private static let lock = NSLock()
    private static var current: ComposerPresentation?
    private var preparation: Task<Void, Never>?
    private var requests: [String: CheckedContinuation<String?, Error>] = [:]

    @discardableResult
    static func begin(_ prepare: (@Sendable (ComposerPresentation) async -> Void)? = nil) -> ComposerPresentation {
        let next = ComposerPresentation()
        let previous = lock.withLock {
            let previous = current
            current = next
            if let prepare { next.preparation = Task { await prepare(next) } }
            return previous
        }
        previous?.cancel()
        return next
    }

    static func retire(_ owner: ComposerPresentation? = nil, draftsOnly: Bool = false) {
        let previous = lock.withLock { () -> ComposerPresentation? in
            guard owner == nil || current === owner else { return nil }
            if draftsOnly && current?.preparation == nil { return nil }
            defer { current = nil }
            return current
        }
        previous?.cancel()
    }

    var isCurrent: Bool { Self.lock.withLock { Self.current === self } }

    private func cancel() {
        let pending = Self.lock.withLock {
            defer { requests.removeAll() }
            return Array(requests.values)
        }
        preparation?.cancel()
        for reply in pending { reply.resume(throwing: CancellationError()) }
    }

    func sign(_ fingerprint: String, signerId: String) async throws -> String? {
        guard let callback = bridgeShareSignCallback else { return nil }
        let id = UUID().uuidString
        return try await withCheckedThrowingContinuation { continuation in
            let registered = Self.lock.withLock {
                guard Self.current === self else { return false }
                requests[id] = continuation
                return true
            }
            guard registered else {
                continuation.resume(throwing: CancellationError())
                return
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + 60) { Self.reply(id, token: nil) }
            "\(signerId)\n\(id)\n\(fingerprint)".withCString { callback($0) }
        }
    }

    static func reply(_ id: String, token: String?) {
        let continuation = lock.withLock { current?.requests.removeValue(forKey: id) }
        continuation?.resume(returning: token)
    }
}

@_cdecl("OctopusSdkOpenCreatePost")
public func OctopusSdkOpenCreatePost(
    text: UnsafePointer<Int8>, topicId: UnsafePointer<Int8>, imagePathsJson: UnsafePointer<Int8>,
    ctaLabelJson: UnsafePointer<Int8>, ctaUrl: UnsafePointer<Int8>, signerId: UnsafePointer<Int8>, navigationMode: Int32
) {
    let textStr = String(cString: text)
    let topicStr = String(cString: topicId)
    let paths = imagePathsFromJson(String(cString: imagePathsJson))
    let ctaLabelStr = String(cString: ctaLabelJson)
    let ctaUrlStr = String(cString: ctaUrl)
    let signer = String(cString: signerId)
    ComposerPresentation.begin { presentation in
        // An image that cannot be read is left out, as the single image was before.
        var images: [Data] = []
        for path in paths {
            guard !Task.isCancelled else { return }
            if let data = await fetchImageData(fromPathOrUrl: path) { images.append(data) }
        }

        // CTA marshalling guarantees both fields are set together (or both empty). A label the native
        // SDK refuses leaves the CTA out, as the Kotlin bridge does.
        var cta: OctopusPrefilledPost.CTA? = nil
        if !ctaLabelStr.isEmpty, !ctaUrlStr.isEmpty, let url = URL(string: ctaUrlStr) {
            do {
                if let label = try localizedTextFromJson(ctaLabelStr) {
                    cta = try OctopusPrefilledPost.CTA(url: url, localizedLabel: label)
                }
            } catch {
                print("OctopusSdkOpenCreatePost: invalid CTA (\(error)); dropping CTA")
            }
        }

        let sign: (@Sendable (String) async throws -> String?)?
        if signer.isEmpty {
            sign = nil
        } else {
            sign = { try await presentation.sign($0, signerId: signer) }
        }

        // Since iOS 1.13.0 text and images are both optional, so a topic-only (or CTA-only)
        // request builds a real payload instead of being downgraded to the empty editor —
        // same shape as the Kotlin bridge's openCreatePost. init still throws on content
        // that fails the editor's publish-time validation; see makePrefilledPost.
        //
        // A fully empty request (OpenCreatePost() with no prefill) must stay `nil`: iOS
        // records the post's creationSource from the presence of the prefilled object
        // (nil → user, non-nil → prefilledFromClient), whereas Android derives it from the
        // content — so a non-nil empty prefill would make a blank editor report
        // prefilledFromClient on iOS only.
        let info: OctopusInitialScreen.CreatePostScreenInfo
        if textStr.isEmpty, images.isEmpty, topicStr.isEmpty, cta == nil {
            info = .init(prefilledPost: nil)
        } else {
            info = .init(prefilledPost: makePrefilledPost(
                text: textStr.isEmpty ? nil : textStr, images: images,
                topicId: topicStr.isEmpty ? nil : topicStr, cta: cta, sign: sign))
        }
        presentHome(initialScreen: .createPost(info), payloadJson: nil, navigationMode: navigationMode,
                    composer: presentation)
    }
}

// The OctopusLocalizedText JSON C# sends: {"text":"…"} when auto-translated,
// {"defaultLanguage":"en","texts":{"en":"…","fr":"…"}} when given per language, the tags as the app wrote
// them. nil for an empty or malformed wire, or an empty auto-translated text. The only conversion is the
// one the Kotlin bridge makes too: "_" read as "-" (a hyphenated identifier keeps its script), then
// Locale(identifier:); the native perLanguage validates and throws OctopusLocalizedText.ValidationError.
// Two tags giving the same Locale cannot both be kept in its dictionary: they are refused rather than
// one text being dropped, with what the native SDK reports for them: emptyLanguage for a locale without
// a language ("", "und"), duplicateLanguage otherwise.
func localizedTextFromJson(_ json: String) throws -> OctopusLocalizedText? {
    guard let data = json.data(using: .utf8),
          let row = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
    return try localizedText(from: row)
}

func localizedText(from row: [String: Any]) throws -> OctopusLocalizedText? {
    guard let rawTexts = row["texts"] as? [String: Any] else {
        guard let text = row["text"] as? String, !text.isEmpty else { return nil }
        return .autoTranslated(text)
    }
    var texts: [Locale: String] = [:]
    // Sorted, so the duplicate reported does not depend on the order of the dictionary.
    for (tag, text) in rawTexts.sorted(by: { $0.key < $1.key }) {
        let locale = localeFromTag(tag)
        guard texts.updateValue(text as? String ?? "", forKey: locale) == nil else {
            guard let code = languageCode(of: locale) else {
                throw OctopusLocalizedText.ValidationError(kind: .emptyLanguage)
            }
            throw OctopusLocalizedText.ValidationError(kind: .duplicateLanguage, languageCode: code)
        }
    }
    return try .perLanguage(texts, defaultLanguage: localeFromTag(row["defaultLanguage"] as? String ?? ""))
}

func localeFromTag(_ tag: String) -> Locale {
    Locale(identifier: tag.replacingOccurrences(of: "_", with: "-"))
}

// The code the native SDK sends for a locale (language, script, region of its identifier), for the
// duplicateLanguage this bridge raises itself; nil for a locale without a language ("" or "und", which
// the native SDK refuses as emptyLanguage).
private func languageCode(of locale: Locale) -> String? {
    let components = Locale.components(fromIdentifier: locale.identifier)
    let language = components[NSLocale.Key.languageCode.rawValue] ?? ""
    guard !language.isEmpty, language.lowercased() != "und" else { return nil }
    let parts = [components[NSLocale.Key.languageCode.rawValue],
                 components[NSLocale.Key.scriptCode.rawValue],
                 components[NSLocale.Key.countryCode.rawValue]]
    let code = parts.compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: "-")
    return code.isEmpty ? nil : code
}

// The wire name of a native OctopusLocalizedText.ValidationError kind, as C# reads it; nil for a kind
// this bridge does not know, which C# reports without a kind.
func localizedTextErrorKind(_ error: OctopusLocalizedText.ValidationError) -> String? {
    switch error.kind {
    case .emptyTexts: return "emptyTexts"
    case .blankText: return "blankText"
    case .emptyLanguage: return "emptyLanguage"
    case .duplicateLanguage: return "duplicateLanguage"
    case .defaultLanguageMissing: return "defaultLanguageMissing"
    @unknown default: return nil
    }
}

// The JSON array of local paths C# sends ("[]" when there is no image); empty entries are dropped.
func imagePathsFromJson(_ json: String) -> [String] {
    guard let data = json.data(using: .utf8),
          let paths = (try? JSONSerialization.jsonObject(with: data)) as? [Any] else { return [] }
    return paths.compactMap { $0 as? String }.filter { !$0.isEmpty }
}

// The native prefilled post for these fields, or nil when even the image-less payload is refused.
// iOS validates the images eagerly (decode, size, ratio), unlike Android, whose editor drops only
// the image it cannot use. So a refused payload is built again with the images that pass on their
// own; when that fails too, the text was the problem and the editor opens empty.
// TooManyImagesError only guards a native maximum that moved, since C# refuses more images first
// (OctopusPrefilledPostMarshal): the first `max` images are kept.
func makePrefilledPost(
    text: String?, images: [Data], topicId: String?, cta: OctopusPrefilledPost.CTA?,
    sign: (@Sendable (_ bridgeFingerprint: String) async throws -> String?)?
) -> OctopusPrefilledPost? {
    do {
        return try OctopusPrefilledPost(text: text, images: images, topicId: topicId, cta: cta, sign: sign)
    } catch let error as OctopusPrefilledPost.TooManyImagesError {
        print("OctopusSdkOpenCreatePost: \(error.count) images, keeping the first \(error.max)")
        return makePrefilledPost(text: text, images: Array(images.prefix(error.max)), topicId: topicId,
                                 cta: cta, sign: sign)
    } catch {
        let usable = images.filter { (try? OctopusPrefilledPost(images: [$0])) != nil }
        do {
            let prefilled = try OctopusPrefilledPost(text: text, images: usable, topicId: topicId, cta: cta, sign: sign)
            print("OctopusSdkOpenCreatePost: \(images.count - usable.count) image(s) rejected (\(error)); opening the editor without them")
            return prefilled
        } catch {
            print("OctopusSdkOpenCreatePost: invalid prefilled post (\(error)); opening empty editor")
            return nil
        }
    }
}

@_cdecl("OctopusSdkSetUrlInterceptionEnabled")
public func OctopusSdkSetUrlInterceptionEnabled(enabled: Int32) {
    urlInterceptionEnabled = enabled != 0
}

@_cdecl("OctopusSdkOpenUrlInOctopus")
public func OctopusSdkOpenUrlInOctopus(url: UnsafePointer<Int8>) {
    let urlStr = String(cString: url)
    guard let urlObj = URL(string: urlStr) else { return }
    DispatchQueue.main.async {
        UIApplication.shared.open(urlObj)
    }
}

@_cdecl("OctopusSdkOpenProfile")
public func OctopusSdkOpenProfile(clientUserId: UnsafePointer<Int8>, navigationMode: Int32) {
    let id = String(cString: clientUserId).trimmingCharacters(in: .whitespacesAndNewlines)
    presentHome(initialScreen: .mainFeed, payloadJson: nil, navigationMode: navigationMode,
                opensProfile: true, profileClientUserId: id.isEmpty ? nil : id)
}

@_cdecl("OctopusSdkOpenActivity")
public func OctopusSdkOpenActivity(navigationMode: Int32) {
    let presentation = ComposerPresentation.begin()
    DispatchQueue.main.async {
        var screen: OctopusInitialScreen = .mainFeed
        // `core` is package-visible in the Swift SDK; same reflection as React Native and
        // the debug config endpoint below, confined to reading the current profile id.
        // The lookup is invisible to the compiler, so a rename in the Swift SDK would turn
        // Open Activity into Open Main Feed silently: report it instead of failing quietly.
        // A missing profile is NOT that case — it is the legitimate "not connected yet" path,
        // and Android behaves the same way (OctopusUIActivity navigates nowhere without one).
        if let sdk = octopus {
            if let core = Mirror(reflecting: sdk).children.first(where: { $0.label == "core" })?.value as? OctopusSDKCore {
                if let id = core.profileRepository.profile?.id {
                    screen = .activity(.init(profileId: id))
                }
            } else {
                print("OctopusSdkOpenActivity: Could not reach the SDK core; opening the main feed instead.")
            }
        }
        // `octopus == nil` needs no log here: presentHome reports "SDK not initialized" and bails.
        presentHome(initialScreen: screen, payloadJson: nil, navigationMode: navigationMode, composer: presentation)
    }
}

/// One member's activity (posts-only), by Octopus profile id or by host client user id — the
/// two public `ActivityScreenInfo` initializers. C# guarantees exactly one nonempty id
/// (`OctopusCommunityMemberId`); ids are forwarded as sent, like the Kotlin `openMemberActivity`.
/// Neither id opens the main feed, not the connected user's activity: the caller named a member.
@_cdecl("OctopusSdkOpenMemberActivity")
public func OctopusSdkOpenMemberActivity(profileId: UnsafePointer<CChar>?, clientUserId: UnsafePointer<CChar>?,
                                         navigationMode: Int32) {
    let profile = profileId.map { String(cString: $0) } ?? ""
    let client = clientUserId.map { String(cString: $0) } ?? ""
    let screen: OctopusInitialScreen
    if !profile.isEmpty {
        screen = .activity(.init(profileId: profile))
    } else if !client.isEmpty {
        screen = .activity(.init(clientUserId: client))
    } else {
        print("OctopusSdkOpenMemberActivity: no member id; opening the main feed instead.")
        screen = .mainFeed
    }
    presentHome(initialScreen: screen, payloadJson: nil, navigationMode: navigationMode)
}

private func presentHome(initialScreen: OctopusInitialScreen, payloadJson: String?,
                         navigationMode: Int32 = -1, opensProfile: Bool = false,
                         profileClientUserId: String? = nil, composer: ComposerPresentation = ComposerPresentation.begin()) {
    // Decode the octopus payload (if any) into the userInfo["data"] shape the SDK expects.
    var userInfo: [AnyHashable: Any]? = nil
    if let payloadJson,
       let data = payloadJson.data(using: .utf8),
       let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
        userInfo = ["data": obj]
    }

    DispatchQueue.main.async {
        guard composer.isCurrent else { return }
        // Reuse the existing controller only when re-opening the main feed AND it already
        // hosts the main feed (preserves the user's place on close/reopen). A specific
        // destination, a notification payload, or a main-feed request that follows a
        // non-feed screen (e.g. the create-post composer) rebuilds it — otherwise a stale
        // screen would be re-presented.
        let wantsMainFeed = !opensProfile && (userInfo == nil) && isMainFeed(initialScreen)
        if !wantsMainFeed || !octopusControllerShowsMainFeed || octopusControllerNavigationMode != navigationMode {
            octopusController?.dismiss(animated: false)
            octopusController = nil
        }
        guard let sdk = octopus else {
            print("OctopusSdkOpen: SDK not initialized. Call OctopusSdkInitialize first.")
            return
        }
        guard let presentingVC = topViewController() else { return }

        pendingNotificationUserInfo = userInfo

        if octopusController == nil {
            let navBarTitle: OctopusMainFeedTitle?
            if logo != nil {
                navBarTitle = OctopusMainFeedTitle(content: .logo, placement: .leading)
            } else if let name = appName, !name.isEmpty {
                navBarTitle = OctopusMainFeedTitle(content: .text(.init(text: name)), placement: .leading)
            } else {
                navBarTitle = nil
            }
            // When a notification is pending, it drives navigation — keep initialScreen .mainFeed.
            let effectiveScreen: OctopusInitialScreen = (userInfo != nil) ? .mainFeed : initialScreen

            let root = OctopusBridgeRootView(
                octopus: sdk,
                navBarTitle: navBarTitle,
                coloredNavBar: navBarUsesPrimaryColor,
                initialScreen: effectiveScreen,
                navigationMode: decodeNavigationMode(navigationMode),
                notificationUserInfo: Binding(
                    get: { pendingNotificationUserInfo },
                    set: { pendingNotificationUserInfo = $0 }
                )
            )
            let view: AnyView
            if opensProfile {
                // OctopusHomeScreen on its .profile initial screen, exactly what the deprecated native
                // OctopusProfileScreen now builds: like every initial screen, it is replaced by the access
                // denied screen when the user cannot access the community.
                let profile: OctopusInitialScreen.ProfileScreenInfo =
                    profileClientUserId.map { .init(clientUserId: $0) } ?? .currentUser
                view = AnyView(OctopusHomeScreen(
                    octopus: sdk, initialScreen: .profile(profile),
                    navigationMode: decodeNavigationMode(navigationMode, profile: true),
                    navBarLeadingAction: .close(onTap: { OctopusSdkClose() })
                ))
            } else {
                view = AnyView(root)
            }
            let forcedScheme: ColorScheme? = colorSchemeType == COLOR_SCHEME_TYPE_LIGHT ? .light
                : colorSchemeType == COLOR_SCHEME_TYPE_DARK ? .dark : nil
            let appearance = OctopusBridgeAppearance(content: view)
            let themedView: AnyView
            if let forcedScheme = forcedScheme {
                themedView = AnyView(appearance.environment(\.colorScheme, forcedScheme))
            } else {
                themedView = AnyView(appearance)
            }
            octopusController = OctopusHostingController(rootView: themedView)
            octopusController?.overrideUserInterfaceStyle = forcedScheme == .dark ? .dark
                : forcedScheme == .light ? .light : .unspecified
            octopusControllerNavigationMode = navigationMode
            octopusController?.modalPresentationStyle = .fullScreen
            octopusControllerShowsMainFeed = !opensProfile && isMainFeed(effectiveScreen)
        }

        octopusController?.composer = composer
        if octopusController?.presentingViewController == nil {
            // Force orientation (if configured) BEFORE presenting, so UIKit's presentation-time
            // orientation query already sees the widened app mask (avoids the shouldAutorotate
            // assert). Capture the game's current orientation first, to restore it on dismiss.
            if let mask = forcedOrientationMask() {
                preForcedInterfaceOrientation =
                    presentingVC.view.window?.windowScene?.interfaceOrientation ?? .unknown
                didForceOrientation = true
                OctopusSetForcedOrientationMask(UInt(mask.rawValue))
            }
            presentingVC.present(octopusController!, animated: true)
        }
    }
}

/// The wire value of a native access denied reason: the Android enum name, empty for no reason. A case a
/// newer native SDK adds goes out as UNKNOWN, which is also what C# maps any name it does not know to.
private func communityAccessDeniedReasonWireValue(_ reason: OctopusCommunityAccessDeniedReason?) -> String {
    guard let reason else { return "" }
    switch reason {
    case .notInCohort: return "NOT_IN_COHORT"
    case .communityTemporarilyDisabled: return "COMMUNITY_TEMPORARILY_DISABLED"
    case .communityClosed: return "COMMUNITY_CLOSED"
    case .memberExcluded: return "MEMBER_EXCLUDED"
    case .accountBanned: return "ACCOUNT_BANNED"
    case .accountDeleted: return "ACCOUNT_DELETED"
    case .unknown: return "UNKNOWN"
    @unknown default: return "UNKNOWN"
    }
}

private func isMainFeed(_ screen: OctopusInitialScreen) -> Bool {
    if case .mainFeed = screen { return true }
    return false
}

@_cdecl("OctopusSdkClose")
public func OctopusSdkClose(keepState: Bool = true) {
    ComposerPresentation.retire()
    DispatchQueue.main.async {
        octopusController?.dismiss(animated: true)
        if !keepState {
            octopusController = nil
            pendingNotificationUserInfo = nil
        }
    }
}

// MARK: - Community data (#167)

private var communityDataCancellable: AnyCancellable?
private var observingCommunityData = false
private var communityDataProfileId: String?
private var communityDataClientUserId: String?
// The C# generation of the latest Initialize, SwitchCommunity or StartObservingCommunityData call.
// A switch rebinds when it completes, after an await: reading the id then, instead of the one its
// call carried, keeps a member the host started observing during the switch (the C# filter drops
// snapshots tagged with an older generation).
private var communityDataObservationId: Int32 = 0

private func communityDataToJson(_ data: OctopusCommunityData?) -> String {
    guard let data else { return "null" }
    var fields: [String: Any] = [
        "profileId": data.profileId,
        "messageCount": data.messageCount.map { $0 as Any } ?? NSNull(),
        "gamification": NSNull()
    ]
    if let standing = data.gamification {
        fields["gamification"] = [
            "level": standing.level,
            "score": standing.score.map { $0 as Any } ?? NSNull()
        ] as [String: Any]
    }
    guard let bytes = try? JSONSerialization.data(withJSONObject: fields),
          let json = String(data: bytes, encoding: .utf8) else { return "null" }
    return json
}

private func bindCommunityDataObservation() {
    communityDataCancellable = nil
    let observationId = communityDataObservationId
    guard observingCommunityData, let sdk = octopus else { return }
    let publisher: AnyPublisher<OctopusCommunityData?, Never>
    if let profileId = communityDataProfileId {
        publisher = sdk.communityDataPublisher(profileId: profileId)
    } else if let clientUserId = communityDataClientUserId {
        publisher = sdk.communityDataPublisher(clientUserId: clientUserId)
    } else { return }
    communityDataCancellable = publisher.sink { data in
        sendUnityMessage("OctopusChannel", "OnCommunityDataChanged", "\(observationId)\n\(communityDataToJson(data))")
    }
}

private func stopCommunityDataObservation() {
    observingCommunityData = false
    communityDataProfileId = nil
    communityDataClientUserId = nil
    communityDataCancellable = nil
}

private func isValidCommunityMemberId(_ profileId: String?, _ clientUserId: String?) -> Bool {
    (profileId != nil) != (clientUserId != nil) && profileId != "" && clientUserId != ""
}

@_cdecl("OctopusSdkStartObservingCommunityData")
public func OctopusSdkStartObservingCommunityData(observationId: Int32, profileId: UnsafePointer<CChar>?, clientUserId: UnsafePointer<CChar>?) {
    // Copy borrowed nullable C strings before scheduling work.
    let profile = profileId.map { String(cString: $0) }
    let client = clientUserId.map { String(cString: $0) }
    guard isValidCommunityMemberId(profile, client) else { return }
    onMainSync {
        communityDataProfileId = profile
        communityDataClientUserId = client
        observingCommunityData = true
        communityDataObservationId = observationId
        bindCommunityDataObservation()
    }
}

@_cdecl("OctopusSdkStopObservingCommunityData")
public func OctopusSdkStopObservingCommunityData() {
    onMainSync { stopCommunityDataObservation() }
}

@_cdecl("OctopusSdkFetchCommunityData")
public func OctopusSdkFetchCommunityData(requestId: Int32, profileId: UnsafePointer<CChar>?, clientUserId: UnsafePointer<CChar>?) {
    let profile = profileId.map { String(cString: $0) }
    let client = clientUserId.map { String(cString: $0) }
    Task { @MainActor in
        guard let sdk = octopus else {
            sendUnityMessage("OctopusChannel", "OnFetchCommunityDataError", "\(requestId)\nSDK is not initialized.")
            return
        }
        guard isValidCommunityMemberId(profile, client) else {
            sendUnityMessage("OctopusChannel", "OnFetchCommunityDataError", "\(requestId)\nExactly one nonempty member id is required.")
            return
        }
        do {
            let data: OctopusCommunityData?
            if let profile {
                data = try await sdk.fetchCommunityData(profileId: profile)
            } else if let client {
                data = try await sdk.fetchCommunityData(clientUserId: client)
            } else { return }
            sendUnityMessage("OctopusChannel", "OnFetchCommunityDataResult", "\(requestId)\n\(communityDataToJson(data))")
        } catch {
            // Keep exception descriptions and underlying errors out of host callbacks.
            let message = "Could not fetch community data."
            sendUnityMessage("OctopusChannel", "OnFetchCommunityDataError", "\(requestId)\n\(message)")
        }
    }
}

// MARK: - Lifecycle (#161)

// Finish dismissal before releasing a controller: viewDidDisappear restores Unity's loop/orientation.
@MainActor
private func discardLifecycleUI() async {
    if let controller = octopusController, controller.presentingViewController != nil {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            controller.dismiss(animated: false) { continuation.resume() }
        }
    }
    octopusController = nil
    octopusControllerShowsMainFeed = false
    pendingNotificationUserInfo = nil
}

@_cdecl("OctopusSdkSwitchCommunity")
public func OctopusSdkSwitchCommunity(
    requestId: Int32, apiKey: UnsafePointer<Int8>, connectionMode: UnsafePointer<Int8>,
    appManagedFields: UnsafePointer<Int32>, appManagedFieldsCount: Int32,
    apiServerHost: UnsafePointer<Int8>, apiServerPort: Int32, observationId: Int32, wrapperVersion: UnsafePointer<Int8>
) {
    // Copy borrowed C strings/arrays before crossing the asynchronous boundary.
    let key = String(cString: apiKey)
    communityDataObservationId = observationId
    guard let mode = parseConnectionMode(connectionMode, appManagedFields, appManagedFieldsCount) else {
        bindCommunityDataObservation()
        sendUnityMessage("OctopusChannel", "OnLifecycleError", "\(requestId)\nCommunity switch requires SSO connection mode.")
        return
    }
    let hostStr = String(cString: apiServerHost)
    let port = Int(apiServerPort)
    let version = String(cString: wrapperVersion)
    retireTokenRequests()
    Task { @MainActor in
        clearClientPostSession()
        await discardLifecycleUI()
        do {
            communityDataCancellable = nil
            // Same rule as OctopusSdkInitialize: empty host = the SDK default (prod). Without it
            // a switch from a custom host silently lands on production (issue #391).
            let configuration: OctopusSDK.Configuration =
                hostStr.isEmpty ? .init(appManagedAudioSession: initializedAppManagedAudioSession)
                                : .init(apiServer: try .init(host: hostStr, port: port),
                                        appManagedAudioSession: initializedAppManagedAudioSession)
            OctopusSDK.setSdkFamily(.unity, version: version)
            if let current = octopus {
                try await current.switchCommunity(apiKey: key, connectionMode: mode,
                                                  configuration: configuration)
            } else {
                octopus = try OctopusSDK(apiKey: key, connectionMode: mode, configuration: configuration)
            }
            configureLifecycleBridge()
            sendUnityMessage("OctopusChannel", "OnLifecycleResult", "\(requestId)\n")
        } catch {
            // Do not echo exception text that may contain a supplied credential.
            bindCommunityDataObservation()
            sendUnityMessage("OctopusChannel", "OnLifecycleError", "\(requestId)\nCommunity switch failed.")
        }
    }
}

@_cdecl("OctopusSdkReset")
public func OctopusSdkReset(requestId: Int32) {
    retireTokenRequests()
    enqueueUserOperation { @MainActor in
        clearClientPostSession()
        stopCommunityDataObservation()
        await discardLifecycleUI()
        do {
            try await octopus?.disconnectUser()
            sendUnityMessage("OctopusChannel", "OnLifecycleResult", "\(requestId)\n")
        } catch {
            let message = "Reset failed."
            sendUnityMessage("OctopusChannel", "OnLifecycleError", "\(requestId)\n\(message)")
        }
    }
}

@_cdecl("OctopusSdkStop")
public func OctopusSdkStop(requestId: Int32) {
    retireTokenRequests()
    enqueueUserOperation { @MainActor in
        clearClientPostSession()
        stopCommunityDataObservation()
        await discardLifecycleUI()
        // iOS has no public stop primitive. Best-effort disconnect, then release bridge ownership.
        do { try await octopus?.disconnectUser() }
        catch { print("[Octopus SDK] Stop: disconnection failed; releasing SDK instance.") }
        notSeenNotifCancellable = nil
        groupsCancellable = nil
        profileCancellable = nil
        eventsCancellable = nil
        communityAccessCancellable = nil
        communityAccessDeniedReasonCancellable = nil
        octopus = nil
        sendUnityMessage("OctopusChannel", "OnLifecycleResult", "\(requestId)\n")
    }
}

private final class ClientUserTokenTimeoutState: @unchecked Sendable {
    static let connecting = TaskLocal<ClientUserTokenTimeoutState?>(wrappedValue: nil)

    private let lock = NSLock()
    private var timedOut = false

    var didTimeOut: Bool { lock.withLock { timedOut } }

    func markTimedOut() {
        lock.withLock { timedOut = true }
    }
}

// Ends the current SSO session on the bridge side, as Android's UserConnections.cancel(): every
// pending request answers "" now, and a late host reply to one of them is ignored. Returns the
// generation a provider created for the next session must carry.
@discardableResult
private func retireTokenRequests(keepNavigation: Bool = false) -> UInt64 {
    ComposerPresentation.retire(draftsOnly: keepNavigation)
    tokenRequestLock.lock()
    tokenSessionGeneration &+= 1
    let generation = tokenSessionGeneration
    let retired = Array(pendingTokenRequests.values)
    pendingTokenRequests.removeAll()
    tokenRequestLock.unlock()
    for pending in retired {
        pending.timer.cancel()
        pending.continuation.resume(returning: "")
    }
    return generation
}

private func tokenSessionIsCurrent(_ generation: UInt64) -> Bool {
    tokenRequestLock.lock()
    defer { tokenRequestLock.unlock() }
    return generation == tokenSessionGeneration
}

private func requestClientUserToken(connectionId: Int32, generation: UInt64) async -> String {
    // Native refreshes and re-login also use this provider in their own tasks.
    let timeoutState = ClientUserTokenTimeoutState.connecting.get()
    return await withCheckedContinuation { continuation in
        // Register before calling C#, which can reply synchronously with a completed task.
        tokenRequestLock.lock()
        guard generation == tokenSessionGeneration else {
            // A provider kept by native work after its session ended.
            tokenRequestLock.unlock()
            continuation.resume(returning: "")
            return
        }
        // Created only once registration is certain: an inactive source must not be released.
        let timer = DispatchSource.makeTimerSource(flags: .strict, queue: .global())
        nextTokenRequestId &+= 1
        let requestId = nextTokenRequestId
        pendingTokenRequests[requestId] = (continuation, timer)
        timer.schedule(deadline: .now() + clientUserTokenTimeout)
        timer.setEventHandler {
            completeTokenRequest(requestId, token: "", timeoutState: timeoutState)
        }
        timer.activate()
        tokenRequestLock.unlock()

        // The reverse callback works while the Unity player loop is paused.
        let payload = "\(connectionId)\n\(requestId)\n\(timeoutState != nil)"
        if let cb = tokenRequestCallback {
            payload.withCString { cb($0) }
        } else {
            sendUnityMessage("OctopusChannel", "OnTokenRequested", payload)
        }
    }
}

private func completeTokenRequest(
    _ requestId: Int32, token: String, timeoutState: ClientUserTokenTimeoutState? = nil
) {
    tokenRequestLock.lock()
    // Whichever of the reply, the timeout and retireTokenRequests takes the entry first resumes
    // it; the others find nothing. A reply to an unknown, answered or retired id is ignored.
    guard let pending = pendingTokenRequests.removeValue(forKey: requestId) else {
        tokenRequestLock.unlock()
        return
    }
    tokenRequestLock.unlock()
    pending.timer.cancel()
    timeoutState?.markTimedOut()
    pending.continuation.resume(returning: token)
}

// Serialize the native account mutations. Avatar loads run outside this queue so a stalled
// download never delays logout. A logout submitted during an exchange runs after its writes.
private let userOperationLock = NSLock()
private var lastUserOperation: Task<Void, Never>?

private func enqueueUserOperation(_ operation: @escaping @Sendable () async -> Void) {
    userOperationLock.withLock {
        let previous = lastUserOperation
        lastUserOperation = Task {
            await previous?.value
            await operation()
        }
    }
}

private func connectAfterLoadingAvatar(_ path: String, _ connect: @escaping @Sendable (Data?) async -> Void) {
    Task {
        let picture = await fetchImageData(fromPathOrUrl: path)
        enqueueUserOperation { await connect(picture) }
    }
}

@_cdecl("OctopusSdkConnectUser")
public func OctopusSdkConnectUser(
    userId: UnsafePointer<Int8>, nickname: UnsafePointer<Int8>, bio: UnsafePointer<Int8>,
    picture: UnsafePointer<Int8>
) {
    let userIdStr = String(cString: userId)
    let nicknameStr = String(cString: nickname)
    let bioStr = String(cString: bio)
    let pictureStr = String(cString: picture)
    let generation = retireTokenRequests(keepNavigation: true)
    connectAfterLoadingAvatar(pictureStr) { pictureData in
        // Always signal completion so the Unity-side connect callback resolves.
        defer { sendUnityMessage("OctopusChannel", "OnConnectUserCompleted", "") }
        guard tokenSessionIsCurrent(generation) else { return }
        do {
            try await octopus?.connectUser(
                ClientUser(
                    userId: userIdStr,
                    profile: ClientUser.Profile(
                        nickname: nicknameStr,
                        bio: bioStr,
                        picture: pictureData
                    )
                ),
                tokenProvider: { await requestClientUserToken(connectionId: 0, generation: generation) }
            )
        } catch {
            print("[Octopus SDK] ConnectUser failed.")
        }
    }
}

// Typed connection lane (#168), with correlated success and failure messages.
@_cdecl("OctopusSdkConnectUserWithResult")
public func OctopusSdkConnectUserWithResult(
    requestId: Int32, userId: UnsafePointer<Int8>, nickname: UnsafePointer<Int8>,
    bio: UnsafePointer<Int8>, picture: UnsafePointer<Int8>
) {
    let userIdStr = String(cString: userId)
    let nicknameStr = String(cString: nickname)
    let bioStr = String(cString: bio)
    let pictureStr = String(cString: picture)
    let generation = retireTokenRequests(keepNavigation: true)
    guard let sdk = octopus else {
        sendConnectUserFailure(requestId, code: "other", message: "Call initialize() first")
        return
    }
    connectAfterLoadingAvatar(pictureStr) { pictureData in
        let timeoutState = ClientUserTokenTimeoutState()
        let failure: (code: String, message: String)?
        do {
            try await ClientUserTokenTimeoutState.connecting.withValue(timeoutState) {
                // Native connect can store the user before it asks the bridge for a token.
                guard tokenSessionIsCurrent(generation) else { return }
                try await sdk.connectUser(
                    ClientUser(userId: userIdStr, profile: ClientUser.Profile(
                        nickname: nicknameStr, bio: bioStr, picture: pictureData)),
                    tokenProvider: { await requestClientUserToken(connectionId: requestId, generation: generation) }
                )
            }
            failure = nil
        } catch let error as OctopusConnectUserError {
            let code: String
            let message: String
            switch error {
            case let .userBanned(reason):
                code = "userBanned"
                message = reason
            case let .profileError(errors):
                code = "profileError"
                message = errors.isEmpty ? "The supplied profile was rejected" : errors.map { detail in
                    (detail.field.map { "\($0): " } ?? "") + detail.message
                }.joined(separator: "\n")
            case .jwtError:
                code = "invalidToken"
                message = redactedNativeErrorMessage("ConnectUser failed.", error)
            case .communityAccessDenied:
                code = "communityAccessDenied"
                message = redactedNativeErrorMessage("ConnectUser failed.", error)
            default:
                code = "other"
                message = redactedNativeErrorMessage("ConnectUser failed.", error)
            }
            failure = (code, message)
        } catch {
            failure = ("other", redactedNativeErrorMessage("ConnectUser failed.", error))
        }
        // The native SDK can fall back to a guest after receiving an empty token, so a connection
        // whose session ended meanwhile reports one error rather than that fallback's success,
        // with Android's message.
        if !tokenSessionIsCurrent(generation) {
            sendConnectUserFailure(
                requestId, code: "other", message: "ConnectUser cancelled because the session changed."
            )
        } else if timeoutState.didTimeOut {
            sendConnectUserFailure(
                requestId, code: "missingToken",
                message: "The token provider did not reply within 60 seconds.", tokenTimedOut: true
            )
        } else if let failure = failure {
            sendConnectUserFailure(requestId, code: failure.code, message: failure.message)
        } else {
            sendUnityMessage("OctopusChannel", "OnConnectUserSucceeded", "\(requestId)\n")
        }
    }
}

private func sendConnectUserFailure(_ requestId: Int32, code: String, message: String, tokenTimedOut: Bool = false) {
    var payload: [String: Any] = ["code": code, "message": message]
    if tokenTimedOut { payload["tokenTimedOut"] = true }
    let data = try? JSONSerialization.data(withJSONObject: payload)
    let json = data.flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
    sendUnityMessage("OctopusChannel", "OnConnectUserFailed", "\(requestId)\n\(json)")
}

@_cdecl("OctopusSdkDisconnectUser")
public func OctopusSdkDisconnectUser(requestId: Int32) {
    retireTokenRequests(keepNavigation: true)
    let sdk = octopus
    enqueueUserOperation {
        do {
            try await sdk?.disconnectUser()
            sendUnityMessage("OctopusChannel", "OnDisconnectUserCompleted", "\(requestId)\n")
        } catch {
            sendUnityMessage("OctopusChannel", "OnDisconnectUserCompleted", "\(requestId)\nDisconnect failed.")
        }
    }
}

@_cdecl("OctopusSdkSetUserToken")
public func OctopusSdkSetUserToken(requestId: Int32, token: UnsafePointer<Int8>) {
    completeTokenRequest(requestId, token: String(cString: token))
}

@_cdecl("OctopusSdkSetBridgeShareSignature")
public func OctopusSdkSetBridgeShareSignature(requestId: UnsafePointer<CChar>, token: UnsafePointer<CChar>) {
    let value = String(cString: token)
    ComposerPresentation.reply(String(cString: requestId), token: value.isEmpty ? nil : value)
}

@_cdecl("OctopusSdkOverrideDefaultLocale")
public func OctopusSdkOverrideDefaultLocale(languageCode: UnsafePointer<Int8>) {
    let code = String(cString: languageCode)
    octopus?.overrideDefaultLocale(with: Locale(identifier: code))
}

@_cdecl("OctopusSdkSetAppName")
public func OctopusSdkSetAppName(name: UnsafePointer<Int8>?) {
    let nameStr = name.map { String(cString: $0) } ?? ""
    guard (appName ?? "") != nameStr else { return }
    OctopusSdkClose(keepState: false)
    appName = nameStr
}

private func topViewController(
    base: UIViewController? = UIApplication.shared
        .connectedScenes
        .compactMap { $0 as? UIWindowScene }
        .flatMap { $0.windows }
        .first { $0.isKeyWindow }?
        .rootViewController
) -> UIViewController? {
    if let nav = base as? UINavigationController {
        return topViewController(base: nav.visibleViewController)
    }
    if let tab = base as? UITabBarController {
        return topViewController(base: tab.selectedViewController)
    }
    if let presented = base?.presentedViewController {
        return topViewController(base: presented)
    }
    return base
}

// Native pause/resume helper (OctopusUnityPause.mm). Stops/starts the Unity player loop and fires
// OnApplicationPause/OnApplicationFocus, matching Android backgrounding.
@_silgen_name("OctopusUnityPause")  private func OctopusUnityPause()
@_silgen_name("OctopusUnityResume") private func OctopusUnityResume()
// Widens Unity's app-level supported-orientation mask while the Octopus UI is shown (see the swizzle
// in OctopusUnityPause.mm). Pass a UIInterfaceOrientationMask.rawValue, or 0 to stop forcing.
@_silgen_name("OctopusSetForcedOrientationMask") private func OctopusSetForcedOrientationMask(_ mask: UInt)

// MARK: - Forced orientation helpers

// Maps the configured forcedOrientation (0/1/2) to a mask, or nil when not forcing.
// Orientation forcing relies on UIWindowScene.requestGeometryUpdate (iOS 16+). We deliberately do NOT
// use the private-API `UIDevice.setValue(_:forKey:"orientation")` rotation hack on older versions —
// it's an App Store review risk — so the feature is a no-op below iOS 16 (the community follows the
// game/device there, i.e. unchanged from before this feature). This is the single gate: returning nil
// makes every downstream path (VC overrides, arming, apply, restore) inert on iOS < 16.
private func forcedOrientationMask() -> UIInterfaceOrientationMask? {
    guard #available(iOS 16.0, *) else { return nil }
    switch forcedOrientation {
    case 1:  return .portrait
    case 2:  return .landscape
    default: return nil
    }
}

private func octopusForegroundWindowScene() -> UIWindowScene? {
    let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
    return scenes.first { $0.activationState == .foregroundActive } ?? scenes.first
}

private func orientationMask(from o: UIInterfaceOrientation) -> UIInterfaceOrientationMask {
    switch o {
    case .portrait:           return .portrait
    case .portraitUpsideDown: return .portraitUpsideDown
    case .landscapeLeft:      return .landscapeLeft
    case .landscapeRight:     return .landscapeRight
    default:                  return .all
    }
}

// Drives pause/resume from the view-controller lifecycle so it covers EVERY dismissal path,
// including the SDK dismissing itself (OctopusHomeScreen calls presentationMode.dismiss()), which
// never routes through OctopusSdkClose. viewDidAppear/viewDidDisappear fire once per present/dismiss.
final class OctopusHostingController: UIHostingController<AnyView> {
    fileprivate weak var composer: ComposerPresentation?
    // Unity uses controller-based status bars. Leave the style with SwiftUI's navigation and
    // media controllers so their per-screen appearance can override the SDK's resolved theme.
    override var prefersStatusBarHidden: Bool { false }

    // Constrain the community to the forced orientation, if any. When not forcing, defer to the
    // default so behaviour is unchanged. This is the VC half of UIKit's orientation intersection;
    // the app-level half is widened by the swizzle in OctopusUnityPause.mm.
    override var supportedInterfaceOrientations: UIInterfaceOrientationMask {
        forcedOrientationMask() ?? super.supportedInterfaceOrientations
    }
    override var preferredInterfaceOrientationForPresentation: UIInterfaceOrientation {
        // forcedOrientationMask() is nil when not forcing OR below iOS 16, so this defers to the
        // default there and only pins an orientation when forcing is actually active.
        guard forcedOrientationMask() != nil else { return super.preferredInterfaceOrientationForPresentation }
        return forcedOrientation == 2 ? .landscapeRight : .portrait
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        applyForcedOrientationIfNeeded()
        OctopusUnityPause()
    }
    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        if let composer, isBeingDismissed || presentingViewController == nil {
            ComposerPresentation.retire(composer)
        }
        restoreOrientationIfNeeded()
        OctopusUnityResume()
    }

    // Actively rotate to the forced orientation even if the device is currently held the other way.
    // iOS 16+ only (forcedOrientationMask() is nil below 16); requestGeometryUpdate is public API.
    private func applyForcedOrientationIfNeeded() {
        guard #available(iOS 16.0, *), let mask = forcedOrientationMask() else { return }
        setNeedsUpdateOfSupportedInterfaceOrientations()
        view.window?.windowScene?.requestGeometryUpdate(.iOS(interfaceOrientations: mask))
    }

    // Stop forcing and restore the game's own orientation (captured at present time), so this works
    // whether the game is landscape or portrait. Keyed off didForceOrientation — the actual
    // present-time action — not the mutable forcedOrientation global, so a mid-session change to the
    // setting can't skip the cleanup and strand the app mask widened.
    private func restoreOrientationIfNeeded() {
        guard didForceOrientation else { return }
        didForceOrientation = false
        // Always undo the app-mask widening, even if we couldn't capture an orientation to rotate back to.
        OctopusSetForcedOrientationMask(0)
        defer { preForcedInterfaceOrientation = .unknown }
        // didForceOrientation is only ever set on iOS 16+ (forcing is gated there), so restoration is
        // reached only on 16+; requestGeometryUpdate is public API. No pre-16 private-API fallback.
        guard #available(iOS 16.0, *), preForcedInterfaceOrientation != .unknown else { return }
        octopusForegroundWindowScene()?.requestGeometryUpdate(
            .iOS(interfaceOrientations: orientationMask(from: preForcedInterfaceOrientation)))
    }
}

// Declare the external Unity C API function so Swift can call it.
@_silgen_name("UnitySendMessage")
private func UnitySendMessage(
    _ obj: UnsafePointer<CChar>, _ method: UnsafePointer<CChar>, _ msg: UnsafePointer<CChar>)

// Swift-friendly helper to send messages to Unity using Swift Strings.
@inline(__always)
private func sendUnityMessage(_ objectName: String, _ methodName: String, _ message: String) {
    objectName.withCString { objPtr in
        methodName.withCString { methodPtr in
            message.withCString { msgPtr in
                UnitySendMessage(objPtr, methodPtr, msgPtr)
            }
        }
    }
}

enum NetworkError: Error {
    case invalidURL
    case requestFailed
}

func fetchImageData(fromPathOrUrl url: String) async -> Data? {
    if url.hasPrefix("https://") || url.hasPrefix("http://") {
        return try? await fetchData(fromRemoteUrl: url)
    }
    return fetchData(fromLocalPath: url)
}

func fetchData(fromRemoteUrl urlString: String) async throws -> Data {
    guard let url = URL(string: urlString) else {
        throw NetworkError.invalidURL
    }
    let (data, response) = try await URLSession.shared.data(from: url)
    guard let httpResponse = response as? HTTPURLResponse,
        httpResponse.statusCode == 200
    else {
        throw NetworkError.requestFailed
    }
    return data
}

func fetchData(fromLocalPath path: String) -> Data? {
    let fileURL = URL(fileURLWithPath: path)
    do {
        let data = try Data(contentsOf: fileURL, options: .mappedIfSafe)
        return data
    } catch {
        print("Failed to read image data:", error)
        return nil
    }
}

@_cdecl("OctopusSdkSetLightColorScheme")
public func OctopusSdkSetLightColorScheme(
    primary: Int32, primaryLow: Int32, primaryHigh: Int32, onPrimary: Int32,
    link: Int32, background: Int32
) {
    OctopusSdkClose(keepState: false)
    lightColorScheme = colorsFrom(
        primary: primary, primaryLow: primaryLow, primaryHigh: primaryHigh,
        onPrimary: onPrimary, link: link, background: background
    )
}

@_cdecl("OctopusSdkSetDarkColorScheme")
public func OctopusSdkSetDarkColorScheme(
    primary: Int32, primaryLow: Int32, primaryHigh: Int32, onPrimary: Int32,
    link: Int32, background: Int32
) {
    OctopusSdkClose(keepState: false)
    darkColorScheme = colorsFrom(
        primary: primary, primaryLow: primaryLow, primaryHigh: primaryHigh,
        onPrimary: onPrimary, link: link, background: background
    )
}

/// Builds a theme color set from the six packed RGBA ints the C# side sends.
///
/// Every slot is optional, per channel: 0 (fully transparent) means the host left that color
/// disabled, and the pinned SDK default must stand. `OctopusTheme.Colors.init` takes
/// `primarySet`/`onPrimary`/`link`/`background` as optionals defaulting to nil (checked in
/// `Sources/OctopusUI/Theme/Theme.swift` at Octopus iOS 1.14.0), so nil is how a slot is left
/// alone. `ColorSet` itself has three non-optional members, so a partially set primary set is
/// filled from a default-constructed `Colors` — the SDK's own values, never a copy of them here.
private func colorsFrom(
    primary: Int32, primaryLow: Int32, primaryHigh: Int32, onPrimary: Int32,
    link: Int32, background: Int32
) -> OctopusTheme.Colors {
    let defaults = OctopusTheme.Colors()
    let primarySet: OctopusTheme.Colors.ColorSet?
    if primary == 0 && primaryLow == 0 && primaryHigh == 0 {
        primarySet = nil
    } else {
        primarySet = OctopusTheme.Colors.ColorSet(
            main: primary == 0 ? defaults.primary : colorFrom(rgba: primary),
            lowContrast: primaryLow == 0 ? defaults.primaryLowContrast : colorFrom(rgba: primaryLow),
            highContrast: primaryHigh == 0 ? defaults.primaryHighContrast : colorFrom(rgba: primaryHigh)
        )
    }
    return OctopusTheme.Colors(
        primarySet: primarySet,
        onPrimary: optionalColorFrom(rgba: onPrimary),
        link: optionalColorFrom(rgba: link),
        background: optionalColorFrom(rgba: background)
    )
}

@_cdecl("OctopusSdkSetLogo")
public func OctopusSdkSetlogo(logoResourceName: UnsafePointer<Int8>) {
    OctopusSdkClose(keepState: false)
    let path = String(cString: logoResourceName)

    if path.isEmpty {
        logo = nil
        return
    }

    if path.contains("/") {
        let url = URL(fileURLWithPath: path)
        let directory = url.deletingLastPathComponent().path
        let fileName = url.deletingPathExtension().lastPathComponent
        let ext = url.pathExtension.isEmpty ? nil : url.pathExtension

        if let bundlePath = Bundle.main.path(forResource: fileName, ofType: ext, inDirectory: directory) {
            logo = UIImage(contentsOfFile: bundlePath)
        }
    } else {
        logo = UIImage(named: path)
    }
}

@_cdecl("OctopusSdkSetNavBarUsesPrimaryColor")
public func OctopusSdkSetNavBarUsesPrimaryColor(usesPrimary: Bool) {
    OctopusSdkClose(keepState: false)
    navBarUsesPrimaryColor = usesPrimary
}

@_cdecl("OctopusSdkSetColorSchemeType")
public func OctopusSdkSetColorSchemeType(schemeType: Int32) {
    OctopusSdkClose(keepState: false)
    colorSchemeType = schemeType
}

@_cdecl("OctopusSdkSetForcedOrientation")
public func OctopusSdkSetForcedOrientation(orientation: Int32) {
    forcedOrientation = orientation
}

/// Every theme color slot travels as 0 — fully transparent — when the host left it unset.
/// Mapping that to nil is what makes the native default apply.
func optionalColorFrom(rgba: Int32) -> Color? {
    return rgba == 0 ? nil : colorFrom(rgba: rgba)
}

func colorFrom(rgba: Int32) -> Color {
    let alpha = Double((rgba >> 24) & 0xFF) / 255.0
    let red = Double((rgba >> 16) & 0xFF) / 255.0
    let green = Double((rgba >> 8) & 0xFF) / 255.0
    let blue = Double(rgba & 0xFF) / 255.0
    return Color(red: red, green: green, blue: blue, opacity: alpha)
}

private func resolveColorScheme(useDark: Bool) -> OctopusTheme.Colors {
    if useDark {
        return darkColorScheme ?? OctopusTheme.Colors()
    } else {
        return lightColorScheme ?? OctopusTheme.Colors()
    }
}

@_cdecl("OctopusSdkRegisterNotificationsToken")
public func OctopusSdkRegisterNotificationsToken(token: UnsafePointer<Int8>?) {
    guard let token, token.pointee != 0 else { return }
    let tokenStr = String(cString: token)
    octopus?.set(notificationDeviceToken: tokenStr)
}

@_cdecl("OctopusSdkUpdateNotSeenNotificationsCount")
public func OctopusSdkUpdateNotSeenNotificationsCount() {
    Task{
        try await octopus?.updateNotSeenNotificationsCount()
    }
}

// MARK: - Individual group following (#162)

@_cdecl("OctopusSdkFollowGroup")
public func OctopusSdkFollowGroup(requestId: Int32, groupId: UnsafePointer<Int8>) {
    setGroupFollowing(requestId: requestId, groupId: String(cString: groupId), followed: true)
}

@_cdecl("OctopusSdkUnfollowGroup")
public func OctopusSdkUnfollowGroup(requestId: Int32, groupId: UnsafePointer<Int8>) {
    setGroupFollowing(requestId: requestId, groupId: String(cString: groupId), followed: false)
}

private func groupFollowUnfollowError(_ requestId: Int32, _ type: String, _ message: String) {
    let data = try? JSONSerialization.data(withJSONObject: ["type": type, "message": message])
    let json = data.flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
    sendUnityMessage("OctopusChannel", "OnGroupFollowUnfollowError", "\(requestId)\n\(json)")
}

private func setGroupFollowing(requestId: Int32, groupId: String, followed: Bool) {
    // iOS 1.14.0 has no individual follow API. Match Flutter's one-action adapter.
    Task {
        guard let sdk = octopus else {
            groupFollowUnfollowError(requestId, "unknown", "Call Initialize first")
            return
        }
        do {
            let action = OctopusSyncFollowGroup.Action(groupId: groupId, followed: followed, actionDate: Date())
            let results = try await sdk.syncFollowGroups(actions: [action])
            guard let result = results.first else {
                groupFollowUnfollowError(requestId, "unknown", "Empty syncFollowGroups response")
                return
            }
            switch result.status {
            case .applied, .skipped:
                sendUnityMessage("OctopusChannel", "OnGroupFollowUnfollowResult", "\(requestId)\n")
            case .groupNotFound:
                groupFollowUnfollowError(requestId, "missingGroup", "Group not found")
            case .notFollowable, .notUnfollowable:
                groupFollowUnfollowError(requestId, "unfollowableGroup", "Group follow state cannot be changed")
            case .alreadyFollowed:
                groupFollowUnfollowError(requestId, "groupAlreadyFollowed", "Group is already followed")
            case .alreadyUnfollowed:
                groupFollowUnfollowError(requestId, "groupAlreadyUnfollowed", "Group is already not followed")
            case .unknownError:
                groupFollowUnfollowError(requestId, "unknown", "Unknown server error")
            @unknown default:
                groupFollowUnfollowError(requestId, "unknown", "Unhandled group follow status")
            }
        } catch {
            groupFollowUnfollowError(requestId, "unknown", redactedNativeErrorMessage("Group following failed.", error))
        }
    }
}

// SetReaction uses the same request-id envelope as group operations.
@_cdecl("OctopusSdkSetReaction")
public func OctopusSdkSetReaction(requestId: Int32, contentId: UnsafePointer<Int8>, kind: UnsafePointer<Int8>) {
    // Copy borrowed C strings before entering the asynchronous task.
    let postId = String(cString: contentId)
    let wireKind = String(cString: kind)
    Task { @MainActor in
        let reaction: OctopusReactionKind?
        switch wireKind {
        case "": reaction = nil
        case "heart": reaction = .heart
        case "joy": reaction = .joy
        case "mouthOpen": reaction = .mouthOpen
        case "clap": reaction = .clap
        case "cry": reaction = .cry
        case "rage": reaction = .rage
        default:
            sendSetReactionError(requestId, "unknownReaction", "Unknown reaction not permitted")
            return
        }
        guard let sdk = octopus else {
            sendSetReactionError(requestId, "reactionError", "Call initialize() first")
            return
        }
        do {
            try await sdk.set(reaction: reaction, postId: postId)
            sendUnityMessage("OctopusChannel", "OnSetReactionResult", "\(requestId)\n")
        } catch let error as OctopusSetReactionError {
            // Typed-throws inference does not cross the Task closure: without this
            // explicit cast `error` is `any Error` and the switch does not compile.
            let type: String
            switch error {
            case .unknownReaction: type = "unknownReaction"
            case .postNotFound: type = "postNotFound"
            case .notConnected, .noNetwork, .serverError, .other: type = "reactionError"
            @unknown default: type = "reactionError"
            }
            sendSetReactionError(requestId, type, redactedNativeErrorMessage("SetReaction failed.", error))
        } catch {
            sendSetReactionError(requestId, "reactionError", redactedNativeErrorMessage("SetReaction failed.", error))
        }
    }
}

private func sendSetReactionError(_ requestId: Int32, _ type: String, _ message: String) {
    let data = try? JSONSerialization.data(withJSONObject: ["type": type, "message": message])
    let json = data.flatMap { String(data: $0, encoding: .utf8) }
        ?? "{\"type\":\"reactionError\",\"message\":\"SetReaction failed.\"}"
    sendUnityMessage("OctopusChannel", "OnSetReactionError", "\(requestId)\n\(json)")
}

@_cdecl("OctopusSdkSyncFollowGroups")
public func OctopusSdkSyncFollowGroups(requestId: Int32, actionsJson: UnsafePointer<Int8>) {
    let json = String(cString: actionsJson)
    let actions = parseSyncActions(json)
    Task {
        do {
            let results = try await octopus?.syncFollowGroups(actions: actions) ?? []
            sendUnityMessage("OctopusChannel", "OnSyncFollowGroupsResult", "\(requestId)\n\(syncResultsToJson(results))")
        } catch {
            sendUnityMessage("OctopusChannel", "OnSyncFollowGroupsError", "\(requestId)\n\(redactedNativeErrorMessage("syncFollowGroups failed.", error))")
        }
    }
}

@_cdecl("OctopusSdkFetchGroups")
public func OctopusSdkFetchGroups(requestId: Int32) {
    Task {
        do {
            try await octopus?.fetchGroups()
            let groups = octopus?.groups ?? []
            sendUnityMessage("OctopusChannel", "OnFetchGroupsResult", "\(requestId)\n\(groupsToJson(groups))")
        } catch {
            sendUnityMessage("OctopusChannel", "OnFetchGroupsError", "\(requestId)\n\(redactedNativeErrorMessage("fetchGroups failed.", error))")
        }
    }
}

private func parseSyncActions(_ json: String) -> [OctopusSyncFollowGroup.Action] {
    guard let data = json.data(using: .utf8),
          let arr = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { return [] }
    return arr.compactMap { o in
        guard let groupId = o["groupId"] as? String else { return nil }
        let followed = (o["followed"] as? Bool) ?? false
        let millis = (o["actionDateMillis"] as? NSNumber)?.doubleValue ?? 0
        return OctopusSyncFollowGroup.Action(
            groupId: groupId, followed: followed,
            actionDate: Date(timeIntervalSince1970: millis / 1000.0))
    }
}

private func syncStatusToWire(_ s: OctopusSyncFollowGroup.Status) -> String {
    switch s {
    case .applied: return "applied"
    case .skipped: return "skipped"
    case .groupNotFound: return "groupNotFound"
    case .notFollowable: return "notFollowable"
    case .notUnfollowable: return "notUnfollowable"
    case .alreadyFollowed: return "alreadyFollowed"
    case .alreadyUnfollowed: return "alreadyUnfollowed"
    // Added by iOS 1.13.0. Same wire token the Kotlin bridge's `else` branch produces.
    case .unknownError: return "unknownError"
    @unknown default: return "unknownError"
    }
}

private func jsonArrayString(_ objects: [[String: Any]]) -> String {
    guard let data = try? JSONSerialization.data(withJSONObject: objects),
          let s = String(data: data, encoding: .utf8) else { return "[]" }
    return s
}

private func syncResultsToJson(_ results: [OctopusSyncFollowGroup.Result]) -> String {
    jsonArrayString(results.map { ["groupId": $0.groupId, "status": syncStatusToWire($0.status)] })
}

private func groupsToJson(_ groups: [OctopusGroup]) -> String {
    jsonArrayString(groups.map {
        ["id": $0.id, "name": $0.name, "isFollowed": $0.isFollowed, "canChangeFollowStatus": $0.canChangeFollowStatus,
         "canAccess": $0.canAccess, "canCreateChildren": $0.canCreateChildren]
    })
}

@_cdecl("OctopusSdkTrackAccessToCommunity")
public func OctopusSdkTrackAccessToCommunity(hasAccess :  Bool) {
    octopus?.track(hasAccessToCommunity: hasAccess)
}

@_cdecl("OctopusSdkOverrideCommunityAccess")
public func OctopusSdkOverrideCommunityAccess(requestId: Int32, hasAccess: Bool) {
    Task {
        do {
            try await octopus?.overrideCommunityAccess(hasAccess)
            // Success carries no data; the new access value flows back via the
            // $hasAccessToCommunity subscription (OnHasAccessToCommunity).
            sendUnityMessage("OctopusChannel", "OnOverrideCommunityAccessResult", "\(requestId)\n")
        } catch {
            sendUnityMessage("OctopusChannel", "OnOverrideCommunityAccessError", "\(requestId)\n\(redactedNativeErrorMessage("overrideCommunityAccess failed.", error))")
        }
    }
}

@_cdecl("OctopusSdkTrack")
public func OctopusSdkTrack(
    name : UnsafePointer<CChar>?,
    keys: UnsafePointer<UnsafePointer<CChar>?>?,
    values: UnsafePointer<UnsafePointer<CChar>?>?,
    count: Int32
) {
    guard let name = name else { return }
    guard let keys = keys else { return }
    guard let values = values else { return }
    
    let nameStr = String(cString: name)
    var props: [String: Octopus.CustomEvent.PropertyValue] = [:]
    
    for i in 0..<Int(count) {
        let key = String(cString: keys[i]!)
        let value = String(cString: values[i]!)
        props[key] = .init(value: value)
    }
    
    Task {
        try await octopus?.track(customEvent: Octopus.CustomEvent(
            name: nameStr,
            properties: props
        ))
    }
}

@_cdecl("OctopusSdkSetFonts")
public func OctopusSdkSetFonts(
    title1Font: UnsafePointer<Int8>, title1Size: Float,
    title2Font: UnsafePointer<Int8>, title2Size: Float,
    body1Font: UnsafePointer<Int8>, body1Size: Float,
    body2Font: UnsafePointer<Int8>, body2Size: Float,
    caption1Font: UnsafePointer<Int8>, caption1Size: Float,
    caption2Font: UnsafePointer<Int8>, caption2Size: Float,
    navBarItemFont: UnsafePointer<Int8>, navBarItemSize: Float
) {
    OctopusSdkClose(keepState: false)

    let title1Name = String(cString: title1Font)
    let title2Name = String(cString: title2Font)
    let body1Name = String(cString: body1Font)
    let body2Name = String(cString: body2Font)
    let caption1Name = String(cString: caption1Font)
    let caption2Name = String(cString: caption2Font)
    let navBarItemName = String(cString: navBarItemFont)

    let allEmpty = title1Name.isEmpty && title2Name.isEmpty && body1Name.isEmpty &&
                   body2Name.isEmpty && caption1Name.isEmpty && caption2Name.isEmpty &&
                   navBarItemName.isEmpty

    if allEmpty {
        fonts = nil
        return
    }

    let defaultFonts = OctopusTheme.Fonts()

    fonts = OctopusTheme.Fonts(
        title1: fontFrom(name: title1Name, size: title1Size) ?? defaultFonts.title1,
        title2: fontFrom(name: title2Name, size: title2Size) ?? defaultFonts.title2,
        body1: fontFrom(name: body1Name, size: body1Size) ?? defaultFonts.body1,
        body2: fontFrom(name: body2Name, size: body2Size) ?? defaultFonts.body2,
        caption1: fontFrom(name: caption1Name, size: caption1Size) ?? defaultFonts.caption1,
        caption2: fontFrom(name: caption2Name, size: caption2Size) ?? defaultFonts.caption2,
        navBarItem: fontFrom(name: navBarItemName, size: navBarItemSize) ?? defaultFonts.navBarItem
    )
}

// Applied after OctopusSdkSetFonts has restored the name/size defaults.
@_cdecl("OctopusSdkSetFontWeights")
public func OctopusSdkSetFontWeights(json: UnsafePointer<Int8>) {
    guard let data = String(cString: json).data(using: .utf8),
          let rows = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]],
          !rows.isEmpty else { return }
    var weights: [String: Font.Weight] = [:]
    for row in rows {
        guard let slot = row["slot"] as? String,
              let value = row["fontWeight"] as? Int else { continue }
        weights[slot] = fontWeightFrom(value)
    }
    let base = fonts ?? OctopusTheme.Fonts()
    func weighted(_ slot: String, _ font: Font) -> Font {
        guard let weight = weights[slot] else { return font }
        return font.weight(weight)
    }
    fonts = OctopusTheme.Fonts(
        title1: weighted("title1", base.title1),
        title2: weighted("title2", base.title2),
        body1: weighted("body1", base.body1),
        body2: weighted("body2", base.body2),
        caption1: weighted("caption1", base.caption1),
        caption2: weighted("caption2", base.caption2),
        navBarItem: weighted("navBarItem", base.navBarItem)
    )
}

// Same nearest named-weight buckets as Flutter and React Native.
private func fontWeightFrom(_ value: Int) -> Font.Weight {
    switch value {
    case ..<150: return .ultraLight
    case ..<250: return .thin
    case ..<350: return .light
    case ..<450: return .regular
    case ..<550: return .medium
    case ..<650: return .semibold
    case ..<750: return .bold
    case ..<850: return .heavy
    default: return .black
    }
}

private func fontFrom(name: String, size: Float) -> Font? {
    if name.isEmpty || size <= 0 {
        return nil
    }
    // iOSThemeEmbedder leaves Apple's fonts out of the bundle (ITMS-91182). Unless the host
    // registered one itself, draw the system font with the weight and design its name carries,
    // scaled like Font.custom's default (relative to body). The scale is read once, here: unlike
    // Font.custom it does not follow a text size change until the fonts are set again.
    if let parts = appleSystemFontParts(name), UIFont(name: name, size: CGFloat(size)) == nil {
        let scaledSize = UIFontMetrics(forTextStyle: .body).scaledValue(for: CGFloat(size))
        let font = Font.system(size: scaledSize, weight: appleSystemFontWeight(parts), design: appleSystemFontDesign(parts))
        return parts.styles.contains("italic") ? font.italic() : font
    }
    return Font.custom(name, size: CGFloat(size))
}

// Keep both lists, and the matching rule, in sync with OctopusThemeSettings.IsAppleSystemFont.
private let appleSystemFontFamilies = [
    "sfpro", "sfcompact", "sfmono", "sfui", "sfns",
    "sfarabic", "sfhebrew", "sfarmenian", "sfgeorgian", "newyork"
]
private let appleSystemFontStyleWords = [
    "display", "text", "rounded", "mono", "condensed", "compressed", "expanded",
    "small", "medium", "large", "extralarge",
    "ultralight", "thin", "light", "regular", "semibold", "bold", "heavy", "black", "italic"
]

private typealias AppleSystemFontParts = (family: String, styles: [String])

// Splits an Apple font name into its family and style words ("NewYorkMedium-BoldItalic" gives
// "newyork" and ["medium", "bold", "italic"]), or nil when anything else follows the family.
private func appleSystemFontParts(_ name: String) -> AppleSystemFontParts? {
    let normalized = name.lowercased().filter { $0 != "-" && $0 != "_" && $0 != " " }
    for family in appleSystemFontFamilies where normalized.hasPrefix(family) {
        var rest = normalized.dropFirst(family.count)
        var styles: [String] = []
        while let word = appleSystemFontStyleWords.first(where: { rest.hasPrefix($0) }) {
            styles.append(word)
            rest = rest.dropFirst(word.count)
        }
        if rest.isEmpty {
            return (family, styles)
        }
    }
    return nil
}

private func appleSystemFontDesign(_ parts: AppleSystemFontParts) -> Font.Design {
    if parts.family == "sfmono" || parts.styles.contains("mono") { return .monospaced }
    if parts.family == "newyork" { return .serif }
    if parts.styles.contains("rounded") { return .rounded }
    return .default
}

// The last weight word wins. New York's first word is an optical size, not a weight:
// "NewYorkMedium-Bold" is bold and "NewYorkMedium" is regular.
private func appleSystemFontWeight(_ parts: AppleSystemFontParts) -> Font.Weight {
    let weights: [String: Font.Weight] = [
        "ultralight": .ultraLight, "thin": .thin, "light": .light, "regular": .regular,
        "medium": .medium, "semibold": .semibold, "bold": .bold, "heavy": .heavy, "black": .black
    ]
    var styles = parts.styles
    if parts.family == "newyork", let size = styles.first, ["small", "medium", "large", "extralarge"].contains(size) {
        styles.removeFirst()
    }
    return styles.reversed().compactMap { weights[$0] }.first ?? .regular
}

// MARK: - Event serialization

/// Maps an OctopusEvent to a flat JSON string with the same canonical field names and
/// token values as the Android Bridge.eventToJson(). Both feeds the same C# parser.
private func eventToJson(_ e: OctopusEvent) -> String {
    var o: [String: Any] = [:]
    switch e {

    // --- Content creation ---
    case .postCreated(let ctx):
        o["type"] = "PostCreated"
        o["postId"] = ctx.postId
        o["groupId"] = ctx.groupId
        o["textLength"] = String(ctx.textLength)
        var parts: [String] = []
        if ctx.content.contains(.text)  { parts.append("Text") }
        if ctx.content.contains(.image) { parts.append("Image") }
        if ctx.content.contains(.poll)  { parts.append("Poll") }
        o["content"] = parts.joined(separator: ",")

    case .commentCreated(let ctx):
        o["type"] = "CommentCreated"
        o["commentId"] = ctx.commentId
        o["postId"] = ctx.postId
        o["textLength"] = String(ctx.textLength)

    case .replyCreated(let ctx):
        o["type"] = "ReplyCreated"
        o["replyId"] = ctx.replyId
        o["commentId"] = ctx.commentId
        o["textLength"] = String(ctx.textLength)

    // --- Deletion (iOS has a unified contentDeleted, no parentId) ---
    case .contentDeleted(let ctx):
        o["type"] = "ContentDeleted"
        o["contentId"] = ctx.contentId
        o["contentKind"] = contentKindToken(ctx.kind)

    // --- Reaction ---
    case .reactionModified(let ctx):
        o["type"] = "ReactionModified"
        o["contentId"] = ctx.contentId
        o["contentKind"] = contentKindToken(ctx.contentKind)
        if let prev = reactionKindToken(ctx.previousReaction) { o["previousReaction"] = prev }
        if let next = reactionKindToken(ctx.newReaction)      { o["newReaction"] = next }

    // --- Poll ---
    case .pollVoted(let ctx):
        o["type"] = "PollVoted"
        o["contentId"] = ctx.contentId
        o["optionId"] = ctx.optionId

    // --- Reporting ---
    case .contentReported(let ctx):
        o["type"] = "ContentReported"
        o["contentId"] = ctx.contentId
        // iOS ContentReportedContext has no contentKind field — omitted
        o["reasons"] = ctx.reasons.map { reportReasonToken($0) }.joined(separator: ",")

    // --- Group ---
    case .groupFollowingChanged(let ctx):
        o["type"] = "GroupFollowingChanged"
        o["groupId"] = ctx.groupId
        o["followed"] = ctx.followed

    // --- Gamification ---
    case .gamificationPointsGained(let ctx):
        o["type"] = "GamificationPointsGained"
        o["points"] = String(ctx.pointsGained)
        o["action"] = gamificationGainedActionToken(ctx.action)

    case .gamificationPointsRemoved(let ctx):
        o["type"] = "GamificationPointsRemoved"
        o["points"] = String(ctx.pointsRemoved)
        o["action"] = gamificationRemovedActionToken(ctx.action)

    // --- Screens ---
    case .screenDisplayed(let ctx):
        o["type"] = "ScreenDisplayed"
        switch ctx.screen {
        case .mainFeed(let s):
            o["screen"] = "MainFeed"
            o["feedId"] = s.feedId
        case .postsFeed(let s):
            o["screen"] = "PostsFeed"
            o["feedId"] = s.feedId
        case .postDetail(let s):
            o["screen"] = "PostDetail"
            o["postId"] = s.postId
        case .commentDetail(let s):
            o["screen"] = "CommentDetail"
            o["commentId"] = s.commentId
        case .groups:
            o["screen"] = "Groups"
        case .groupDetail(let s):
            o["screen"] = "GroupDetail"
            o["groupId"] = s.groupId
            o["source"] = s.source == .clientApp ? "ClientApp" : "Community"
        case .createPost:
            o["screen"] = "CreatePost"
        case .profile:
            o["screen"] = "Profile"
        case .otherUserProfile(let s):
            o["screen"] = "OtherUserProfile"
            o["profileId"] = s.profileId
        case .otherUserPosts(let s):
            o["screen"] = "OtherUserPosts"
            o["profileId"] = s.profileId
        case .editProfile:
            o["screen"] = "EditProfile"
        case .reportContent:
            o["screen"] = "ReportContent"
        case .reportProfile:
            o["screen"] = "ReportProfile"
        case .validateNickname:
            o["screen"] = "ValidateNickname"
        case .settingsList:
            o["screen"] = "SettingsList"
        case .settingsAccount:
            o["screen"] = "SettingsAccount"
        case .reportExplanation:
            o["screen"] = "ReportExplanation"
        case .communityAccessDenied:
            o["screen"] = "CommunityAccessDenied"
        case .deleteAccount:
            o["screen"] = "DeleteAccount"
        @unknown default:
            o["screen"] = "Unknown"
        }

    // --- Notification / clicks ---
    case .notificationClicked(let ctx):
        o["type"] = "NotificationClicked"
        o["notificationId"] = ctx.notificationId
        if let cid = ctx.contentId { o["contentId"] = cid }

    case .postClicked(let ctx):
        o["type"] = "PostClicked"
        o["postId"] = ctx.postId
        o["source"] = ctx.source == .feed ? "Feed" : "Profile"

    case .translationButtonClicked(let ctx):
        o["type"] = "TranslationButtonClicked"
        o["contentId"] = ctx.contentId
        o["viewTranslated"] = ctx.viewTranslated
        o["contentKind"] = contentKindToken(ctx.contentKind)

    case .commentButtonClicked(let ctx):
        o["type"] = "CommentButtonClicked"
        o["postId"] = ctx.postId

    case .replyButtonClicked(let ctx):
        o["type"] = "ReplyButtonClicked"
        o["commentId"] = ctx.commentId

    case .seeRepliesButtonClicked(let ctx):
        o["type"] = "SeeRepliesButtonClicked"
        o["commentId"] = ctx.commentId

    // --- Profile modification ---
    case .profileModified(let ctx):
        o["type"] = "ProfileModified"
        o["nicknameChanged"] = ctx.nickname.isUpdated
        o["bioChanged"] = ctx.bio.isUpdated
        o["pictureChanged"] = ctx.picture.isUpdated
        if case .updated(let bioCtx) = ctx.bio {
            o["bioLength"] = String(bioCtx.bioLength)
        } else {
            o["bioLength"] = "0"
        }
        if case .updated(let picCtx) = ctx.picture {
            o["hasPicture"] = picCtx.hasPicture
        } else {
            o["hasPicture"] = false
        }

    // --- Sessions ---
    case .sessionStarted(let ctx):
        o["type"] = "SessionStarted"
        o["sessionId"] = ctx.sessionId

    case .sessionStopped(let ctx):
        o["type"] = "SessionStopped"
        o["sessionId"] = ctx.sessionId
    }

    guard let data = try? JSONSerialization.data(withJSONObject: o),
          let s = String(data: data, encoding: .utf8) else { return "{}" }
    return s
}

private func contentKindToken(_ k: OctopusEvent.ContentKind) -> String {
    switch k {
    case .post:    return "Post"
    case .comment: return "Comment"
    case .reply:   return "Reply"
    }
}

private func reactionKindToken(_ k: OctopusEvent.ReactionKind?) -> String? {
    guard let k else { return nil }
    switch k {
    case .heart:        return "Heart"
    case .joy:          return "Joy"
    case .mouthOpen:    return "MouthOpen"
    case .clap:         return "Clap"
    case .cry:          return "Cry"
    case .rage:         return "Rage"
    case .unknown:      return "Unknown"
    }
}

private func reportReasonToken(_ r: OctopusEvent.ReportReason) -> String {
    switch r {
    case .hateSpeechOrDiscriminationOrHarassment: return "hateSpeechOrDiscriminationOrHarassment"
    case .explicitOrInappropriateContent:         return "explicitOrInappropriateContent"
    case .violenceAndTerrorism:                   return "violenceAndTerrorism"
    case .spamAndScams:                           return "spamAndScams"
    case .suicideAndSelfHarm:                     return "suicideAndSelfHarm"
    case .fakeProfilesAndImpersonation:           return "fakeProfilesAndImpersonation"
    case .childExploitationOrAbuse:               return "childExploitationOrAbuse"
    case .intellectualPropertyViolation:          return "intellectualPropertyViolation"
    case .other:                                  return "other"
    }
}

private func gamificationGainedActionToken(_ a: OctopusEvent.GamificationPointsGainedAction) -> String {
    switch a {
    case .reaction:         return "Reaction"
    case .comment:          return "Comment"
    case .reply:            return "Reply"
    case .post:             return "Post"
    case .vote:             return "Vote"
    case .postCommented:    return "PostCommented"
    case .profileCompleted: return "ProfileCompleted"
    case .dailySession:     return "DailySession"
    }
}

private func gamificationRemovedActionToken(_ a: OctopusEvent.GamificationPointsRemovedAction) -> String {
    switch a {
    case .postDeleted:     return "Post"
    case .commentDeleted:  return "Comment"
    case .replyDeleted:    return "Reply"
    case .reactionDeleted: return "Reaction"
    }
}

// MARK: - Connected profile and entitlements

private func profileToJson(_ profile: OctopusProfile?) -> String {
    guard let profile else { return "null" }
    let object: [String: Any] = [
        "entitlements": Array(profile.entitlements),
        "clientUserId": profile.clientUserId as Any? ?? NSNull(),
        "isGuest": profile.isGuest
    ]
    guard let data = try? JSONSerialization.data(withJSONObject: object),
          let json = String(data: data, encoding: .utf8) else { return "null" }
    return json
}

@_cdecl("OctopusSdkRefreshEntitlements")
public func OctopusSdkRefreshEntitlements(requestId: Int32) {
    guard let sdk = octopus else {
        sendRefreshEntitlementsError(requestId, "userNotConnected", "SDK not initialized")
        return
    }
    Task {
        do {
            try await sdk.refreshEntitlements()
            sendUnityMessage("OctopusChannel", "OnRefreshEntitlementsResult", "\(requestId)\n")
        } catch let error as OctopusRefreshEntitlementsError {
            // Typed-throws inference does not cross the Task closure: without this
            // explicit cast `error` is `any Error` and the switch does not compile.
            switch error {
            case .noClientTokenProvider:
                sendRefreshEntitlementsError(requestId, "noClientTokenProvider", "No client token provider registered")
            case .userNotConnected:
                sendRefreshEntitlementsError(requestId, "userNotConnected", "No connected user")
            case .noNetwork:
                sendRefreshEntitlementsError(requestId, "noNetwork", "No network")
            case .userBanned(let message):
                sendRefreshEntitlementsError(requestId, "userBanned", message)
            case .serverError:
                sendRefreshEntitlementsError(requestId, "serverError", redactedNativeErrorMessage("Entitlements refresh failed.", error))
            }
        } catch {
            sendRefreshEntitlementsError(requestId, "serverError", redactedNativeErrorMessage("Entitlements refresh failed.", error))
        }
    }
}

private func sendRefreshEntitlementsError(_ requestId: Int32, _ type: String, _ message: String) {
    let object = ["type": type, "message": message]
    let data = try? JSONSerialization.data(withJSONObject: object)
    let json = data.flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
    sendUnityMessage("OctopusChannel", "OnRefreshEntitlementsError", "\(requestId)\n\(json)")
}

// MARK: - Debug/QA configuration (#165)
// Overrides are synchronous. Unity's main thread is normally the iOS main thread;
// marshal other callers synchronously to satisfy the native SDK's MainActor contract.
private func onMainSync(_ action: @escaping @MainActor () -> Void) {
    if Thread.isMainThread {
        MainActor.assumeIsolated { action() }
    } else {
        DispatchQueue.main.sync { action() }
    }
}

private func debugConfigObject(_ pointer: UnsafePointer<CChar>) -> [String: Any]? {
    let json = String(cString: pointer)
    guard json != "null", let data = json.data(using: .utf8) else { return nil }
    return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
}

private func debugProfileFieldLock(_ value: Any?) -> ProfileFieldLockState? {
    switch value as? String {
    case "editable": return .editable
    case "readOnly": return .readOnly
    case "disabled": return .disabled
    default: return nil
    }
}

@_cdecl("OctopusSdkDebugOverrideProfileFieldsLock")
public func OctopusSdkDebugOverrideProfileFieldsLock(json: UnsafePointer<CChar>) {
    let object = debugConfigObject(json)
    var lock: ProfileFieldsLock?
    if let object = object {
        guard let nickname = debugProfileFieldLock(object["nickname"]),
              let avatar = debugProfileFieldLock(object["avatar"]),
              let bio = debugProfileFieldLock(object["bio"]) else { return }
        lock = ProfileFieldsLock(nickname: nickname, avatar: avatar, bio: bio)
    }
    let mapped = lock
    onMainSync { octopus?.debugOverrideProfileFieldsLock(mapped) }
}

@_cdecl("OctopusSdkDebugOverrideContentOptions")
public func OctopusSdkDebugOverrideContentOptions(json: UnsafePointer<CChar>) {
    let object = debugConfigObject(json)
    let options = object.map {
        ContentOptions(
            post: ContentOptions.PostOptions(
                enablePictures: $0["postEnablePictures"] as? Bool ?? true,
                enablePolls: $0["postEnablePolls"] as? Bool ?? true,
                textRequired: $0["postTextRequired"] as? Bool ?? true,
                imageTapOpensPost: $0["postImageTapOpensPost"] as? Bool ?? false,
                groupNameTapOpensGroup: $0["postGroupNameTapOpensGroup"] as? Bool ?? false),
            comment: ContentOptions.CommentOptions(enablePictures: $0["commentEnablePictures"] as? Bool ?? true),
            reply: ContentOptions.ReplyOptions(enablePictures: $0["replyEnablePictures"] as? Bool ?? true))
    }
    onMainSync { octopus?.debugOverrideContentOptions(options) }
}

@_cdecl("OctopusSdkDebugOverrideTermsAcceptanceMode")
public func OctopusSdkDebugOverrideTermsAcceptanceMode(mode: UnsafePointer<CChar>) {
    let mapped: TermsAcceptanceMode?
    switch String(cString: mode) {
    case "null": mapped = nil
    case "implicit": mapped = .implicit
    case "explicitMultiCheckbox": mapped = .explicitMultiCheckbox
    case "explicitSingleCheckbox": mapped = .explicitSingleCheckbox
    default: return
    }
    onMainSync { octopus?.debugOverrideTermsAcceptanceMode(mapped) }
}

@_cdecl("OctopusSdkDebugOverrideExposeClientUserId")
public func OctopusSdkDebugOverrideExposeClientUserId(enabled: UnsafePointer<CChar>) {
    let mapped: Bool?
    switch String(cString: enabled) {
    case "null": mapped = nil
    case "true": mapped = true
    case "false": mapped = false
    default: return
    }
    onMainSync { octopus?.debugOverrideExposeClientUserId(mapped) }
}

@_cdecl("OctopusSdkDebugOverrideForceNicknameChoice")
public func OctopusSdkDebugOverrideForceNicknameChoice(enabled: UnsafePointer<CChar>) {
    let mapped: Bool?
    switch String(cString: enabled) {
    case "null": mapped = nil
    case "true": mapped = true
    case "false": mapped = false
    default: return
    }
    onMainSync { octopus?.debugOverrideForceNicknameChoice(mapped) }
}

private func debugConsentTexts(_ object: [String: Any]) -> ConsentTexts? {
    // Forward null, empty and whitespace fields unchanged; native code owns fallback.
    for key in ["notice", "termsLabel", "privacyLabel", "rulesLabel", "label", "belowText"] {
        if let value = object[key], !(value is NSNull), !(value is String) { return nil }
    }
    switch object["mode"] as? String {
    case "implicit": return .implicit(notice: object["notice"] as? String)
    case "multiCheckbox": return .multiCheckbox(termsLabel: object["termsLabel"] as? String,
        privacyLabel: object["privacyLabel"] as? String, rulesLabel: object["rulesLabel"] as? String)
    case "singleCheckbox": return .singleCheckbox(label: object["label"] as? String,
        belowText: object["belowText"] as? String)
    default: return nil
    }
}

private func consentTextsObject(_ texts: ConsentTexts?) -> Any {
    switch texts {
    case nil: return NSNull()
    case let .implicit(notice)?:
        return ["mode": "implicit", "notice": notice as Any? ?? NSNull()] as [String: Any]
    case let .multiCheckbox(termsLabel, privacyLabel, rulesLabel)?:
        return ["mode": "multiCheckbox", "termsLabel": termsLabel as Any? ?? NSNull(),
            "privacyLabel": privacyLabel as Any? ?? NSNull(), "rulesLabel": rulesLabel as Any? ?? NSNull()] as [String: Any]
    case let .singleCheckbox(label, belowText)?:
        return ["mode": "singleCheckbox", "label": label as Any? ?? NSNull(),
            "belowText": belowText as Any? ?? NSNull()] as [String: Any]
    }
}

@_cdecl("OctopusSdkDebugOverrideConsentTexts")
public func OctopusSdkDebugOverrideConsentTexts(json: UnsafePointer<CChar>) {
    let mapped: ConsentTexts?
    if String(cString: json).trimmingCharacters(in: .whitespacesAndNewlines) == "null" {
        mapped = nil
    } else {
        guard let object = debugConfigObject(json), let texts = debugConsentTexts(object) else { return }
        mapped = texts
    }
    onMainSync { octopus?.debugOverrideConsentTexts(mapped) }
}

@_cdecl("OctopusSdkDebugGetCommunityConfig")
public func OctopusSdkDebugGetCommunityConfig(requestId: Int32) {
    Task { @MainActor in
        guard let sdk = octopus else {
            sendUnityMessage("OctopusChannel", "OnDebugGetCommunityConfigError", "\(requestId)\nSDK not initialized")
            return
        }
        // Same debug-only inspection as React Native. `core` is package-visible,
        // so reflection is deliberately confined to this diagnostic entry point.
        guard let core = Mirror(reflecting: sdk).children.first(where: { $0.label == "core" })?.value as? OctopusSDKCore else {
            sendUnityMessage("OctopusChannel", "OnDebugGetCommunityConfigError", "\(requestId)\nCould not reach the SDK core")
            return
        }
        guard let config = core.configRepository.communityConfig else {
            sendUnityMessage("OctopusChannel", "OnDebugGetCommunityConfigResult", "\(requestId)\nnull")
            return
        }
        do {
            let row: [String: Any] = [
                "exposeClientUserId": config.exposeClientUserId,
                "forceLoginOnStrongActions": config.forceLoginOnStrongActions,
                "displayAccountAge": config.displayAccountAge,
                "termsAcceptanceMode": String(describing: config.termsAcceptanceMode),
                "forceNicknameChoice": config.forceNicknameChoice,
                "consentTexts": consentTextsObject(config.consentTexts)
            ]
            let data = try JSONSerialization.data(withJSONObject: row)
            let json = String(decoding: data, as: UTF8.self)
            sendUnityMessage("OctopusChannel", "OnDebugGetCommunityConfigResult", "\(requestId)\n\(json)")
        } catch {
            sendUnityMessage("OctopusChannel", "OnDebugGetCommunityConfigError", "\(requestId)\n\(redactedNativeErrorMessage("Failed to read community config.", error))")
        }
    }
}
// MARK: - Client-object related posts (#166)

private var clientPostCancellables: [String: AnyCancellable] = [:]
private var clientPostObservationIds: [String: UUID] = [:]
private var clientPostTasks: [Int32: Task<Void, Never>] = [:]
private var clientPostSignContinuations: [Int32: CheckedContinuation<String, Error>] = [:]
private var clientPostSignCallback: BridgeShareSignCallback?

private func clearClientPostSession() {
    clientPostObservationIds.removeAll()
    clientPostCancellables.values.forEach { $0.cancel() }
    clientPostCancellables.removeAll()
    clientPostTasks.values.forEach { $0.cancel() }
    clientPostTasks.removeAll()
    let pending = clientPostSignContinuations.values
    clientPostSignContinuations.removeAll()
    pending.forEach { $0.resume(throwing: CancellationError()) }
}

@_cdecl("OctopusSdkSetClientPostSignCallback")
public func OctopusSdkSetClientPostSignCallback(callback: BridgeShareSignCallback?) {
    clientPostSignCallback = callback
}

@_cdecl("OctopusSdkSetClientPostSignature")
public func OctopusSdkSetClientPostSignature(requestId: Int32, signature: UnsafePointer<CChar>) {
    let value = String(cString: signature)
    DispatchQueue.main.async {
        guard let pending = clientPostSignContinuations.removeValue(forKey: requestId) else { return }
        if value.isEmpty { pending.resume(throwing: BridgeShareSignError.hostFailed) }
        else { pending.resume(returning: value) }
    }
}

@MainActor
private func requestClientPostSignature(_ requestId: Int32, _ fingerprint: String) async throws -> String {
    try Task.checkCancellation()
    guard let callback = clientPostSignCallback else { throw BridgeShareSignError.noCallback }
    return try await withCheckedThrowingContinuation { continuation in
        clientPostSignContinuations[requestId] = continuation
        "\(requestId)\n\(fingerprint)".withCString { callback($0) }
    }
}

@_cdecl("OctopusSdkFetchOrCreateClientObjectRelatedPost")
public func OctopusSdkFetchOrCreateClientObjectRelatedPost(
    requestId: Int32, json: UnsafePointer<CChar>, hasSigner: Int32
) {
    let payload = String(cString: json)
    clientPostTasks[requestId] = Task { @MainActor in
        defer { clientPostTasks.removeValue(forKey: requestId) }
        guard let sdk = octopus else {
            sendClientPostError(requestId, "other", "Call Initialize first")
            return
        }
        do {
            guard let data = payload.data(using: .utf8),
                  let row = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let objectId = row["objectId"] as? String, !objectId.isEmpty else {
                sendClientPostError(requestId, "missingObjectId", "An object id is required")
                return
            }
            func optional(_ key: String) -> String? {
                guard let value = row[key] as? String, !value.isEmpty else { return nil }
                return value
            }
            // C# sends the deprecated single image as the only element, and refuses more than
            // the native maximum first; a larger list still reaches the native SDK, which refuses it.
            var medias: [Octopus.ClientPost.Attachment] = []
            for media in (row["medias"] as? [[String: String]]) ?? [] {
                if let path = media["path"], !path.isEmpty {
                    let bytes = try await Task.detached { try Data(contentsOf: URL(fileURLWithPath: path)) }.value
                    medias.append(.localImage(bytes))
                } else if let remote = media["url"], !remote.isEmpty {
                    guard let url = URL(string: remote), let scheme = url.scheme?.lowercased(),
                          ["https", "http"].contains(scheme), url.host != nil else {
                        sendClientPostError(requestId, "fileDownload", "An absolute HTTP(S) image URL is required")
                        return
                    }
                    medias.append(.distantImage(url))
                }
            }
            try Task.checkCancellation()
            let button: OctopusLocalizedText?
            do {
                button = try (row["viewObjectButton"] as? [String: Any]).flatMap { try localizedText(from: $0) }
            } catch let error as OctopusLocalizedText.ValidationError {
                sendClientPostError(requestId, "invalidLocalizedText", error.debugDescription,
                                    localizedTextError: localizedTextErrorKind(error), languageCode: error.languageCode)
                return
            }
            let content = Octopus.ClientPost(clientObjectId: objectId, groupId: optional("groupId"),
                text: optional("text") ?? "", catchPhrase: optional("catchPhrase"), medias: medias,
                viewClientObjectButton: button)
            let signer: @Sendable (String) async throws -> String? = { fingerprint in
                if hasSigner == 0 { return nil }
                return try await requestClientPostSignature(requestId, fingerprint)
            }
            let post = try await sdk.fetchOrCreateClientObjectRelatedPost(content: content, tokenProvider: signer)
            if !Task.isCancelled {
                sendUnityMessage("OctopusChannel", "OnClientPostResult", "\(requestId)\n\(post.id)")
            }
        } catch let error as ClientPostError {
            if !Task.isCancelled {
                // ValidationError's fields are internal in 1.14.0. Do not infer kinds from descriptions.
                switch error {
                case .validation, .noNetwork, .serverError, .other:
                    sendClientPostError(requestId, "other", redactedNativeErrorMessage("Client post request failed.", error))
                }
            }
        } catch {
            if !Task.isCancelled { sendClientPostError(requestId, "other", redactedNativeErrorMessage("Client post request failed.", error)) }
        }
    }
}

@_cdecl("OctopusSdkStartObservingClientObjectRelatedPost")
public func OctopusSdkStartObservingClientObjectRelatedPost(objectId: UnsafePointer<CChar>, generation: Int32) {
    let id = String(cString: objectId)
    DispatchQueue.main.async {
        clientPostCancellables.removeValue(forKey: id)?.cancel()
        guard let sdk = octopus else {
            print("[Octopus SDK] Client post observation requires Initialize")
            return
        }
        let observationId = UUID()
        clientPostObservationIds[id] = observationId
        sendUnityMessage("OctopusChannel", "OnClientPostObservationStarted", "\(id)\n\(generation)")
        clientPostCancellables[id] = sdk.getClientObjectRelatedPostPublisher(clientObjectId: id)
            .receive(on: DispatchQueue.main)
            .sink { post in
                guard clientPostObservationIds[id] == observationId else { return }
                sendUnityMessage("OctopusChannel", "OnClientObjectRelatedPostChanged",
                    "\(id)\n\(post.map { clientPostToJson($0) } ?? "null")")
            }
    }
}

@_cdecl("OctopusSdkStopObservingClientObjectRelatedPost")
public func OctopusSdkStopObservingClientObjectRelatedPost(objectId: UnsafePointer<CChar>) {
    let id = String(cString: objectId)
    DispatchQueue.main.async {
        clientPostObservationIds.removeValue(forKey: id)
        clientPostCancellables.removeValue(forKey: id)?.cancel()
    }
}

private func clientPostToJson(_ post: any OctopusPost) -> String {
    let row: [String: Any] = [
        "id": post.id, "commentCount": post.commentCount, "viewCount": post.viewCount,
        "reactions": post.reactions.map { ["reactionKind": clientPostReactionToken($0.reaction), "count": $0.count] as [String: Any] },
        "userReactionKind": post.userReaction.map { clientPostReactionToken($0) } as Any? ?? NSNull()
    ]
    guard let data = try? JSONSerialization.data(withJSONObject: row),
          let json = String(data: data, encoding: .utf8) else { return "null" }
    return json
}

private func clientPostReactionToken(_ kind: OctopusReactionKind) -> String {
    switch kind {
    case .heart: return "Heart"
    case .joy: return "Joy"
    case .mouthOpen: return "MouthOpen"
    case .clap: return "Clap"
    case .cry: return "Cry"
    case .rage: return "Rage"
    case .unknown: return "Unknown"
    }
}

private func sendClientPostError(_ requestId: Int32, _ type: String, _ message: String,
                                 localizedTextError: String? = nil, languageCode: String? = nil) {
    var row = ["type": type, "message": message]
    if let localizedTextError { row["localizedTextError"] = localizedTextError }
    if let languageCode { row["languageCode"] = languageCode }
    guard let data = try? JSONSerialization.data(withJSONObject: row),
          let json = String(data: data, encoding: .utf8) else { return }
    sendUnityMessage("OctopusChannel", "OnClientPostError", "\(requestId)\n\(json)")
}

// MARK: - Icon overrides (OctopusSDK.SetIcons)

/// Loads an image like OctopusSdkSetLogo: a bundle path when it contains "/" (e.g. "Data/Raw/x.png"),
/// otherwise an asset-catalog name.
private func bridgeImage(_ resource: String) -> UIImage? {
    guard !resource.isEmpty else { return nil }
    guard resource.contains("/") else { return UIImage(named: resource) }
    let url = URL(fileURLWithPath: resource)
    let directory = url.deletingLastPathComponent().path
    let fileName = url.deletingPathExtension().lastPathComponent
    let ext = url.pathExtension.isEmpty ? nil : url.pathExtension
    guard let bundlePath = Bundle.main.path(forResource: fileName, ofType: ext, inDirectory: directory) else {
        return nil
    }
    return UIImage(contentsOfFile: bundlePath)
}

/// Bridge keys understood on iOS (OctopusSDK.IconSlotKey). The Android-only keys content.views,
/// content.like and profile.defaultAvatar have no iOS counterpart and are ignored.
private let iosIconKeys: Set<String> = [
    "groups.openList", "groups.selected", "groups.viewGroup",
    "content.post.creation.open", "content.post.creation.topicSelection",
    "content.post.creation.addPicture", "content.post.creation.deletePicture",
    "content.post.creation.addPoll", "content.post.creation.addPollOption",
    "content.post.creation.deletePoll", "content.post.creation.deletePollOption",
    "content.post.emptyFeedInGroups", "content.post.emptyFeedInCurrentUserProfile",
    "content.post.emptyFeedInOtherUserProfile", "content.post.notAvailable",
    "content.post.commentCount", "content.post.viewCount", "content.post.moreReactions",
    "content.post.likeNotSelected", "content.post.moderated",
    "content.comment.creation.open", "content.comment.creation.create",
    "content.comment.creation.addPicture", "content.comment.creation.deletePicture",
    "content.comment.emptyFeed", "content.comment.notAvailable",
    "content.comment.seeReplies", "content.comment.likeNotSelected",
    "content.reply.creation.open", "content.reply.creation.create",
    "content.reply.creation.addPicture", "content.reply.creation.deletePicture",
    "content.reply.likeNotSelected",
    "content.video.muted", "content.video.notMuted", "content.video.pause",
    "content.video.play", "content.video.replay",
    "content.poll.selectedOption",
    "content.reaction.heart", "content.reaction.joy", "content.reaction.mouthOpen",
    "content.reaction.clap", "content.reaction.cry", "content.reaction.rage",
    "content.delete", "content.report", "content.translation",
    "profile.addPicture", "profile.editPicture", "profile.addBio",
    "profile.emptyNotifications", "profile.report", "profile.notConnected", "profile.blockUser",
    "gamification.badge", "gamification.info", "gamification.rulesHeader",
    "settings.account", "settings.help", "settings.info", "settings.logout",
    "settings.deleteAccountWarning",
    "common.radio.on", "common.radio.off", "common.checkbox.on", "common.checkbox.off",
    "common.toggle.on", "common.toggle.off",
    "common.close", "common.moreActions", "common.activityButton", "common.listCellNavIndicator", "common.clearText",
    "screenStates.emptyContent", "screenStates.emptyNotifications",
    "screenStates.networkError", "screenStates.error",
]

/// Builds the native icon tree from slot key -> image; every missing slot keeps its native default.
private func bridgeIcons(_ images: [String: UIImage]) -> OctopusTheme.Assets.Icons {
    typealias Icons = OctopusTheme.Assets.Icons
    func pair(_ key: String) -> Icons.OnOff? {
        guard let on = images[key + ".on"], let off = images[key + ".off"] else { return nil }
        return Icons.OnOff(on: on, off: off)
    }
    return Icons(
        groups: Icons.Groups(
            openList: images["groups.openList"],
            selected: images["groups.selected"],
            viewGroup: images["groups.viewGroup"]),
        content: Icons.Content(
            post: Icons.Content.Post(
                creation: Icons.Content.Post.Creation(
                    open: images["content.post.creation.open"],
                    topicSelection: images["content.post.creation.topicSelection"],
                    addPicture: images["content.post.creation.addPicture"],
                    deletePicture: images["content.post.creation.deletePicture"],
                    addPoll: images["content.post.creation.addPoll"],
                    addPollOption: images["content.post.creation.addPollOption"],
                    deletePoll: images["content.post.creation.deletePoll"],
                    deletePollOption: images["content.post.creation.deletePollOption"]),
                emptyFeedInGroups: images["content.post.emptyFeedInGroups"],
                emptyFeedInCurrentUserProfile: images["content.post.emptyFeedInCurrentUserProfile"],
                emptyFeedInOtherUserProfile: images["content.post.emptyFeedInOtherUserProfile"],
                notAvailable: images["content.post.notAvailable"],
                commentCount: images["content.post.commentCount"],
                viewCount: images["content.post.viewCount"],
                moreReactions: images["content.post.moreReactions"],
                likeNotSelected: images["content.post.likeNotSelected"],
                moderated: images["content.post.moderated"]),
            comment: Icons.Content.Comment(
                creation: Icons.Content.Comment.Creation(
                    open: images["content.comment.creation.open"],
                    create: images["content.comment.creation.create"],
                    addPicture: images["content.comment.creation.addPicture"],
                    deletePicture: images["content.comment.creation.deletePicture"]),
                emptyFeed: images["content.comment.emptyFeed"],
                notAvailable: images["content.comment.notAvailable"],
                seeReply: images["content.comment.seeReplies"],
                likeNotSelected: images["content.comment.likeNotSelected"]),
            reply: Icons.Content.Reply(
                creation: Icons.Content.Reply.Creation(
                    open: images["content.reply.creation.open"],
                    create: images["content.reply.creation.create"],
                    addPicture: images["content.reply.creation.addPicture"],
                    deletePicture: images["content.reply.creation.deletePicture"]),
                likeNotSelected: images["content.reply.likeNotSelected"]),
            video: Icons.Content.Video(
                muted: images["content.video.muted"],
                notMuted: images["content.video.notMuted"],
                pause: images["content.video.pause"],
                play: images["content.video.play"],
                replay: images["content.video.replay"]),
            poll: Icons.Content.Poll(selectedOption: images["content.poll.selectedOption"]),
            reaction: Icons.Content.Reaction(
                heart: images["content.reaction.heart"],
                joy: images["content.reaction.joy"],
                mouthOpen: images["content.reaction.mouthOpen"],
                clap: images["content.reaction.clap"],
                cry: images["content.reaction.cry"],
                rage: images["content.reaction.rage"]),
            delete: images["content.delete"],
            report: images["content.report"],
            translation: images["content.translation"]),
        profile: Icons.Profile(
            addPicture: images["profile.addPicture"],
            editPicture: images["profile.editPicture"],
            addBio: images["profile.addBio"],
            emptyNotifications: images["profile.emptyNotifications"],
            report: images["profile.report"],
            notConnected: images["profile.notConnected"],
            blockUser: images["profile.blockUser"]),
        gamification: Icons.Gamification(
            badge: images["gamification.badge"],
            info: images["gamification.info"],
            rulesHeader: images["gamification.rulesHeader"]),
        settings: Icons.Settings(
            account: images["settings.account"],
            help: images["settings.help"],
            info: images["settings.info"],
            logout: images["settings.logout"],
            deleteAccountWarning: images["settings.deleteAccountWarning"]),
        common: Icons.Common(
            radio: pair("common.radio"),
            checkbox: pair("common.checkbox"),
            toggle: pair("common.toggle"),
            close: images["common.close"],
            moreActions: images["common.moreActions"],
            activityButton: images["common.activityButton"],
            listCellNavIndicator: images["common.listCellNavIndicator"],
            clearText: images["common.clearText"]),
        screenStates: Icons.ScreenStates(
            emptyContent: images["screenStates.emptyContent"],
            emptyNotifications: images["screenStates.emptyNotifications"],
            networkError: images["screenStates.networkError"],
            error: images["screenStates.error"]))
}

/// Replaces every icon override; an empty array restores the native defaults. Payload:
/// [{"slot": "<OctopusSDK.IconSlotKey>", "resource": "<bundle path or asset name>"}].
@_cdecl("OctopusSdkSetIcons")
public func OctopusSdkSetIcons(json: UnsafePointer<Int8>) {
    OctopusSdkClose(keepState: false)
    guard let data = String(cString: json).data(using: .utf8),
          let rows = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
        print("OctopusSdkSetIcons: invalid payload; native icons kept")
        icons = nil
        return
    }
    var images: [String: UIImage] = [:]
    for row in rows {
        guard let slot = row["slot"] as? String,
              let resource = row["resource"] as? String, !resource.isEmpty else { continue }
        guard iosIconKeys.contains(slot) else {
            print("OctopusSdkSetIcons: '\(slot)' has no iOS icon; ignored")
            continue
        }
        guard let image = bridgeImage(resource) else {
            print("OctopusSdkSetIcons: image '\(resource)' not found for '\(slot)'; default kept")
            continue
        }
        images[slot] = image
    }
    icons = images.isEmpty ? nil : bridgeIcons(images)
}
