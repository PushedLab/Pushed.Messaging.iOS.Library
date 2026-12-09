import Foundation
import UIKit
import UserNotifications
import BackgroundTasks
import DeviceKit
import CommonCrypto

private typealias IsPushedInited = @convention(c) (Any, Selector, String) -> Void
private typealias ApplicationRemoteNotification = @convention(c) (Any, Selector, UIApplication, [AnyHashable : Any], @escaping (UIBackgroundFetchResult) -> Void) -> Void
private typealias ApplicationApnsToken = @convention(c) (Any, Selector, UIApplication, Data) -> Void
private typealias ApplicationPerformFetch = @convention(c) (Any, Selector, UIApplication, @escaping (UIBackgroundFetchResult) -> Void) -> Void


// MARK: - Constants

/// App Group identifier used for sharing data between main app and extensions
/// Make sure this matches the App Group configured in your project settings
private let kPushedAppGroupIdentifier = "group.ru.pushed.messaging"

/**
 PushedMessaging - iOS Push Messaging Library with WebSocket support
 
 WebSocket functionality requires iOS 13.0 or later.
 Use `isWebSocketAvailable` to check if WebSocket is supported on the current device.
 
 Example usage:
 
 ```swift
 // Setup the library
 PushedMessaging.setup(self, askPermissions: true, loggerEnabled: true)
 
 // Check WebSocket availability before enabling
 if PushedMessaging.isWebSocketAvailable {
     // Enable WebSocket for real-time messaging
     PushedMessaging.enableWebSocket()
     
     // Set up WebSocket callbacks
     PushedMessaging.onWebSocketStatusChange = { status in
         print("WebSocket status: \(status.rawValue)")
     }
     
     PushedMessaging.onWebSocketMessageReceived = { messageJson in
         print("Received WebSocket message: \(messageJson)")
         // Return true if you handled the message, false to show default notification
         return false
     }
 } else {
     print("WebSocket requires iOS 13.0 or later")
 }
 ```
 */
public class PushedMessaging: NSProxy {
    public enum PushedServiceStatus: String {
        case connected = "Connected"
        case disconnected = "Disconnected"
        case connecting = "Connecting"
    }
    private static var pushedToken: String?
    private static let defaultSdkVersion = "iOS Native 1.2.4"
    private static var sdkVersion: String = defaultSdkVersion
    private static let operatingSystem = "iOS \(UIDevice.current.systemVersion)"
    
    // MARK: - Environment Configuration
    
    public enum PushedEnvironment: String {
        case prod
        case dev
        case load
    }
    
    public struct PushedEndpoints {
        public let wsHost: String
        public let tokensHost: String
        public let apiHost: String
        public let pubHost: String
    }
    
    public static var currentEnvironment: PushedEnvironment = .prod
    
    public static var endpoints: PushedEndpoints {
        switch currentEnvironment {
        case .prod:
            return PushedEndpoints(
                wsHost: "sub.multipushed.ru",
                tokensHost: "sub.multipushed.ru",
                apiHost: "api.multipushed.ru",
                pubHost: "pub.multipushed.ru"
            )
        case .dev:
            return PushedEndpoints(
                wsHost: "sub.pushed.dev",
                tokensHost: "sub.pushed.dev",
                apiHost: "api.pushed.dev",
                pubHost: "pub.pushed.dev"
            )
        case .load:
            return PushedEndpoints(
                wsHost: "sub.multipushed.online",
                tokensHost: "sub.multipushed.online",
                apiHost: "api.multipushed.online",
                pubHost: "pub.multipushed.online"
            )
        }
    }
    
    private static var apnsService: APNSService?
    private static var appDelegateProxy: AppDelegateProxy?
    @available(iOS 13.0, *)
    private static var pushedService: PushedService?

    private static var voipService: VoipService?
    // MARK: - NotificationCenter Delegate Proxy (for APNs deduplication)

    private class NotificationCenterProxy: NSObject, UNUserNotificationCenterDelegate {
        weak var original: UNUserNotificationCenterDelegate?

        init(original: UNUserNotificationCenterDelegate?) {
            self.original = original
        }

        func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification, withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
            let isRemotePush = notification.request.trigger is UNPushNotificationTrigger

            // Deduplication has to come first: the active-state branches below return early,
            // so a duplicate APNs copy of a message already shown via WebSocket used to slip
            // through whenever showAPNSWhenActive was on.
            if isRemotePush, PushedMessaging.apnsService?.isEnabled ?? false,
               let msgId = notification.request.content.userInfo["messageId"] as? String,
               PushedMessaging.isMessageProcessed(msgId) {
                PushedMessaging.addLog("[Delegate] Suppressing APNs UI for already processed messageId: \(msgId)")
                completionHandler([])
                return
            }

            // Active + remote APNs: forward to host (e.g. Flutter) but suppress banner UI.
            // Active + local notification (WebSocket / host-scheduled): respect host delegate options.
            if UIApplication.shared.applicationState == .active {
                if isRemotePush {
                    if PushedMessagingiOSLibrary.showAPNSWhenActive {
                        PushedMessagingiOSLibrary.addLog("[Delegate] App active - showAPNSWhenActive=true, forwarding remote push to original delegate")
                        if let orig = original, orig.responds(to: #selector(userNotificationCenter(_:willPresent:withCompletionHandler:))) {
                            orig.userNotificationCenter?(center, willPresent: notification, withCompletionHandler: { options in
                                completionHandler(options)
                            })
                        } else {
                            completionHandler([.alert, .badge, .sound])
                        }
                    } else {
                        PushedMessagingiOSLibrary.addLog("[Delegate] App active - showAPNSWhenActive=false, suppressing remote push")
                        if let orig = original, orig.responds(to: #selector(userNotificationCenter(_:willPresent:withCompletionHandler:))) {
                            orig.userNotificationCenter?(center, willPresent: notification, withCompletionHandler: { _ in
                                completionHandler([])
                            })
                        } else {
                            completionHandler([])
                        }
                    }
                    return
                }

                PushedMessagingiOSLibrary.addLog("[Delegate] App active - forwarding local notification to original delegate")
                if let orig = original, orig.responds(to: #selector(userNotificationCenter(_:willPresent:withCompletionHandler:))) {
                    orig.userNotificationCenter?(center, willPresent: notification, withCompletionHandler: completionHandler)
                } else if #available(iOS 14.0, *) {
                    completionHandler([.list, .banner, .badge, .sound])
                } else {
                    completionHandler([.alert, .badge, .sound])
                }
                return
            }
            if let orig = original, orig.responds(to: #selector(userNotificationCenter(_:willPresent:withCompletionHandler:))) {
                orig.userNotificationCenter?(center, willPresent: notification, withCompletionHandler: completionHandler)
            } else {
                if #available(iOS 14.0, *) {
                    completionHandler([.banner, .badge, .sound])
                } else {
                    completionHandler([.alert, .badge, .sound])
                }
            }
        }

        func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse, withCompletionHandler completionHandler: @escaping () -> Void) {
            PushedMessaging.confirmMessage(response)
            
            if let orig = original, orig.responds(to: #selector(userNotificationCenter(_:didReceive:withCompletionHandler:))) {
                orig.userNotificationCenter?(center, didReceive: response, withCompletionHandler: completionHandler)
            } else {
                completionHandler()
            }
        }
    }

    private static var notificationCenterProxy: NotificationCenterProxy?
    private static let mainKey = "Rt9n4BbW7Y97fhUkyygddZ8sr8xPNYaU"
    private static let bgProcessingIdentifier = "ru.pushed.messaging"
    private static let bgRefreshIdentifier = "ru.pushed.messaging.refresh"
    private static var bgTasksEnabled: Bool = true

    /// When `true`, APNs notifications that arrive while the app is active are shown to the user
    /// (using options from the original delegate, or [.alert, .badge, .sound] as fallback).
    /// When `false` (default), they are suppressed — the SDK relies on WebSocket delivery instead.
    /// Set to `true` if your app uses APNs as the primary notification channel without WebSocket deduplication.
    public static var showAPNSWhenActive: Bool = false
    /// BGTaskScheduler requires handlers to be registered before `application(_:didFinishLaunchingWithOptions:)` returns.
    /// Flutter invokes `setup()` later via the plugin, so registration must happen earlier (see `registerBackgroundTaskHandlersAtLaunch()`).
    private static var didRegisterBackgroundTaskHandlers: Bool = false

    // MARK: - Message Deduplication

    private static let maxStoredMessageIds = 1000

    private static let processedMessageIdsKey = "pushedMessaging.processedMessageIds"

    /// Written by a Notification Service Extension. The extension is a separate process
    /// with its own `UserDefaults.standard`, so the App Group is the only shared ground.
    private static let extensionProcessedMessageIdsKey = "pushedMessaging.extensionProcessedMessageIds"

    private static var sharedDefaults: UserDefaults? {
        return UserDefaults(suiteName: kPushedAppGroupIdentifier)
    }

    static func isMessageProcessed(_ messageId: String) -> Bool {
        // Three stores, because a message can be recorded by either process. With the app
        // killed only the extension runs, and what it recorded has to count — otherwise the
        // socket replays the message on the next launch and the host shows it a second time.
        var already = (UserDefaults.standard.array(forKey: processedMessageIdsKey) as? [String] ?? []).contains(messageId)
        var source = "app"

        if !already, let shared = sharedDefaults {
            if (shared.array(forKey: processedMessageIdsKey) as? [String] ?? []).contains(messageId) {
                already = true
                source = "app group"
            } else if (shared.array(forKey: extensionProcessedMessageIdsKey) as? [String] ?? []).contains(messageId) {
                already = true
                source = "extension"
            }
        }

        addLog("[Dedup] Check processed for messageId: \(messageId) → \(already)\(already ? " (via \(source))" : "")")
        return already
    }

    static func markMessageProcessed(_ messageId: String) {
        func append(to defaults: UserDefaults) -> Int {
            var processed = defaults.array(forKey: processedMessageIdsKey) as? [String] ?? []
            guard !processed.contains(messageId) else { return processed.count }
            processed.append(messageId)
            // Keep only the most recent `maxStoredMessageIds` elements to avoid unbounded growth
            if processed.count > maxStoredMessageIds {
                processed = Array(processed.suffix(maxStoredMessageIds))
            }
            defaults.set(processed, forKey: processedMessageIdsKey)
            return processed.count
        }

        let total = append(to: .standard)
        // Mirrored so an extension can see what the app already handled.
        if let shared = sharedDefaults {
            _ = append(to: shared)
        }
        addLog("[Dedup] Stored messageId as processed: \(messageId). Total stored: \(total)")
    }

    /// Set to true if you have a Notification Service Extension that handles message confirmation
    /// This will prevent duplicate confirmation requests from the main app
    public static var extensionHandlesConfirmation: Bool = false

    public static var onClientTokenReceived: ((String) -> Void)?

    public static var clientToken: String? {
        return pushedToken
    }
    
    public static var webSocketStatus: PushedServiceStatus {
        if #available(iOS 13.0, *) {
            return pushedService?.status ?? .disconnected
        } else {
            return .disconnected
        }
    }
    
    public static var isAPNSEnabled: Bool {
        return apnsService?.isEnabled ?? false
    }

    // MARK: - Who draws the notification

    /// False when APNs is going to draw the banner itself.
    ///
    /// With the app backgrounded iOS presents the APNs alert on its own — `willPresent` is
    /// not called and nothing in the app can suppress it. A notification the host schedules
    /// from the same message then shows up as a second banner; removing it afterwards only
    /// clears Notification Center, the banner has already been displayed.
    ///
    /// A host that draws its own notification out of `onWebSocketMessageReceived` must
    /// check this before scheduling. The SDK applies the same rule to the notifications it
    /// draws itself.
    public static var shouldHostDisplayWebSocketNotification: Bool {
        return !(isAPNSEnabled && isAppInBackground)
    }

    /// The same rule plus "this exact message has already been shown" — over APNs, or by a
    /// Notification Service Extension while the app was killed. Prefer this overload: the
    /// payload of an already shown message still reaches the host, and only this tells the
    /// host that drawing it again would be a duplicate.
    public static func shouldHostDisplayNotification(messageId: String) -> Bool {
        guard !isMessageProcessed(messageId) else { return false }
        return shouldHostDisplayWebSocketNotification
    }

    /// `UIApplication.shared.applicationState` may only be read from the main thread, and
    /// the WebSocket callbacks do not run there — hence the cached copy.
    static var isAppInBackground: Bool {
        if Thread.isMainThread {
            cachedAppInBackground = UIApplication.shared.applicationState == .background
        }
        return cachedAppInBackground
    }

    private static var cachedAppInBackground = false
    private static var appStateObserversInstalled = false

    private static func installAppStateObservers() {
        guard !appStateObserversInstalled else { return }
        appStateObserversInstalled = true

        NotificationCenter.default.addObserver(
            forName: UIApplication.didEnterBackgroundNotification,
            object: nil,
            queue: .main
        ) { _ in cachedAppInBackground = true }

        NotificationCenter.default.addObserver(
            forName: UIApplication.willEnterForegroundNotification,
            object: nil,
            queue: .main
        ) { _ in cachedAppInBackground = false }
    }

    // MARK: - VoIP

    public static var isVoipEnabled: Bool {
        return voipService?.isEnabled ?? false
    }

    /// Current PushKit token. Separate from the APNS token and sent under `transportKind: ApnsVoip`.
    public static var voipToken: String? {
        return voipService?.lastVoipToken
    }

    /// Fired when PushKit issues the voip token. It is never available right after
    /// enableVoip returns — iOS delivers it asynchronously, and on a first launch that
    /// takes a moment, so a host that needs to show or forward it has to wait for this.
    public static var onVoipTokenReceived: ((String) -> Void)?

    /// Fired when a voip push arrives and the system call screen is already on screen.
    public static var onIncomingCall: ((PushedCall) -> Void)?

    /// Fired when the user accepts the call. Start the SIP session here.
    public static var onCallAnswered: ((PushedCall) -> Void)?

    /// Fired when the user rejects the call or it times out.
    public static var onCallDeclined: ((PushedCall) -> Void)?

    /// transportKind used when confirming voip delivery. Set to "Apns" if the backend
    /// has not got the `ApnsVoip` value yet.
    public static var voipConfirmTransportKind: String = "ApnsVoip"

    /// Dismisses the system call screen — remote hangup, SIP failure, or app-side cancel.
    public static func reportCallEnded(_ callId: String) {
        voipService?.reportCallEnded(callId)
    }

    public static func enableVoip(callerName: String = "Pushed") {
        voipService?.enable(callerName: callerName)
    }

    public static func disableVoip() {
        voipService?.disable()
    }

    // MARK: - Slots

    private static let slotsDefaultsKey = "pushedMessaging.slots"

    /// Slots asked for before the APNS token existed. Registered once it arrives.
    private static var pendingSlots: [String] = []
    private static let pendingSlotsLock = NSLock()

    /// Fired when a slot gets its client token, including deferred registrations that
    /// complete long after `addSlot` returned.
    public static var onSlotTokenReceived: ((String, String) -> Void)?

    private static func rememberPendingSlot(_ slotId: String) {
        pendingSlotsLock.lock()
        defer { pendingSlotsLock.unlock() }
        guard !pendingSlots.contains(slotId) else { return }
        pendingSlots.append(slotId)
    }

    private static func flushPendingSlots() {
        pendingSlotsLock.lock()
        let waiting = pendingSlots
        pendingSlots = []
        pendingSlotsLock.unlock()

        guard !waiting.isEmpty else { return }
        addLog("[Slots] APNS token available — registering deferred slots: \(waiting.joined(separator: ", "))")
        for slot in waiting {
            addSlot(slot) { _ in }
        }
    }

    /// Slots registered in addition to the default one.
    public static var slots: [String] {
        return UserDefaults.standard.stringArray(forKey: slotsDefaultsKey) ?? []
    }

    private static func rememberSlot(_ slotId: String) {
        var current = slots
        guard !current.contains(slotId) else { return }
        current.append(slotId)
        UserDefaults.standard.set(current, forKey: slotsDefaultsKey)
    }

    private static func forgetSlot(_ slotId: String) {
        UserDefaults.standard.set(slots.filter { $0 != slotId }, forKey: slotsDefaultsKey)
    }

    /// slotId -> client token for every slot that has one, default slot included.
    public static func slotTokens() -> [String: String] {
        var result: [String: String] = [:]
        if let token = clientToken ?? getSecToken(), !token.isEmpty {
            result[defaultSlot] = token
        }
        for slot in slots {
            if let token = getSecToken(slot: slot), !token.isEmpty {
                result[slot] = token
            }
        }
        return result
    }

    /// Registers an independent client token for the slot, carrying the same device APNS
    /// token. A client token belongs to whichever application publishes into it first, so
    /// a second contour needs a token of its own.
    ///
    /// No extra socket is opened: a backgrounded iOS app cannot hold one, so delivery for
    /// every slot rides APNS. What matters here is a separate registration.
    public static func addSlot(_ slotId: String, completion: @escaping (String?) -> Void) {
        guard !slotId.isEmpty else {
            addLog("[Slots] The default slot cannot be registered as a named one")
            completion(nil)
            return
        }

        var parameters: [String: Any] = [
            "clientToken": getSecToken(slot: slotId) ?? "",
            "platform": "ios",
            "operatingSystem": operatingSystem,
            "sdkVersion": sdkVersion,
            "mobileDeviceName": Device.current.description,
        ]

        // Registering with an empty deviceSettings claims the slot has no transports at
        // all, which is worse than not registering: the slot ends up reachable by nothing
        // and nothing ever revisits it. Wait for the APNS token instead.
        guard apnsService?.isEnabled ?? false,
              let apnsToken = apnsService?.lastApnsToken,
              !apnsToken.isEmpty else {
            addLog("[Slots] \(slotId): no APNS token yet — registration deferred")
            rememberPendingSlot(slotId)
            completion(nil)
            return
        }
        parameters["deviceSettings"] = [["deviceToken": apnsToken, "transportKind": "Apns"]]

        guard let url = URL(string: "https://\(endpoints.tokensHost)/v2/tokens"),
              let body = try? JSONSerialization.data(withJSONObject: parameters) else {
            addLog("[Slots] \(slotId): cannot build the request")
            completion(nil)
            return
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.addValue("application/json", forHTTPHeaderField: "Content-Type")
        request.addValue("application/json", forHTTPHeaderField: "Accept")
        request.httpBody = body
        addLog("[Slots] \(slotId): registering at \(endpoints.tokensHost)")

        URLSession.shared.dataTask(with: request) { data, response, error in
            if let error = error {
                addLog("[Slots] \(slotId): request error: \(error.localizedDescription)")
                completion(nil)
                return
            }
            let statusCode = (response as? HTTPURLResponse)?.statusCode ?? 0
            guard (200...299).contains(statusCode),
                  let data = data,
                  let parsed = try? JSONSerialization.jsonObject(with: data),
                  let json = parsed as? [String: Any],
                  let model = json["model"] as? [String: Any],
                  let token = model["clientToken"] as? String,
                  !token.isEmpty else {
                let text = data.flatMap { String(data: $0, encoding: .utf8) } ?? "(no body)"
                addLog("[Slots] \(slotId): registration failed, status=\(statusCode) body=\(text.prefix(300))")
                completion(nil)
                return
            }
            _ = saveSecToken(token, slot: slotId)
            rememberSlot(slotId)
            addLog("[Slots] \(slotId): token \(token.prefix(8))…")
            onSlotTokenReceived?(slotId, token)
            completion(token)
        }.resume()
    }

    /// Drops the slot and its token.
    public static func removeSlot(_ slotId: String) {
        guard !slotId.isEmpty else { return }
        deleteSecToken(slot: slotId)
        forgetSlot(slotId)
        addLog("[Slots] \(slotId): removed")
    }

    public static var onWebSocketStatusChange: ((PushedServiceStatus) -> Void)?
    
    /// WebSocket message received callback - return true if message was handled
    public static var onWebSocketMessageReceived: ((String) -> Bool)?

    // MARK: - Hosts that do not own the AppDelegate
    //
    // React Native and friends cannot add methods to the app's delegate, and the delegate
    // proxy was written assuming the host can. Everything below is opt-in and inert by
    // default, so existing integrations behave exactly as before.

    /// Resolve the proxied AppDelegate methods through implementations captured at swizzle
    /// time instead of looking them up at call time. The lookup resolves to the proxy
    /// itself, which makes it call into itself without end.
    public static var hostOwnsAppDelegate: Bool = true

    /// Fired for every APNS message the SDK considers new. Hosts that are not the
    /// AppDelegate never see the forwarded call and would otherwise get nothing.
    public static var onApnsMessageReceived: (([AnyHashable: Any]) -> Void)?

    
    public static var isWebSocketAvailable: Bool {
        if #available(iOS 13.0, *) {
            return true
        } else {
            return false
        }
    }
    
    private static func addLog(_ event: String){
        print("📣 Pushed: \(event)")
        if(UserDefaults.standard.bool(forKey: "pushedMessaging.loggerEnabled")){
            let log=UserDefaults.standard.string(forKey: "pushedMessaging.pushedLog") ?? ""
            UserDefaults.standard.set(log+"\(Date()): \(event)\n", forKey: "pushedMessaging.pushedLog")
        }
    }
    
    ///Returns the service log(debug only)
    public static func getLog() -> String {
        return UserDefaults.standard.string(forKey: "pushedMessaging.pushedLog") ?? ""
    }

    private static func deleteSecToken(slot slotId: String) {
        var query: [CFString: Any] = [kSecClass: kSecClassGenericPassword]
        query[kSecAttrAccount] = slotAccount(slotId)
        query[kSecAttrService] = "pushed_messaging_service"
        query[kSecAttrAccessible] = kSecAttrAccessibleAfterFirstUnlock
        query[kSecAttrSynchronizable] = false
        SecItemDelete(query as CFDictionary)
    }

    /// Clear Pushed token for testing purposes
    public static func clearTokenForTesting() {
        addLog("Clearing Pushed token for testing")
        
        var query: [CFString: Any] = [kSecClass: kSecClassGenericPassword]
        query[kSecAttrAccount] = "pushed_token"
        query[kSecAttrService] = "pushed_messaging_service"
        query[kSecAttrAccessible] = kSecAttrAccessibleAfterFirstUnlock
        query[kSecAttrSynchronizable] = false
        let status = SecItemDelete(query as CFDictionary)
        
        if status == errSecSuccess {
            addLog("Token successfully removed from Keychain")
        } else if status == errSecItemNotFound {
            addLog("Token not found in Keychain")
        } else {
            addLog("Failed to remove token from Keychain: \(status)")
        }
        
        pushedToken = nil
        
        if #available(iOS 13.0, *) {
            pushedService?.stopConnection()
        }
        
        addLog("Token cleared successfully")
    }

    /// Refresh Pushed token with optional applicationId
    public static func refreshTokenWithApplicationId(_ applicationId: String?) {
        addLog("🔍 DEBUG: refreshTokenWithApplicationId called with: '\(applicationId ?? "nil")'")
        addLog("🔍 DEBUG: applicationId is nil: \(applicationId == nil)")
        addLog("🔍 DEBUG: applicationId isEmpty: \(applicationId?.isEmpty ?? true)")
        addLog("Refreshing token with applicationId: \(applicationId ?? "nil")")
        let tokenToUse = (apnsService?.isEnabled ?? false) ? apnsService?.lastApnsToken : nil
        if tokenToUse == nil {
            addLog("🔍 DEBUG: No stored APNS token available, deviceSettings will be empty")
        } else {
            addLog("🔍 DEBUG: Using stored APNS token in request")
        }
        refreshPushedToken(in: nil, apnsToken: tokenToUse, applicationId: applicationId)
    }

    private static func aesEncrypty(_ message:String,key:String,ivkey:String, operation:Int) -> String? {
        var data = message.data(using: .utf8)!
        if operation == kCCDecrypt{
            data=Data(base64Encoded: message)!
        }
        let ivData  = ivkey.data(using: .utf8)!
        let keyData = key.data(using: .utf8)!
        let cryptLength  = size_t(data.count+kCCBlockSizeAES128)
        var cryptData = Data(count:cryptLength)
        let keyLength = size_t(kCCKeySizeAES128)
        let options   = CCOptions(kCCOptionPKCS7Padding)
        var numBytesEncrypted :size_t = 0
        let cryptStatus = cryptData.withUnsafeMutableBytes {cryptBytes in
            data.withUnsafeBytes {dataBytes in
                ivData.withUnsafeBytes {ivBytes in
                    keyData.withUnsafeBytes {keyBytes in
                        CCCrypt(CCOperation(operation),
                                CCAlgorithm(kCCAlgorithmAES),
                                options,
                                keyBytes, keyLength,
                                ivBytes,
                                dataBytes, data.count,
                                cryptBytes, cryptLength,
                                &numBytesEncrypted)
                        }
                    }
                }
            }

            if UInt32(cryptStatus) == UInt32(kCCSuccess) {
                cryptData.removeSubrange(numBytesEncrypted..<cryptData.count)

            } else {
                addLog("🔍 DEBUG: error")
                return nil
            }
        
        if operation == kCCDecrypt{
            return String(data: cryptData, encoding: .utf8)
        }
        return cryptData.base64EncodedString()

    }

    /// A slot is one independent registration: its own client token under the same
    /// device APNs token. The default slot keeps the historical Keychain account name,
    /// so installs that never add a slot are untouched.
    static let defaultSlot = ""

    private static func slotAccount(_ slotId: String) -> String {
        return slotId.isEmpty ? "pushed_token" : "pushed_token_\(slotId)"
    }

    private static func saveSecToken(_ token:String, slot slotId: String = defaultSlot)->Bool{
        addLog("🔍 DEBUG: Save sec token (slot: \(slotId.isEmpty ? "default" : slotId))")
        var secToken=aesEncrypty("encrypted:\(token)", key: mainKey, ivkey: "xjPamAwc7QLYQkhm", operation: kCCEncrypt)
        if secToken==nil {
            addLog("🔍 DEBUG: nil token")
           secToken=token
        }
        var query: [CFString: Any] = [kSecClass: kSecClassGenericPassword]
        query[kSecAttrAccount] = slotAccount(slotId)
        query[kSecAttrService] = "pushed_messaging_service"
        query[kSecReturnData] = false
        query[kSecAttrAccessible] = kSecAttrAccessibleAfterFirstUnlock
        query[kSecAttrSynchronizable] = false
        var status = SecItemCopyMatching(query as CFDictionary, nil)
        query[kSecReturnData] = true
        if status == errSecSuccess {
            SecItemDelete(query as CFDictionary)
        }
        query[kSecValueData] = secToken!.data(using: .utf8)
        status = SecItemAdd(query as CFDictionary, nil)
        return status == errSecSuccess
        
    }
    
    private static func getSecToken(slot slotId: String = defaultSlot)->String?{
        addLog("🔍 DEBUG: Get sec token (slot: \(slotId.isEmpty ? "default" : slotId))")
        var query: [CFString: Any] = [kSecClass: kSecClassGenericPassword]
        query[kSecAttrAccount] = slotAccount(slotId)
        query[kSecAttrService] = "pushed_messaging_service"
        query[kSecReturnData] = true
        query[kSecAttrAccessible] = kSecAttrAccessibleAfterFirstUnlock
        query[kSecAttrSynchronizable] = false
        var ref: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &ref)
        guard status == errSecSuccess, let data = ref as? Data else {
            return nil
        }
        let token = String(data: data, encoding: .utf8)
        addLog("🔍 DEBUG: Raw token: \(token)")
        var secToken=aesEncrypty(token!, key: mainKey, ivkey: "xjPamAwc7QLYQkhm", operation: kCCDecrypt)
        if(secToken != nil && secToken!.starts(with: "encrypted:")){
            addLog("🔍 DEBUG: decrypted token: \(secToken)")
            return secToken!.replacingOccurrences(of: "encrypted:", with: "")
        }
        addLog("🔍 DEBUG: token not encrypted")
        // Re-encrypt in place. Without the slot this wrote a slot's token into the
        // default slot and silently replaced it.
        _ = saveSecToken(token!, slot: slotId)
        return token
    }

    /// Flutter plugin (`FlutterPushedMessagingPlugin`) stores Dart `applicationId` here before calling `setup`.
    /// The APNS device-token path must reuse it on `/v2/tokens`, otherwise the request omits `applicationId`
    /// (see `refreshPushedToken` guard) and APNS may not bind to the correct Pushed application.
    private static let pushedPluginApplicationIdUserDefaultsKey = "pushed_plugin_applicationId"

    /// Resolves `applicationId` for token refresh when the call site does not receive it (e.g. APNS callback).
    private static func resolvedPluginApplicationIdForTokenRefresh(source: String) -> String? {
        let raw = UserDefaults.standard.string(forKey: pushedPluginApplicationIdUserDefaultsKey)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if let id = raw, !id.isEmpty {
            let prefix = id.prefix(8)
            addLog("🔍 DEBUG: [applicationId fix] \(source): resolved from UserDefaults key '\(pushedPluginApplicationIdUserDefaultsKey)' prefix=\(prefix)… length=\(id.count)")
            return id
        }
        addLog("🔍 DEBUG: [applicationId fix] \(source): no value for UserDefaults key '\(pushedPluginApplicationIdUserDefaultsKey)' (Flutter init may not have run yet or applicationId was omitted)")
        return nil
    }

    private static func refreshPushedToken(in object: AnyObject?, apnsToken: String?, applicationId: String? = nil, includeVoip: Bool = true){

        addLog("🔍 DEBUG: refreshPushedToken called with applicationId: '\(applicationId ?? "nil")'")
        
        var clientToken = pushedToken
        if(clientToken == nil) {
            clientToken = getSecToken()
        }

        /// Token we already had before calling `/v2/tokens`. If non-empty and the server returns a different
        /// `clientToken`, we keep this value so registration/APNS refresh does not rotate the client token.
        let tokenSentInRequest = (clientToken ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let sentPrefix = tokenSentInRequest.isEmpty ? "(empty)" : String(tokenSentInRequest.prefix(8))
        let hasApns = (apnsToken?.isEmpty == false)
        addLog("🔍 [tokenDiag] /v2/tokens request: env=\(currentEnvironment.rawValue) tokensHost=\(endpoints.tokensHost) tokenSentPrefix=\(sentPrefix)… len=\(tokenSentInRequest.count) hasApnsBody=\(hasApns)")
        
        var parameters: [String: Any] = ["clientToken": clientToken ?? ""]
        
        // Include applicationId if provided
        if let applicationId = applicationId, !applicationId.isEmpty {
            parameters["applicationId"] = applicationId
            addLog("🔍 DEBUG: Including applicationId in request: \(applicationId)")
            addLog("Including applicationId in request: \(applicationId)")
        } else {
            addLog("🔍 DEBUG: applicationId is nil or empty, not including in request")
            addLog("🔍 DEBUG: applicationId == nil: \(applicationId == nil)")
            addLog("🔍 DEBUG: applicationId?.isEmpty: \(applicationId?.isEmpty ?? true)")
        }
        
        // Include deviceSettings based on APNS/VoIP enabled state and token availability
        var deviceSettings: [[String: Any]] = []

        if let apnsToken = apnsToken, apnsService?.isEnabled ?? false {
            deviceSettings.append(["deviceToken": apnsToken, "transportKind": "Apns"])
            addLog("Including APNS token in deviceSettings")
        } else if apnsService?.isEnabled ?? false {
            addLog("APNS enabled but no token provided")
        } else {
            addLog("APNS disabled - WebSocket-only mode")
        }

        // VoIP token lives in a separate transport slot, so it never overwrites the APNS one
        var sentVoip = false
        if includeVoip, voipService?.isEnabled ?? false {
            if let voipToken = voipService?.lastVoipToken, !voipToken.isEmpty {
                deviceSettings.append(["deviceToken": voipToken, "transportKind": "ApnsVoip"])
                sentVoip = true
                addLog("Including VoIP token in deviceSettings")
            } else {
                addLog("VoIP enabled but no token yet")
            }
        }

        // An empty list is not "nothing to update", it states the token has no transports
        // at all and drops the stored APNS route — so a refresh that runs before the APNS
        // token arrives used to silently unsubscribe the device until the next good one.
        // Omitting the key leaves the server's copy alone, which is what the Android SDK
        // already does (PushedService.kt: `if (deviceSettings.length() > 0)`).
        if deviceSettings.isEmpty {
            addLog("Nothing to report in deviceSettings — omitting the key to keep the stored route")
        } else {
            parameters["deviceSettings"] = deviceSettings
        }
        
            parameters["operatingSystem"] = operatingSystem

        let alerts = UserDefaults.standard.bool(forKey: "pushedMessaging.alertEnabled")

        parameters["displayPushNotificationsPermission"] = alerts


        parameters["sdkVersion"] = sdkVersion
        
        // Add human-readable device name and hardware model identifier
        parameters["mobileDeviceName"] = Device.current.description 

        parameters["platform"] = "ios"


        let tokenUrl = "https://\(endpoints.tokensHost)/v2/tokens"
        addLog("🔗 Token refresh URL: \(tokenUrl) (env: \(currentEnvironment.rawValue), tokensHost: \(endpoints.tokensHost))")
        let url = URL(string: tokenUrl)!
        let session = URLSession.shared
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.addValue("application/json", forHTTPHeaderField: "Content-Type")
        request.addValue("application/json", forHTTPHeaderField: "Accept")
        addLog("Post Request body: \(parameters)")
        addLog("Device name (friendly): \(Device.current.description)")
        
        // Debug: Show final JSON that will be sent
        do {
            let jsonData = try JSONSerialization.data(withJSONObject: parameters)
            if let jsonString = String(data: jsonData, encoding: .utf8) {
                addLog("🔍 DEBUG: Final JSON being sent: \(jsonString)")
            }
        } catch {
            addLog("🔍 DEBUG: Could not serialize parameters to JSON for logging")
        }

        do {
            request.httpBody = try JSONSerialization.data(withJSONObject: parameters)
        } catch let error {
            addLog(error.localizedDescription)
            return
        }
        let task = session.dataTask(with: request) { data, response, error in
            if let error = error {
                addLog("Post Request Error: \(error.localizedDescription)")
                return
            }
            let httpResponse = response as? HTTPURLResponse
            let statusCode = httpResponse?.statusCode ?? -1
            let responseBody = data.flatMap { String(data: $0, encoding: .utf8) } ?? "(no body)"
            addLog("🔗 Token refresh response: status=\(statusCode) body=\(responseBody.prefix(500))")
            guard (200...299).contains(statusCode) else {
                addLog("Invalid Response received from the server (status=\(statusCode))")
                // A transport the server does not know rejects the whole body, so the APNS
                // registration dies with it. Retry once without the voip entry — better to
                // lose voip than to end up with no client token and no WebSocket.
                if statusCode == 400, sentVoip {
                    addLog("[VoIP] Server rejected the request — retrying without the voip transport")
                    refreshPushedToken(in: object, apnsToken: apnsToken, applicationId: applicationId, includeVoip: false)
                }
                return
            }
            guard let responseData = data else {
                addLog("nil Data received from the server")
                return
            }
            do {
                if let jsonResponse = try JSONSerialization.jsonObject(with: responseData, options: .mutableContainers) as? [String: Any] {
                    guard let model=jsonResponse["model"] as? [String: Any] else{
                        self.addLog("Some wrong with model")
                        return
                    }
                    guard let serverToken = model["clientToken"] as? String else{
                        self.addLog("Some wrong with clientToken")
                        return
                    }

                    // `/v2/tokens` echoes back the token we sent whenever it exists. A different
                    // value is not a rotation the server is "suggesting" — it means our token is
                    // unknown to it, and the server just issued a replacement. Keeping ours would
                    // leave the client on a token that no longer exists: the WebSocket handshake
                    // rejects it (ClientTokenNotFound → no 101 → HTTPUpgradeError) and publishes
                    // to it fail silently with HTTP 200. Always adopt what the server returned.
                    let srvPrefix = String(serverToken.prefix(8))
                    let reqPrefix = tokenSentInRequest.isEmpty ? "(empty)" : String(tokenSentInRequest.prefix(8))
                    if tokenSentInRequest.isEmpty {
                        addLog("🔍 [tokenDiag] response 200: empty request token → PERSIST serverToken prefix=\(srvPrefix)… len=\(serverToken.count)")
                    } else if serverToken != tokenSentInRequest {
                        addLog("🔍 [tokenDiag] response 200: serverToken prefix=\(srvPrefix)… != request prefix=\(reqPrefix)… → request token is unknown to the server, ADOPTING serverToken")
                        addLog("Pushed: clientToken replaced by server (previous token no longer exists): \(reqPrefix)… → \(srvPrefix)…")
                    } else {
                        addLog("🔍 [tokenDiag] response 200: serverToken matches request prefix=\(srvPrefix)… → PERSIST same token")
                    }
                    let tokenToPersist = serverToken
                    addLog("🔍 [tokenDiag] persisted clientToken prefix=\(String(tokenToPersist.prefix(8)))… env=\(currentEnvironment.rawValue)")

                    let saveRes=saveSecToken(tokenToPersist)
                    
                    if(pushedToken == nil && UserDefaults.standard.bool(forKey: "pushedMessaging.askPermissions")){
                        PushedMessaging.requestNotificationPermissions()
                    }
                    if( saveRes) {
                        pushedToken=tokenToPersist
                        PushedMessaging.onClientTokenReceived?(tokenToPersist)
                    }
                    UserDefaults.standard.set(sdkVersion, forKey: "pushedMessaging.sdkVersion")
                    UserDefaults.standard.set(operatingSystem, forKey: "pushedMessaging.operatingSystem")
                    UserDefaults.standard.set(false, forKey: "pushedMessaging.alertsNeedUpdate")
                    
                    // Also save to App Group
                    if let sharedDefaults = UserDefaults(suiteName: kPushedAppGroupIdentifier) {
                        sharedDefaults.set(sdkVersion, forKey: "pushedMessaging.sdkVersion")
                        sharedDefaults.set(operatingSystem, forKey: "pushedMessaging.operatingSystem")
                        sharedDefaults.set(false, forKey: "pushedMessaging.alertsNeedUpdate")
                        // A Notification Service Extension needs both to confirm delivery,
                        // and it can reach neither on its own: the Keychain item belongs to
                        // the app's access group and holds the token encrypted, and the
                        // environment is only known to the app.
                        sharedDefaults.set(tokenToPersist, forKey: "pushedMessaging.clientToken")
                        sharedDefaults.set(endpoints.pubHost, forKey: "pushedMessaging.pubHost")
                        sharedDefaults.synchronize()
                        addLog("Token refresh data saved to App Group: \(kPushedAppGroupIdentifier)")
                    }
                    
                    // Auto-start WebSocket connection if enabled
                    if UserDefaults.standard.bool(forKey: "pushedMessaging.webSocketEnabled") {
                        DispatchQueue.main.async {
                            if #available(iOS 13.0, *) {
                                pushedService?.startConnection(with: tokenToPersist)
                            } else {
                                addLog("WebSocket requires iOS 13.0 or later")
                            }
                        }
                    }
                    
                    if(object == nil) {
                        return
                    }
                    let methodSelector = #selector(isPushedInited(didRecievePushedClientToken:))
                    guard let method = class_getInstanceMethod(type(of: object!), methodSelector) else {
                        addLog("No original implementation for isPushedInited method. Skipping...")
                        return
                    }
                    let implementationPointer = NSValue(pointer: UnsafePointer(method_getImplementation(method)))
                    let originalImplementation = unsafeBitCast(implementationPointer.pointerValue, to: IsPushedInited.self)
                    originalImplementation(object!, methodSelector, tokenToPersist)
                } else {
                    addLog("data maybe corrupted or in wrong format")
                    throw URLError(.badServerResponse)
                }
            } catch let error {
                addLog(error.localizedDescription)
            }
        }
        // perform the task
        task.resume()
        
    }
    
    public static func confirmMessage(messageId: String, application: UIApplication, in object: AnyObject, userInfo: [AnyHashable : Any], fetchCompletionHandler completionHandler: @escaping (UIBackgroundFetchResult) -> Void){
      
        let clientToken = clientToken ?? getSecToken() ?? ""
        addLog("🔍 DEBUG: confirmMessage using clientToken: \(clientToken.prefix(8))… (length: \(clientToken.count))")
        let loginString = String(format: "%@:%@", clientToken, messageId).data(using: String.Encoding.utf8)!.base64EncodedString()
        let url = URL(string: "https://\(endpoints.pubHost)/v2/confirm?transportKind=Apns")!
        let session = URLSession.shared
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.addValue("application/json", forHTTPHeaderField: "Content-Type")
        request.addValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("Basic \(loginString)", forHTTPHeaderField: "Authorization")
        let task = session.dataTask(with: request) { data, response, error in
            if let error = error {
                addLog("Post Request Error: \(error.localizedDescription)")
                PushedMessaging.redirectMessage(application, in: object, userInfo: userInfo, fetchCompletionHandler: completionHandler)
                return
            }
            guard let httpResponse = response as? HTTPURLResponse,
                  (200...299).contains(httpResponse.statusCode)
            else {
                addLog("\((response as? HTTPURLResponse)?.statusCode ?? 0): Invalid Response received from the server")
                PushedMessaging.redirectMessage(application, in: object, userInfo: userInfo, fetchCompletionHandler: completionHandler)
                return
            }
            addLog("Message confirm done")
            PushedMessaging.redirectMessage(application, in: object, userInfo: userInfo, fetchCompletionHandler: completionHandler)
        }
        // perform the task
        task.resume()
        
    }
    public static func confirmMessage(_ clickResponse: UNNotificationResponse){
      
        let userInfo=clickResponse.notification.request.content.userInfo
        guard let messageId=userInfo["messageId"] as? String else{
            return
        }
        if let pushedNotification=userInfo["pushedNotification"] as? [AnyHashable: Any] {
            if let stringUrl = pushedNotification["Url"] as? String {
                if let url = URL(string: stringUrl){
                    UIApplication.shared.open(url, options: [:], completionHandler: nil)
                }
            }
        }

        confirmMessageAction(messageId, action: "Click")
        let clientToken = clientToken ?? getSecToken() ?? ""
        addLog("🔍 DEBUG: confirmMessageAction using clientToken: \(clientToken.prefix(8))… (length: \(clientToken.count))")
        let loginString = String(format: "%@:%@", clientToken, messageId).data(using: String.Encoding.utf8)!.base64EncodedString()
        let url = URL(string: "https://\(endpoints.pubHost)/v2/confirm?transportKind=Apns")!
        let session = URLSession.shared
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.addValue("application/json", forHTTPHeaderField: "Content-Type")
        request.addValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("Basic \(loginString)", forHTTPHeaderField: "Authorization")
        let task = session.dataTask(with: request) { data, response, error in
            if let error = error {
                addLog("Post Request Error: \(error.localizedDescription)")
                return
            }
            guard let httpResponse = response as? HTTPURLResponse,
                  (200...299).contains(httpResponse.statusCode)
            else {
                addLog("\((response as? HTTPURLResponse)?.statusCode ?? 0): Invalid Response received from the server")
                return
            }
            addLog("Message confirm done")
        }
        // perform the task
        task.resume()
        
    }
     public static func confirmMessageAction(_ messageId : String, action : String){
        let clientToken = clientToken ?? getSecToken() ?? ""
        addLog("🔍 DEBUG: confirmMessageAction using clientToken: \(clientToken.prefix(8))… (length: \(clientToken.count))")
        let loginString = String(format: "%@:%@", clientToken, messageId).data(using: String.Encoding.utf8)!.base64EncodedString()
        let url = URL(string: "https://\(endpoints.apiHost)/v2/mobile-push/confirm-client-interaction?clientInteraction=\(action)")!
        let session = URLSession.shared
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.addValue("application/json", forHTTPHeaderField: "Content-Type")
        request.addValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("Basic \(loginString)", forHTTPHeaderField: "Authorization")
        let task = session.dataTask(with: request) { data, response, error in
            if let error = error {
                self.addLog("Post Request Error: \(error.localizedDescription)")
                return
            }
            guard let httpResponse = response as? HTTPURLResponse,
                  (200...299).contains(httpResponse.statusCode)
            else {
                self.addLog("\((response as? HTTPURLResponse)?.statusCode ?? 0): Invalid Response received from the server")
                return
            }
            self.addLog("Message confirm action: \(action) done")
        }
        // perform the task
        task.resume()

    }

    public static func confirmWSDelivery(messageId: String, mfTraceId: String) {
        let clientToken = clientToken ?? getSecToken() ?? ""
        addLog("🔍 DEBUG: confirmWSDelivery using clientToken: \(clientToken.prefix(8))…")
        let loginString = String(format: "%@:%@", clientToken, messageId).data(using: String.Encoding.utf8)!.base64EncodedString()
        // "Pushed" is the WebSocket transport in the server's TransportKind — there is no
        // "Websocket" value, and sending one made every WS delivery confirm fail with 400.
        guard let url = URL(string: "https://\(endpoints.pubHost)/v2/confirm?transportKind=Pushed") else {
            return
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.addValue("application/json", forHTTPHeaderField: "Content-Type")
        request.addValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("Basic \(loginString)", forHTTPHeaderField: "Authorization")
        for (key, value) in TraceContext.traceParentHeaders(incomingTraceId: mfTraceId.isEmpty ? nil : mfTraceId) {
            request.setValue(value, forHTTPHeaderField: key)
        }
        let task = URLSession.shared.dataTask(with: request) { data, response, error in
            if let error = error {
                addLog("confirmWSDelivery error: \(error.localizedDescription)")
                return
            }
            guard let httpResponse = response as? HTTPURLResponse,
                  (200...299).contains(httpResponse.statusCode) else {
                let body = data.flatMap { String(data: $0, encoding: .utf8) } ?? "(no body)"
                let sentHeaders = request.allHTTPHeaderFields ?? [:]
                addLog("confirmWSDelivery invalid response: \((response as? HTTPURLResponse)?.statusCode ?? 0) url=\(url.absoluteString) body=\(body.prefix(500)) headers=\(sentHeaders)")
                return
            }
            addLog("confirmWSDelivery success")
        }
        task.resume()
    }

    /// Called from a Notification Service Extension. The banner is already on screen at
    /// this point, so the message is recorded as processed — with the app killed this is
    /// the only record there is, and without it the socket replays the message on the next
    /// launch and the host draws it again.
    public static func confirmDelivery(messageId: String, mfTraceId: String = "") {
        markMessageProcessed(messageId)
        let clientToken = clientToken ?? getSecToken() ?? ""
        addLog("🔍 DEBUG: confirmDelivery using clientToken: \(clientToken.prefix(8))… (length: \(clientToken.count))")
        let loginString = String(format: "%@:%@", clientToken, messageId).data(using: String.Encoding.utf8)!.base64EncodedString()
        guard let url = URL(string: "https://\(endpoints.pubHost)/v2/confirm?transportKind=Apns") else {
            addLog("Invalid URL for confirmDelivery")
            return
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.addValue("application/json", forHTTPHeaderField: "Content-Type")
        request.addValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("Basic \(loginString)", forHTTPHeaderField: "Authorization")
        for (key, value) in TraceContext.traceParentHeaders(incomingTraceId: mfTraceId.isEmpty ? nil : mfTraceId) {
            request.setValue(value, forHTTPHeaderField: key)
        }
        let task = URLSession.shared.dataTask(with: request) { data, response, error in
            if let error = error {
                addLog("confirmDelivery error: \(error.localizedDescription)")
                return
            }
            guard let httpResponse = response as? HTTPURLResponse,
                  (200...299).contains(httpResponse.statusCode) else {
                let body = data.flatMap { String(data: $0, encoding: .utf8) } ?? "(no body)"
                let sentHeaders = request.allHTTPHeaderFields ?? [:]
                addLog("confirmDelivery invalid response: \((response as? HTTPURLResponse)?.statusCode ?? 0) url=\(url.absoluteString) body=\(body.prefix(500)) headers=\(sentHeaders)")
                return
            }
            addLog("confirmDelivery success")
        }
        task.resume()
    }

    ///Initialize library
    /// - Parameters:
    ///   - appDel: Application delegate (usually `self` inside `application(_:didFinishLaunchingWithOptions:)`)
    ///   - askPermissions: Whether to automatically request notification permissions (only if APNS is enabled)
    ///   - loggerEnabled: Enables verbose internal logging (stored in UserDefaults)
    ///   - useAPNS: Enable integration with APNS push-notifications. Pass `false` if your app already handles APNS independently and you want to use **WebSocket-only mode**. 
    ///             When `false`, the library will:
    ///             - NOT intercept APNS delegate methods
    ///             - Call `unregisterForRemoteNotifications()` to stop receiving APNS
    ///             - Allow your app to handle APNS completely independently
    ///   - enableWebSocket: Immediately enable WebSocket support (equivalent to calling `enableWebSocket()` after setup). Defaults to `false` to preserve previous behaviour.
    ///   - sdkVersion: Custom SDK version string. If not provided, defaults to "iOS Native 1.1.3"
    public static func setup(_ appDel: UIApplicationDelegate,
                             askPermissions: Bool = true,
                             loggerEnabled: Bool = false,
                             useAPNS: Bool = true,
                             enableWebSocket: Bool = false,
                             environment: PushedEnvironment = .prod,
                             sdkVersion: String? = nil,
                             useVoip: Bool = false,
                             voipCallerName: String = "Pushed") {
        addLog("Start setup")
        installAppStateObservers()
        currentEnvironment = environment
        
        // Set SDK version - use provided or default
        if let customSdkVersion = sdkVersion, !customSdkVersion.isEmpty {
            self.sdkVersion = customSdkVersion
            addLog("Using custom SDK version: \(customSdkVersion)")
        } else {
            self.sdkVersion = defaultSdkVersion
            addLog("Using default SDK version: \(defaultSdkVersion)")
        }
        
        UserDefaults.standard.setValue(loggerEnabled, forKey: "pushedMessaging.loggerEnabled")
        UserDefaults.standard.setValue(askPermissions, forKey: "pushedMessaging.askPermissions")
        // Enable system Background Fetch at minimum interval (app must have UIBackgroundModes: fetch)
        DispatchQueue.main.async {
            UIApplication.shared.setMinimumBackgroundFetchInterval(UIApplication.backgroundFetchIntervalMinimum)
        }
        
        // Save to App Group
        if let sharedDefaults = UserDefaults(suiteName: kPushedAppGroupIdentifier) {
            addLog("App Group '\(kPushedAppGroupIdentifier)' is configured")
            sharedDefaults.set(loggerEnabled, forKey: "pushedMessaging.loggerEnabled")
            sharedDefaults.set(askPermissions, forKey: "pushedMessaging.askPermissions")
            sharedDefaults.set(environment.rawValue, forKey: "pushedMessaging.environment")
            sharedDefaults.set(useAPNS, forKey: "pushedMessaging.apnsEnabled")
            sharedDefaults.set(enableWebSocket, forKey: "pushedMessaging.webSocketEnabled")
            sharedDefaults.synchronize()
        }
        
        // Initialize services
        apnsService = APNSService(logger: addLog)
        
        if #available(iOS 13.0, *) {
            pushedService = PushedService(logger: addLog)
            
            // Setup PushedService callbacks
            pushedService?.getClientToken = {
                return clientToken ?? getSecToken()
            }
            
            pushedService?.onStatusChange = { status in
                onWebSocketStatusChange?(status)
            }
            
            pushedService?.onMessageReceived = { message in
                return onWebSocketMessageReceived?(message) ?? false
            }
        }
        
        // Setup APNS callbacks
        apnsService?.onTokenReceived = { token in
            let appId = resolvedPluginApplicationIdForTokenRefresh(source: "APNS.onTokenReceived")
            addLog("🔍 DEBUG: [applicationId fix] APNS.onTokenReceived -> refreshPushedToken willUseApplicationId=\(appId != nil)")
            refreshPushedToken(in: appDel, apnsToken: token, applicationId: appId)
            flushPendingSlots()
        }
        
        apnsService?.onNotificationReceived = { application, userInfo, completionHandler in
            redirectMessage(application, in: appDel, userInfo: userInfo, fetchCompletionHandler: completionHandler)
        }
        
        apnsService?.getClientToken = {
            return clientToken ?? getSecToken()
        }
        
        apnsService?.markMessageAsProcessed = { messageId in
            markMessageProcessed(messageId)
        }
        
        apnsService?.confirmMessageAction = { messageId, action in
            confirmMessageAction(messageId, action: action)
        }
        
        apnsService?.isMessageProcessed = { messageId in
            return isMessageProcessed(messageId)
        }

        apnsService?.onMessageForHost = { userInfo in
            onApnsMessageReceived?(userInfo)
        }

        // Setup VoIP callbacks
        voipService = VoipService(logger: addLog)

        voipService?.onTokenReceived = { voipToken in
            let appId = resolvedPluginApplicationIdForTokenRefresh(source: "Voip.onTokenReceived")
            let currentApns = (apnsService?.isEnabled ?? false) ? apnsService?.lastApnsToken : nil
            refreshPushedToken(in: appDel, apnsToken: currentApns, applicationId: appId)
            onVoipTokenReceived?(voipToken)
        }

        voipService?.onIncomingCall = { call in
            onIncomingCall?(call)
        }

        voipService?.onCallAnswered = { call in
            onCallAnswered?(call)
        }

        voipService?.onCallDeclined = { call in
            onCallDeclined?(call)
        }

        voipService?.onMessageDelivered = { messageId in
            markMessageProcessed(messageId)
            confirmVoipMessage(messageId)
        }

        // Same endpoint a regular push uses — confirm-client-interaction has no transport param
        voipService?.onInteraction = { messageId, action in
            confirmMessageAction(messageId, action: action)
        }

        if #available(iOS 13.0, *) {
            if !didRegisterBackgroundTaskHandlers {
                addLog("BGTask handlers not registered yet — call PushedMessaging.registerBackgroundTaskHandlersAtLaunch() from AppDelegate before didFinishLaunching returns")
            }
        }
        
        pushedToken = nil

        if useAPNS {
            // Enable APNS and setup proxy
            apnsService?.enable()
            if hostOwnsAppDelegate || appDelegateProxy == nil {
                appDelegateProxy = AppDelegateProxy(apnsService: apnsService!, logger: addLog)
                appDelegateProxy?.setupProxy(for: appDel)
            } else {
                addLog("AppDelegate proxy already installed — not swizzling again")
            }
            addLog("APNS registration enabled - registering for remote notifications")
        } else {
            // Disable APNS
            apnsService?.disable()
            addLog("APNS integration disabled - skipping delegate proxy & APNS registration")
            // WebSocket-only mode – запрашиваем токен сразу
            let appIdWs = resolvedPluginApplicationIdForTokenRefresh(source: "WebSocketOnly.bootstrap")
            addLog("🔍 DEBUG: [applicationId fix] WebSocketOnly.bootstrap -> refreshPushedToken willUseApplicationId=\(appIdWs != nil)")
            refreshPushedToken(in: appDel, apnsToken: nil, applicationId: appIdWs)
        }
        
        if useVoip {
            voipService?.enable(callerName: voipCallerName)
        }

        // Install UNUserNotificationCenter delegate proxy for deduplication
        installNotificationCenterProxy()

        // Enable or disable WebSocket based on caller preference
        if enableWebSocket {
            Self.enableWebSocket()
        } else {
            // Explicitly disable WebSocket if not requested
            UserDefaults.standard.set(false, forKey: "pushedMessaging.webSocketEnabled")
            addLog("WebSocket disabled by setup parameter")
            
            // Stop WebSocket if it's currently running
            if #available(iOS 13.0, *) {
                pushedService?.disable()
            }
        }
    }

    /// Registers `BGAppRefreshTask` with `BGTaskScheduler`. Call once from `application(_:didFinishLaunchingWithOptions:)`
    /// **before that method returns**. Flutter defers `setup()` until after launch, so the host app must call this early
    /// (the Flutter plugin exposes `FlutterPushedMessagingPlugin.registerBackgroundTasksAtLaunch()`).
    @available(iOS 13.0, *)
    public static func registerBackgroundTaskHandlersAtLaunch() {
        guard !didRegisterBackgroundTaskHandlers else { return }
        didRegisterBackgroundTaskHandlers = true

        BGTaskScheduler.shared.register(forTaskWithIdentifier: bgProcessingIdentifier, using: nil) { task in
            guard let processingTask = task as? BGProcessingTask else { return }

            addLog("BGProcessingTask execution started")

            processingTask.expirationHandler = {
                addLog("BGProcessingTask expiration handler invoked - stopping WebSocket connection")
                pushedService?.stopConnection()
            }

            guard UserDefaults.standard.bool(forKey: "pushedMessaging.webSocketEnabled") else {
                addLog("BGProcessingTask skipped — WebSocket disabled")
                processingTask.setTaskCompleted(success: true)
                return
            }

            if let token = getSecToken() ?? pushedToken {
                pushedService?.startConnection(with: token)
            }

            if bgTasksEnabled {
                scheduleBGProcessing()
            }
            processingTask.setTaskCompleted(success: true)
            addLog("BGProcessingTask execution completed")
        }

        BGTaskScheduler.shared.register(forTaskWithIdentifier: bgRefreshIdentifier, using: nil) { task in
            guard let refreshTask = task as? BGAppRefreshTask else { return }

            addLog("BGAppRefreshTask execution started")

            refreshTask.expirationHandler = {
                addLog("BGAppRefreshTask expiration handler invoked - stopping WebSocket connection")
                pushedService?.stopConnection()
            }

            guard UserDefaults.standard.bool(forKey: "pushedMessaging.webSocketEnabled") else {
                addLog("BGAppRefreshTask skipped — WebSocket disabled")
                refreshTask.setTaskCompleted(success: true)
                return
            }

            if let token = getSecToken() ?? pushedToken {
                pushedService?.startConnection(with: token)
            }

            if bgTasksEnabled {
                scheduleBGAppRefresh()
            }
            refreshTask.setTaskCompleted(success: true)
            addLog("BGAppRefreshTask execution completed")
        }
    }

    /// Start WebSocket connection for real-time push messages
    @available(iOS 13.0, *)
    public static func startWebSocketConnection() {
        guard let token = clientToken ?? getSecToken() else {
            addLog("Cannot start WebSocket: No client token available")
            return
        }
        
        pushedService?.startConnection(with: token)
    }
    
    /// Stop WebSocket connection
    @available(iOS 13.0, *)
    public static func stopWebSocketConnection() {
        pushedService?.stopConnection()
    }
    
    /// Restart WebSocket connection
    @available(iOS 13.0, *)
    public static func restartWebSocketConnection() {
        pushedService?.restartConnection()
    }
    
    /// Enable WebSocket connection (will auto-start when token is available)
    public static func enableWebSocket() {
        if #available(iOS 13.0, *) {
            pushedService?.enable()
        } else {
            addLog("WebSocket requires iOS 13.0 or later")
        }
    }
    
    /// Disable WebSocket connection
    public static func disableWebSocket() {
        if #available(iOS 13.0, *) {
            pushedService?.disable()
        }
    }
    
    /// Enable APNS push notifications
    public static func enableAPNS() {
        apnsService?.enable()
    }
    
    /// Disable APNS push notifications
    public static func disableAPNS() {
        apnsService?.disable()
    }
    
    /// Refresh APNS token - invalidate current token and request a new one from Apple
    /// This will unregister from APNS, clear the stored token, and re-register
    /// Note: iOS may return the same token if the device state hasn't changed
    /// The new token will automatically be sent to Pushed servers when received
    public static func refreshAPNSToken() {
        apnsService?.refreshAPNSToken()
    }
    
    /// Manually check WebSocket connection health
    @available(iOS 13.0, *)
    public static func checkWebSocketHealth() {
        pushedService?.checkConnectionHealth()
    }
    
    /// Get detailed WebSocket diagnostics
    @available(iOS 13.0, *)
    public static func getWebSocketDiagnostics() -> String {
        return pushedService?.getDiagnostics() ?? "WebSocket service not available"
    }
    
    /// Clean up resources and observers
    public static func cleanup() {
        addLog("Cleaning up PushedMessaging resources")
        
        // Stop services
        if #available(iOS 13.0, *) {
            pushedService?.stopConnection()
        }
    }
    
    public static func requestNotificationPermissions(){
        apnsService?.requestNotificationPermissions()
    }

    /// Confirms delivery of a voip push. Same endpoint as APNS, different transportKind.
    private static func confirmVoipMessage(_ messageId: String) {
        let token = clientToken ?? getSecToken() ?? ""
        guard !token.isEmpty else {
            addLog("[VoIP] Confirm skipped: no client token")
            return
        }
        guard let loginData = String(format: "%@:%@", token, messageId).data(using: .utf8),
              let url = URL(string: "https://\(endpoints.pubHost)/v2/confirm?transportKind=\(voipConfirmTransportKind)") else {
            addLog("[VoIP] Confirm skipped: cannot build request")
            return
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.addValue("application/json", forHTTPHeaderField: "Content-Type")
        request.addValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("Basic \(loginData.base64EncodedString())", forHTTPHeaderField: "Authorization")

        URLSession.shared.dataTask(with: request) { _, response, error in
            if let error = error {
                addLog("[VoIP] Confirm error: \(error.localizedDescription)")
                return
            }
            let statusCode = (response as? HTTPURLResponse)?.statusCode ?? 0
            if (200...299).contains(statusCode) {
                addLog("[VoIP] Confirm done: \(messageId)")
            } else {
                addLog("[VoIP] Confirm rejected: status=\(statusCode) transportKind=\(voipConfirmTransportKind)")
            }
        }.resume()
    }


    private static func redirectMessage(_ application: UIApplication, in object: AnyObject, userInfo: [AnyHashable : Any], fetchCompletionHandler completionHandler: @escaping (UIBackgroundFetchResult) -> Void){
        let methodSelector = #selector(UIApplicationDelegate.application(_:didReceiveRemoteNotification:fetchCompletionHandler:))
        let implementation: IMP?
        if hostOwnsAppDelegate {
            implementation = class_getInstanceMethod(type(of: object), methodSelector).map(method_getImplementation)
        } else {
            implementation = AppDelegateOriginals.implementation(for: methodSelector)
        }
        guard let implementation = implementation else {
            addLog("No original implementation didReceiveRemoteNotification method. Skipping...")
            completionHandler(.noData)
            return
        }
        let originalImplementation = unsafeBitCast(implementation, to: ApplicationRemoteNotification.self)
        originalImplementation(object, methodSelector, application, userInfo,completionHandler)
    }
 
  
    @objc
    private func isPushedInited(didRecievePushedClientToken pushedToken: String) {
        PushedMessaging.addLog("Pushed token")
    }
    
    // MARK: - Proxy methods for AppDelegate
    
    @objc
    dynamic func proxyApplication(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
        PushedMessaging.addLog("Proxy: APNS token received")
        // Handle token through APNS service
        PushedMessaging.apnsService?.handleDeviceToken(deviceToken)
        
        // Call original implementation if exists
        let methodSelector = #selector(UIApplicationDelegate.application(_:didRegisterForRemoteNotificationsWithDeviceToken:))
        let implementation: IMP?
        if PushedMessaging.hostOwnsAppDelegate {
            implementation = class_getInstanceMethod(type(of: self), methodSelector).map(method_getImplementation)
        } else {
            implementation = AppDelegateOriginals.implementation(for: methodSelector)
        }
        guard let implementation = implementation else {
            PushedMessaging.addLog("No original implementation for didRegisterForRemoteNotificationsWithDeviceToken method. Skipping...")
            return
        }
        let originalImplementation = unsafeBitCast(implementation, to: ApplicationApnsToken.self)
        originalImplementation(self, methodSelector, application, deviceToken)
    }
    
    @objc
    dynamic func proxyApplication(_ application: UIApplication, didReceiveRemoteNotification userInfo: [AnyHashable : Any], fetchCompletionHandler completionHandler: @escaping (UIBackgroundFetchResult) -> Void) {
        PushedMessaging.addLog("Proxy: Remote notification received")
        // Handle notification through APNS service
        PushedMessaging.apnsService?.handleRemoteNotification(application, userInfo: userInfo, fetchCompletionHandler: completionHandler)
    }

    // Intercept Background Fetch and opportunistically (re)connect WebSocket
    @objc
    dynamic func proxyApplication(_ application: UIApplication, performFetchWithCompletionHandler completionHandler: @escaping (UIBackgroundFetchResult) -> Void) {
        PushedMessaging.addLog("Proxy: performFetchWithCompletionHandler invoked")
        // Keep work minimal; attempt to ensure WebSocket is connected if enabled
        if #available(iOS 13.0, *) {
            if UserDefaults.standard.bool(forKey: "pushedMessaging.webSocketEnabled"), let token = PushedMessaging.getSecToken() ?? PushedMessaging.clientToken {
                PushedMessaging.pushedService?.startConnection(with: token)
            }
        }
        // Finish quickly; system penalizes long or failing fetches
        completionHandler(.noData)
    }
    
    private static func installNotificationCenterProxy() {
        let center = UNUserNotificationCenter.current()
        if notificationCenterProxy == nil {
            notificationCenterProxy = NotificationCenterProxy(original: center.delegate)
            center.delegate = notificationCenterProxy
            addLog("NotificationCenter proxy installed for deduplication")
        }
    }
    
    /// Schedule BGProcessingTask that keeps/restarts WebSocket in background
    @available(iOS 13.0, *)
    private static func scheduleBGProcessing() {
        guard bgTasksEnabled else { return }
        // Submitting a permitted identifier with no launch handler raises an ObjC
        // exception, which `catch` below cannot see — it kills the host app. Hosts that
        // never call registerBackgroundTaskHandlersAtLaunch must simply get no BG tasks.
        guard didRegisterBackgroundTaskHandlers else {
            addLog("BGTask not scheduled: no launch handler registered. Call PushedMessaging.registerBackgroundTaskHandlersAtLaunch() from application(_:didFinishLaunchingWithOptions:) before it returns.")
            return
        }
        let request = BGProcessingTaskRequest(identifier: bgProcessingIdentifier)
        // Require network to allow WebSocket connection
        request.requiresNetworkConnectivity = true
        // Avoid requiring external power; keep flexible
        request.requiresExternalPower = false
        do {
            try BGTaskScheduler.shared.submit(request)
            addLog("BGTask scheduled: \(bgProcessingIdentifier)")
        } catch {
            addLog("BGTask schedule failed: \(error.localizedDescription)")
        }
    }

    /// Schedule BGAppRefreshTask to occasionally wake the app for lightweight refresh/reconnect
    @available(iOS 13.0, *)
    private static func scheduleBGAppRefresh() {
        guard bgTasksEnabled else { return }
        // Submitting a permitted identifier with no launch handler raises an ObjC
        // exception, which `catch` below cannot see — it kills the host app. Hosts that
        // never call registerBackgroundTaskHandlersAtLaunch must simply get no BG tasks.
        guard didRegisterBackgroundTaskHandlers else {
            addLog("BGTask not scheduled: no launch handler registered. Call PushedMessaging.registerBackgroundTaskHandlersAtLaunch() from application(_:didFinishLaunchingWithOptions:) before it returns.")
            return
        }
        let request = BGAppRefreshTaskRequest(identifier: bgRefreshIdentifier)
        // Ask iOS to run no earlier than 15 minutes from now (minimum interval is system controlled)
        request.earliestBeginDate = Date(timeIntervalSinceNow: 15 * 60)
        do {
            try BGTaskScheduler.shared.submit(request)
            addLog("BGAppRefreshTask scheduled: \(bgRefreshIdentifier)")
        } catch {
            addLog("BGAppRefreshTask schedule failed: \(error.localizedDescription)")
        }
    }

    /// Public toggles for background WebSocket processing
    public static func enableBackgroundWebSocketTasks() {
        bgTasksEnabled = true
        if #available(iOS 13.0, *) {
            scheduleBGProcessing()
            scheduleBGAppRefresh()
            // Log pending tasks after scheduling
            logPendingBackgroundTasks()
        }
    }

    public static func disableBackgroundWebSocketTasks() {
        bgTasksEnabled = false
        if #available(iOS 13.0, *) {
            BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: bgProcessingIdentifier)
            BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: bgRefreshIdentifier)
            addLog("BGTask cancelled: \(bgProcessingIdentifier)")
            addLog("BGAppRefreshTask cancelled: \(bgRefreshIdentifier)")
            logPendingBackgroundTasks()
        }
    }
    
    /// Log all pending background tasks for debugging
    @available(iOS 13.0, *)
    private static func logPendingBackgroundTasks() {
        BGTaskScheduler.shared.getPendingTaskRequests { requests in
            DispatchQueue.main.async {
                addLog("=== Pending Background Tasks ===")
                if requests.isEmpty {
                    addLog("No pending background tasks")
                } else {
                    for (index, request) in requests.enumerated() {
                        let taskType = request is BGProcessingTaskRequest ? "BGProcessingTask" : "BGAppRefreshTask"
                        addLog("Task \(index + 1): \(request.identifier) (\(taskType))")
                        addLog("  - Earliest begin date: \(request.earliestBeginDate?.description ?? "nil")")
                        if let processingRequest = request as? BGProcessingTaskRequest {
                            addLog("  - Requires network: \(processingRequest.requiresNetworkConnectivity)")
                            addLog("  - Requires power: \(processingRequest.requiresExternalPower)")
                        }
                    }
                }
                addLog("=== End Pending Tasks ===")
            }
        }
    }
    
    /// Public method to manually log pending tasks
    @available(iOS 13.0, *)
    public static func logBackgroundTasksStatus() {
        logPendingBackgroundTasks()
    }
}



