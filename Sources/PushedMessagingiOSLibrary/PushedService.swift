import Foundation
import UIKit
import BackgroundTasks
import Starscream
import UserNotifications

// Bridge nested enum for use in this file while keeping it inside its class
public typealias PushedServiceStatus = PushedMessaging.PushedServiceStatus

/// Service responsible for managing WebSocket connections and real-time messaging
@available(iOS 13.0, *)
public class PushedService {
    
    // MARK: - Properties
    
    private var webSocketClient: WebSocketClient?
    private let addLog: (String) -> Void
    
    private var backgroundObserver: NSObjectProtocol?
    private var foregroundObserver: NSObjectProtocol?
    private var activeObserver: NSObjectProtocol?
    private var resignActiveObserver: NSObjectProtocol?
    
    private var extraBgTask: UIBackgroundTaskIdentifier = .invalid
    
    // MARK: - Callbacks
    
    public var onStatusChange: ((PushedServiceStatus) -> Void)?
    
    /// WebSocket message received callback - return true if message was handled
    public var onMessageReceived: ((String) -> Bool)?
    
    var getClientToken: (() -> String?)?
    
    // MARK: - Computed Properties
    
    public var status: PushedServiceStatus {
        return webSocketClient?.status ?? .disconnected
    }
    
    public var isEnabled: Bool {
        return UserDefaults.standard.bool(forKey: "pushedMessaging.webSocketEnabled")
    }
    
    // MARK: - Initialization
    
    init(logger: @escaping (String) -> Void) {
        self.addLog = logger
        setupApplicationStateObservers()
    }
    
    deinit {
        cleanup()
    }
    
    // MARK: - Public Methods
    
    /// Enable WebSocket connection (will auto-start when token is available)
    public func enable() {
        addLog("WebSocket enabled")
        UserDefaults.standard.set(true, forKey: "pushedMessaging.webSocketEnabled")
        if let token = getClientToken?() {
            startConnection(with: token)
        }
    }
    
    public func disable() {
        addLog("WebSocket disabled")
        UserDefaults.standard.set(false, forKey: "pushedMessaging.webSocketEnabled")
        stopConnection()
    }
    
    public func startConnection(with token: String) {
        guard isEnabled else {
            addLog("Cannot start WebSocket: Service is disabled")
            return
        }
        
        // Tearing a live socket down and rebuilding it costs the whole handshake, and a
        // repeated init used to do exactly that several times in a row — the connection
        // never lived long enough to carry a message.
        if let existing = webSocketClient {
            if existing.token == token, existing.status == .connected || existing.status == .connecting {
                addLog("WebSocket already \(existing.status.rawValue.lowercased()) with the same token — keeping it")
                return
            }
            addLog("WebSocket client already exists, stopping previous connection")
            stopConnection()
        }
        
        addLog("Starting WebSocket connection")
        webSocketClient = WebSocketClient(token: token, logger: addLog)
        
        webSocketClient?.onStatusChange = { [weak self] status in
            self?.addLog("WebSocket status changed to: \(status.rawValue)")
            self?.onStatusChange?(status)
        }
        
        webSocketClient?.onMessageReceived = { [weak self] message in
            self?.addLog("WebSocket message received via handler")
            return self?.onMessageReceived?(message) ?? false
        }
        
        webSocketClient?.connect()
    }
    
    public func stopConnection() {
        addLog("Stopping WebSocket connection")
        webSocketClient?.disconnect()
        webSocketClient = nil
    }
    
    public func restartConnection() {
        addLog("Restarting WebSocket connection")
        if let token = getClientToken?() {
            stopConnection()
            startConnection(with: token)
        }
    }
    
    public func checkConnectionHealth() {
        addLog("Checking WebSocket connection health")
        webSocketClient?.checkConnectionState()
    }
    
    public func getDiagnostics() -> String {
        var diagnostics = "=== WebSocket Diagnostics ===\n"
        diagnostics += "Timestamp: \(Date())\n"
        diagnostics += "WebSocket Enabled: \(isEnabled)\n"
        diagnostics += "Client Token Available: \(getClientToken?() != nil)\n"
        diagnostics += "Status: \(status.rawValue)\n"
        
        if webSocketClient != nil {
            diagnostics += "Client Instance: Available\n"
        } else {
            diagnostics += "Client Instance: Nil\n"
        }
        
        diagnostics += "iOS Version: \(UIDevice.current.systemVersion)\n"
        diagnostics += "App State: \(UIApplication.shared.applicationState.rawValue)\n"
        
        return diagnostics
    }
    
    // MARK: - Application State Management
    
    private func setupApplicationStateObservers() {
        backgroundObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didEnterBackgroundNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.addLog("Application entered background - managing WebSocket connection")
            self?.handleAppDidEnterBackground()
        }
        
        foregroundObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.willEnterForegroundNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.addLog("Application will enter foreground - restoring WebSocket connection")
            self?.handleAppWillEnterForeground()
        }
        
        activeObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.addLog("Application became active - ensuring WebSocket connection")
            self?.handleAppDidBecomeActive()
        }
        
        resignActiveObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.willResignActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.addLog("Application will resign active - preparing WebSocket for background")
            self?.handleAppWillResignActive()
        }
    }
    
    private func handleAppDidEnterBackground() {
        if isEnabled {
            let isAPNSEnabled = PushedMessaging.isAPNSEnabled
            if !isAPNSEnabled {
                addLog("APNs disabled - keeping WebSocket alive as long as possible in background")
            } else {
                addLog("APNs enabled - keeping WebSocket alive during extra background time")
            }
        }
        
        // Schedule BG refresh only when WebSocket mode is enabled (APNs-only apps must not register unnecessary work)
        if isEnabled {
            PushedMessaging.enableBackgroundWebSocketTasks()
        }

        // Request ~30s extra execution so socket can stay alive a bit longer
        // This is especially important when APNs is disabled
        startShortBackgroundExecution()
    }
    
    private func handleAppWillEnterForeground() {
        if isEnabled && getClientToken?() != nil {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                if let client = self?.webSocketClient {
                    client.restoreFromBackground()
                    self?.addLog("WebSocket restored from background")
                } else {
                    if let token = self?.getClientToken?() {
                        self?.startConnection(with: token)
                        self?.addLog("WebSocket restarted after background")
                    }
                }
            }
        }
        
        // Foreground: optional – cancel scheduled background tasks
        PushedMessaging.disableBackgroundWebSocketTasks()

        // We're back to foreground — end the short background task if active
        endShortBackgroundExecution()
    }
    
    private func handleAppDidBecomeActive() {
        if isEnabled && getClientToken?() != nil {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                if self?.webSocketClient?.status != .connected {
                    self?.addLog("WebSocket not connected when app became active, restarting")
                    self?.restartConnection()
                }
            }
        }
    }
    
    private func handleAppWillResignActive() {
        // App is about to become inactive (could be going to background or being interrupted)
        addLog("Application will resign active")
    }
    
    // MARK: - Background Execution
    
    /// Request additional background time (≈30s) so WebSocket can keep
    /// receiving messages shortly after user backgrounds the app.
    private func startShortBackgroundExecution() {
        guard extraBgTask == .invalid else { return }
        
        extraBgTask = UIApplication.shared.beginBackgroundTask(withName: "PushedWS") { [weak self] in
            // Expiration handler — iOS is about to suspend us; clean up.
            let isAPNSEnabled = PushedMessaging.isAPNSEnabled
            if isAPNSEnabled {
                self?.addLog("Background task expired - stopping WebSocket (APNs will handle notifications)")
            } else {
                self?.addLog("Background task expired - forced to stop WebSocket (no APNs fallback available)")
            }
            self?.stopConnection()
            self?.endShortBackgroundExecution()
        }
        
        if extraBgTask != .invalid {
            addLog("Obtained ~30s of additional background time for WebSocket")
        } else {
            addLog("Failed to obtain extra background time (beginBackgroundTask returned invalid identifier)")
        }
    }
    
    private func endShortBackgroundExecution() {
        guard extraBgTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(extraBgTask)
        addLog("Ended short background execution")
        extraBgTask = .invalid
    }
    
    // MARK: - Cleanup
    
    private func cleanup() {
        addLog("Cleaning up PushedService resources")
        
        if let backgroundObserver = backgroundObserver {
            NotificationCenter.default.removeObserver(backgroundObserver)
        }
        if let foregroundObserver = foregroundObserver {
            NotificationCenter.default.removeObserver(foregroundObserver)
        }
        if let activeObserver = activeObserver {
            NotificationCenter.default.removeObserver(activeObserver)
        }
        if let resignActiveObserver = resignActiveObserver {
            NotificationCenter.default.removeObserver(resignActiveObserver)
        }
        
        stopConnection()
    }
}

// MARK: - WebSocket Client

@available(iOS 13.0, *)
private extension PushedService {
    
    class WebSocketClient: NSObject, WebSocketDelegate {
        
        private var socket: WebSocket?
        private(set) var token: String
        private var lastMessageId: String?
        private let addLog: (String) -> Void
        
        var status: PushedServiceStatus = .disconnected {
            didSet {
                if oldValue != status {
                    onStatusChange?(status)
                    addWSLog("Status changed to: \(status.rawValue)")
                }
            }
        }
        
        var onStatusChange: ((PushedServiceStatus) -> Void)?
        var onMessageReceived: ((String) -> Bool)?
        
        private func addWSLog(_ event: String) {
            let logMessage = "WebSocket (Starscream): \(event)"
            print("⭐️ \(logMessage)")
            if UserDefaults.standard.bool(forKey: "pushedMessaging.loggerEnabled") {
                let log = UserDefaults.standard.string(forKey: "pushedMessaging.pushedLog") ?? ""
                UserDefaults.standard.set(log + "\(Date()): \(logMessage)\n", forKey: "pushedMessaging.pushedLog")
            }
        }
        
        init(token: String, logger: @escaping (String) -> Void) {
            self.token = token
            self.addLog = logger
            self.lastMessageId = UserDefaults.standard.string(forKey: "pushedMessaging.lastMessageId")
            super.init()
            setupWebSocket()
        }
        
        deinit {
            addWSLog("Deinitializing")
            socket?.disconnect()
        }
        
        private func setupWebSocket() {
            guard let url = URL(string: "wss://\(PushedMessaging.endpoints.wsHost)/v3/open-websocket") else {
                addWSLog("Invalid WebSocket URL")
                return
            }
            
            var request = URLRequest(url: url)
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            for (key, value) in TraceContext.traceParentHeaders() {
                request.setValue(value, forHTTPHeaderField: key)
            }
            request.timeoutInterval = 10

            socket = WebSocket(request: request)
            socket?.delegate = self
            // Starscream handles ping/pong and keep-alive automatically.
        }
        
        // MARK: - Public Control Methods
        
        func connect() {
            addWSLog("Connecting...")
            status = .connecting
            socket?.connect()
        }
        
        func disconnect() {
            addWSLog("Disconnecting...")
            socket?.disconnect()
        }
        
        func prepareForBackground() {
            let isAPNSEnabled = PushedMessaging.isAPNSEnabled
            if isAPNSEnabled {
                addWSLog("Preparing for background - disconnecting (APNs will handle notifications).")
                socket?.disconnect()
            } else {
                addWSLog("Preparing for background - keeping connection alive (APNs disabled).")
                // Don't disconnect - keep WebSocket alive to receive notifications
            }
        }
        
        func restoreFromBackground() {
            addWSLog("Restoring from background - reconnecting.")
            socket?.connect()
        }
        
        func checkConnectionState() {
            addWSLog("Connection state check: isConnected = \(status == .connected)")
        }
        
        // MARK: - WebSocketDelegate
        
        func didReceive(event: WebSocketEvent, client: Starscream.WebSocketClient) {
            switch event {
            case .connected(let headers):
                status = .connected
                addWSLog("Connected with headers: \(headers)")
            case .disconnected(let reason, let code):
                status = .disconnected
                addWSLog("Disconnected. Reason: \(reason), Code: \(code)")
            case .text(let string):
                handleTextMessage(string)
            case .binary(let data):
                addWSLog("Received binary data: \(data.count) bytes")
                if let text = String(data: data, encoding: .utf8) {
                    handleTextMessage(text)
                }
            case .ping, .pong:
                // Starscream handles this automatically, but we can log if needed.
                break
            case .viabilityChanged(let isViable):
                addWSLog("Connection viability changed: \(isViable)")
                if !isViable {
                    status = .connecting // Or .disconnected
                }
            case .reconnectSuggested(let shouldReconnect):
                addWSLog("Reconnect suggested: \(shouldReconnect)")
                if shouldReconnect {
                    socket?.connect()
                }
            case .cancelled:
                status = .disconnected
                addWSLog("Cancelled")
            case .error(let error):
                status = .disconnected
                addWSLog("Error: \(error?.localizedDescription ?? "Unknown error")")
            case .peerClosed:
                status = .disconnected
                addWSLog("Connection closed by peer.")
            }
        }
        
        private func handleTextMessage(_ messageString: String) {
            addWSLog("Received message: \(messageString)")
            
            guard let data = messageString.data(using: .utf8),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                addWSLog("Message is not valid JSON.")
                return
            }
            
            guard let messageId = json["messageId"] as? String else {
                addWSLog("Message without messageId received.")
                return
            }
            
            // Already shown — over APNs, or by the extension while the app was killed and
            // the socket is replaying it now. The payload still goes to the host: it may
            // need to store the message or refresh its UI. Only the display is suppressed,
            // which the host learns from shouldHostDisplayNotification(messageId:).
            if PushedMessaging.isMessageProcessed(messageId) {
                addWSLog("Duplicate message already shown (APNs or extension) — delivering the payload to the host without display: \(messageId)")
                _ = onMessageReceived?(messageString)
                return
            }
            
            if messageId == lastMessageId {
                addWSLog("Duplicate message ignored: \(messageId)")
                return
            }
            
            let mfTraceId = json["mfTraceId"] as? String ?? ""
            let handled = onMessageReceived?(messageString) ?? false

            func acknowledgeWebSocketDelivery() {
                PushedMessaging.markMessageProcessed(messageId)
                confirmWebSocketMessage(messageId: messageId, mfTraceId: mfTraceId)
                lastMessageId = messageId
                UserDefaults.standard.set(messageId, forKey: "pushedMessaging.lastMessageId")
            }

            if handled {
                addWSLog("Message handled by custom handler.")
                if !PushedMessaging.shouldHostDisplayWebSocketNotification {
                    addWSLog("App is in background and APNs is enabled — the host must not draw its own notification for \(messageId), APNs will. Check PushedMessaging.shouldHostDisplayWebSocketNotification.")
                }
                acknowledgeWebSocketDelivery()
            } else {
                // ALWAYS confirm delivery via WebSocket immediately, just like Android does
                confirmWebSocketMessage(messageId: messageId, mfTraceId: mfTraceId)
                PushedMessaging.markMessageProcessed(messageId)
                lastMessageId = messageId
                UserDefaults.standard.set(messageId, forKey: "pushedMessaging.lastMessageId")
                
                // Suppress any local notifications if the app is not in background
                let isAPNSEnabled = PushedMessaging.isAPNSEnabled
                // Read through the SDK: this runs off the main thread, where
                // UIApplication.shared.applicationState must not be touched.
                if !PushedMessaging.isAppInBackground {
                    addWSLog("App is in foreground, suppressing WebSocket notification for message: \(messageId)")
                    acknowledgeWebSocketDelivery()
                } else if !isAPNSEnabled {
                    addWSLog("App is in background and APNs is disabled, showing WebSocket notification for message: \(messageId)")
                    showBackgroundNotification(json, identifier: messageId)
                    acknowledgeWebSocketDelivery()
                } else {
                    addWSLog("App is in background and APNs is enabled, suppressing WebSocket notification. Waiting for APNs.")
                    acknowledgeWebSocketDelivery()
                }
            }
        }
        
        private func confirmWebSocketMessage(messageId: String, mfTraceId: String) {
            var confirmationDict: [String: Any] = ["messageId": messageId]
            if !mfTraceId.isEmpty {
                confirmationDict["mfTraceId"] = mfTraceId
            }
            
            if let jsonData = try? JSONSerialization.data(withJSONObject: confirmationDict) {
                socket?.write(data: jsonData) {
                    self.addWSLog("Confirmation sent via socket for messageId: \(messageId)")
                }
            }
            
            // Также отправляем подтверждение через REST API, как это делает APNs
            PushedMessaging.confirmWSDelivery(messageId: messageId, mfTraceId: mfTraceId)
        }
        
        private func showBackgroundNotification(_ messageData: [String: Any], identifier: String) {
            DispatchQueue.main.async {
                UNUserNotificationCenter.current().getNotificationSettings { settings in
                    guard settings.authorizationStatus == .authorized else {
                        self.addWSLog("Notification permissions not granted, cannot show notification.")
                        return
                    }
                    
                    let content = UNMutableNotificationContent()

                    if let pushedNotification = messageData["pushedNotification"] as? [String: Any] {
                        content.title = pushedNotification["Title"] as? String ?? "New Message"
                        content.body = pushedNotification["Body"] as? String ?? "You have a new message."
                        content.sound = .default
                        if let soundName = pushedNotification["Sound"] as? String, !soundName.isEmpty {
                            content.sound = UNNotificationSound(named: UNNotificationSoundName(soundName))
                        }
                    } else {
                        content.title = "New Message"
                        // Use plain data string as body if available
                        if let bodyString = messageData["data"] as? String, !bodyString.isEmpty {
                            content.body = bodyString
                        } else {
                            content.body = "You have a new message via WebSocket."
                        }
                        content.sound = .default
                    }

                    content.userInfo = messageData
                    
                    let request = UNNotificationRequest(identifier: identifier, content: content, trigger: nil)
                    
                    UNUserNotificationCenter.current().add(request) { error in
                        if let error = error {
                            self.addWSLog("Failed to schedule notification: \(error.localizedDescription)")
                        } else {
                            self.addWSLog("Background notification scheduled successfully.")
                            // Send "Show" interaction to server since notification is displayed
                            PushedMessaging.confirmMessageAction(identifier, action: "Show")
                        }
                    }
                }
            }
        }
    }
}

public typealias PushedMessagingiOSLibrary = PushedMessaging