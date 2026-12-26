import Foundation
import LocalAuthentication
import OmniClient
import PrismAuth
import PrismTransport

/// The real implementations behind the protocols in `Support/OmniService.swift`.
public enum OmniLive {
    /// The Keychain service name (also the app's bundle id).
    public static let keychainService = "com.example.omni"

    /// Where the device token lives.
    ///
    /// - Parameter developmentBuild: a macOS build without a provisioned application
    ///   identifier (ad-hoc or "Sign to Run Locally") cannot use the data-protection
    ///   keychain (-34018), so a development build uses the login keychain instead. This is
    ///   the caller's explicit choice per PrismKit's `KeychainTokenStore`; a release build
    ///   passes false.
    public static func tokenStore(developmentBuild: Bool) -> any TokenStore {
        #if os(macOS)
        return KeychainTokenStore(service: keychainService, useDataProtectionKeychain: !developmentBuild)
        #else
        return KeychainTokenStore(service: keychainService)
        #endif
    }

    /// One `PrismClient` + `OmniClient` + `DeviceSignIn` per server origin, all on the
    /// `omni-native` client.
    ///
    /// - Parameter diagnostics: when given, every request's method, path, status and server
    ///   error code is listed there (development builds).
    public static func environmentFactory(tokenStore: any TokenStore, flow: any RedirectFlow, userAgent: String = "Omni/1", diagnostics: DiagnosticsLog? = nil) -> EnvironmentFactory {
        { origin, onSignedOut in
            let transport = PrismClient(origin: origin, tokenStore: tokenStore, userAgent: userAgent, onSignedOut: onSignedOut, onRequest: diagnostics?.observer)
            let signIn = DeviceSignIn(origin: origin, configuration: .omniNative, tokenStore: tokenStore)
            return ServerEnvironment(
                service: LiveOmniService(client: OmniClient(transport: transport)),
                auth: DeviceSessionAuth(signIn: signIn, flow: flow)
            )
        }
    }
}

/// `DeviceSignIn` + the platform's browser leg.
public struct DeviceSessionAuth: SessionAuth {
    let signIn: DeviceSignIn
    let flow: any RedirectFlow

    public init(signIn: DeviceSignIn, flow: any RedirectFlow) {
        self.signIn = signIn
        self.flow = flow
    }

    public var hasToken: Bool { signIn.hasToken }

    public func signIn(label: String) async throws {
        try await signIn.signIn(using: flow, label: label)
    }

    public func signOut() async -> SignOutResult {
        await signIn.signOut()
    }
}

/// A credential-free look at `GET /api/omni/version`. An Omni server answers a stranger 401,
/// whatever its release: that is enough. Anything else asks who the address is
/// (`PrismServerIdentifier`). A server without the Omni routes refuses the path (403); one with
/// Omni off answers 404, and so did releases from before Omni could be set up, so there — and
/// only there — the release number decides which it is.
public struct LiveServerProbe: ServerProbe {
    private let session: URLSession

    public init(session: URLSession = PrismURLSession.make(requestTimeout: 10)) {
        self.session = session
    }

    public func probe(_ origin: ServerOrigin) async -> ServerProbeResult {
        guard let url = try? origin.url(path: "/api/omni/version") else { return .unreachable("invalid address") }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        do {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else { return .unreachable("no answer") }
            let status = http.statusCode
            if (500...599).contains(status) { return .unreachable("HTTP \(status)") }
            let answer = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            if status == 401, answer?["error"] is String { return .ready }
            if status == 200, answer?["api"] is NSNumber { return .ready }
            switch await PrismServerIdentifier(session: session).identify(origin) {
            case .unreachable(let why): return .unreachable(why)
            case .other: return .unexpected(status: status)
            case .prism(let version):
                switch status {
                case 401: return .ready
                case 403: return .tooOld
                case 404:
                    guard let version else { return .tooOld }
                    return PrismServerIdentifier.isVersion(version, olderThan: SetupGuide.minimumServerVersion) == true ? .tooOld : .omniOff
                default: return .unexpected(status: status)
                }
            }
        } catch {
            return .unreachable(prismSanitizedReason(error))
        }
    }
}

/// The server address in `UserDefaults`. Not a secret.
public struct UserDefaultsSettings: SettingsStore {
    private let key: String

    public init(key: String = "omni.serverURL") {
        self.key = key
    }

    public func serverURL() -> String? {
        UserDefaults.standard.string(forKey: key)
    }

    public func setServerURL(_ value: String?) {
        if let value {
            UserDefaults.standard.set(value, forKey: key)
        } else {
            UserDefaults.standard.removeObject(forKey: key)
        }
    }
}

/// Touch ID / Face ID / the device passcode before a send (integration-contract.md § 6:
/// "Send requires Face ID / Touch ID at that moment").
public struct DeviceOwnerConfirmation: SendConfirmation {
    /// What to answer on a device with no passcode or password at all, where there is
    /// nothing to check against (a simulator, a fresh test Mac).
    private let allowWhenUnavailable: Bool

    public init(allowWhenUnavailable: Bool) {
        self.allowWhenUnavailable = allowWhenUnavailable
    }

    public func confirm(reason: String) async -> Bool {
        let context = LAContext()
        var unavailable: NSError?
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &unavailable) else {
            return allowWhenUnavailable
        }
        return (try? await context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason)) ?? false
    }
}
