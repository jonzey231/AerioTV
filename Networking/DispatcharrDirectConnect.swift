//
//  DispatcharrDirectConnect.swift
//  Aerio
//
//  v1.7, Dispatcharr Direct Connect (admin username + password login).
//
//  Lets users connect to Dispatcharr with their web-UI admin credentials
//  instead of a 32-character API key. Equivalent to how Teamarr and
//  Enhanced Channel Manager authenticate. Especially helpful on Apple TV
//  where typing a long API key on the Siri Remote on-screen keyboard is
//  genuinely painful.
//
//  Endpoint contract (verified against Dispatcharr 0.23.0 testbench
//  2026-05-02, both LAN HTTP and public HTTPS hostnames):
//
//    POST /api/accounts/token/         body { username, password }
//                                      → { access, refresh }
//    POST /api/accounts/token/refresh/ body { refresh }
//                                      → { access }   (refresh NOT rotated)
//    GET  /api/accounts/users/me/      Bearer access
//                                      → user object including `api_key`
//
//  TTLs: access = 30 minutes (1800s), refresh = 24 hours (86400s).
//  Refresh response only returns a new access token; the existing
//  refresh stays valid for its full 24h window. This sidesteps
//  concurrent-refresh rotation races entirely, two parallel API calls
//  that both see 401 will both refresh, both get a valid new access,
//  both retry. Idempotent.
//
//  Why a separate file: keeps StreamingAPIs.swift (already on the
//  god-files watchlist at 2,000+ lines) from absorbing another major
//  feature. The token store and the JWT-specific extensions live here;
//  the `Auth.jwtSession` enum case and the `headers(for:)` lookup live
//  in StreamingAPIs.swift because they're enum members of `DispatcharrAPI`.
//

import Foundation
import CryptoKit

// MARK: - Decodable response shapes

/// Response from `/api/accounts/token/`, the JWT login endpoint.
struct DispatcharrJWTPair: Decodable, Sendable {
    let access: String
    let refresh: String
}

/// One login per server at a time, and a fresh one reused (2026-11-11):
/// at a cold launch the startup warmup (Username & Password playlists) and a
/// silent re-login after a rejected key each logged in, two token requests
/// seconds apart, and two devices on one network then went past Dispatcharr's
/// login limit (3 a minute per address). Callers with the same credentials
/// share an in-flight login and reuse a successful one for `reuseWindow`.
/// Failures are never reused. The login gate and the 429 handling sit
/// unchanged inside `DispatcharrAPI.login`.
actor DispatcharrLoginShare {
    static let shared = DispatcharrLoginShare()
    /// A fresh access token lasts minutes; reuse stays well inside that.
    static let reuseWindow: TimeInterval = 60

    private var inFlight: [String: Task<DispatcharrJWTPair, Error>] = [:]
    private var recent: [String: (pair: DispatcharrJWTPair, at: Date)] = [:]

    /// Shared and reused per identity (the playlist's own sign-in, or one of its
    /// profiles) and credentials: the default's fresh login is never handed to a
    /// profile within the window, nor the reverse (Android fc04722f).
    func login(serverID: UUID, baseURL: String, username: String, password: String,
               userAgent: String, caller: String, profileID: String? = nil) async throws -> DispatcharrJWTPair {
        let who = DispatcharrIdentity(playlistID: serverID.uuidString, profileID: profileID)
        let key = who.loginSlot(username: username, password: password)
        let id8 = who.description
        if let r = recent[key], Date().timeIntervalSince(r.at) < Self.reuseWindow {
            debugLog("[AUTH] \(caller) for \(id8): reusing a login from \(Int(Date().timeIntervalSince(r.at)))s ago (no new login)")
            return r.pair
        }
        if let t = inFlight[key] {
            debugLog("[AUTH] \(caller) for \(id8): a login is in flight; sharing it")
            return try await t.value
        }
        let t = Task {
            try await DispatcharrAPI.login(baseURL: baseURL, username: username, password: password, userAgent: userAgent)
        }
        inFlight[key] = t
        defer { inFlight[key] = nil }
        let pair = try await t.value
        recent[key] = (pair, Date())
        return pair
    }
}

/// Response from `/api/accounts/token/refresh/`. The refresh token is
/// **not** rotated; only a new access token is returned.
struct DispatcharrJWTRefreshResponse: Decodable {
    let access: String
}

/// Slim view of the `/api/accounts/users/me/` response. Aerio only
/// needs `id`, `username`, `api_key`, and the staff/superuser flags
/// (for surfacing "you're connected as <admin>" copy in Settings);
/// the rest of the payload is discarded silently.
struct DispatcharrUser: Decodable {
    let id: Int
    let username: String
    let apiKey: String
    let isStaff: Bool
    let isSuperuser: Bool
    /// Dispatcharr permission tier: Streamer = 0, Standard = 1,
    /// Admin = 10. Server-side write endpoints (POST
    /// /api/channels/recordings/, the DVR-on-server flow) require
    /// IsAdmin, i.e. user_level >= 10; a Standard user can connect and
    /// view fine but gets HTTP 403 on those writes. Decodes
    /// permissively: older Dispatcharr builds (and any payload that
    /// omits the field) default to 0 so a missing key never fails the
    /// whole users/me decode. Capture-and-gate happens at the call
    /// sites, not here.
    let userLevel: Int

    /// The Channel Profile id(s) assigned to this Dispatcharr user
    /// (`channel_profiles`). A Channel Profile is a curated subset of
    /// channels (e.g. a "Kids" profile with only age-appropriate
    /// channels); the membership is fetched separately from
    /// `/api/channels/profiles/<id>/`. Empty means no profile is
    /// assigned, in which case the user sees every channel (the common
    /// admin case). Decodes permissively: older Dispatcharr builds (and
    /// any payload that omits the field) default to `[]` so a missing
    /// key never fails the whole users/me decode. Captured at connect
    /// and persisted so the channel-load path can filter to the allowed
    /// channels (a child-safety filter).
    let channelProfiles: [Int]

    /// Catch-up (timeshift): the user's XC-output password from
    /// `custom_properties.xc_password`. Dispatcharr's /timeshift/ endpoint
    /// authenticates ONLY with path-embedded XC credentials (Django
    /// username + this value, hmac-compared) -- no JWT/ApiKey support --
    /// so Direct Connect catch-up reads it from the same /me/ call that
    /// already yields api_key. nil when the account has no XC output
    /// configured; catch-up then surfaces an explanatory error.
    let xcPassword: String?

    /// Dispatcharr 0.30 granular permissions (custom_properties). Absent
    /// keys keep the server defaults: DVR "view" for standard users,
    /// "manage" for admins, "none" for streamers; VOD and catch-up on.
    /// Raw `dvr_access` string, or nil when the server did not send one.
    let dvrAccessRaw: String?
    let vodMoviesEnabled: Bool
    let vodSeriesEnabled: Bool
    let catchupEnabled: Bool

    /// The FULL `custom_properties` object, re-serialized verbatim, so the
    /// app can persist one snapshot and derive named capabilities from it
    /// without knowing every key Dispatcharr may add later
    /// (`allowed_m3u_profile_ids`, future granular permissions, ...).
    /// "" when the server sent no object at all, which callers treat as
    /// "keep the last good snapshot", never as "revoke everything".
    let customPropertiesJSON: String

    /// Effective DVR access, mirroring apps/channels/dvr_access.py.
    var dvrAccess: DispatcharrDVRAccess {
        if effectiveUserLevel >= 10 { return .manage }
        if effectiveUserLevel < 1 { return .none }
        switch dvrAccessRaw {
        case "none": return .none
        case "manage": return .manage
        default: return .view
        }
    }

    /// The permission tier the app should GATE on. A Django superuser /
    /// staff account is a functional admin even when its custom
    /// user_level is still 0 (STREAMER) or 1 (STANDARD) - legacy
    /// superusers never had the level defaulted to 10, and Dispatcharr
    /// fixed the same detection server-side in #954. Raw `userLevel`
    /// alone silently demoted such admins (Discord field report
    /// 2026-07-11: only "This device" offered as DVR destination).
    /// Matches Android DispatcharrClient.fetchUserLevel.
    var effectiveUserLevel: Int {
        (isSuperuser || isStaff) ? 10 : userLevel
    }

    private enum CodingKeys: String, CodingKey {
        case id
        case username
        case apiKey      = "api_key"
        case isStaff     = "is_staff"
        case isSuperuser = "is_superuser"
        case userLevel   = "user_level"
        case channelProfiles = "channel_profiles"
        case customProperties = "custom_properties"
    }

    private struct CustomProps: Decodable {
        let xcPassword: String?
        let dvrAccess: String?
        let vodMoviesEnabled: Bool?
        let vodSeriesEnabled: Bool?
        let catchupEnabled: Bool?
        enum CodingKeys: String, CodingKey {
            case xcPassword = "xc_password"
            case dvrAccess = "dvr_access"
            case vodMoviesEnabled = "vod_movies_enabled"
            case vodSeriesEnabled = "vod_series_enabled"
            case catchupEnabled = "catchup_enabled"
        }
        init(from decoder: Decoder) throws {
            // Every key permissive: the blob is free-form and a wrong
            // type on any one key must not fail the whole user decode.
            let c = try decoder.container(keyedBy: CodingKeys.self)
            xcPassword = try? c.decodeIfPresent(String.self, forKey: .xcPassword)
            dvrAccess = try? c.decodeIfPresent(String.self, forKey: .dvrAccess)
            vodMoviesEnabled = try? c.decodeIfPresent(Bool.self, forKey: .vodMoviesEnabled)
            vodSeriesEnabled = try? c.decodeIfPresent(Bool.self, forKey: .vodSeriesEnabled)
            catchupEnabled = try? c.decodeIfPresent(Bool.self, forKey: .catchupEnabled)
        }
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(Int.self, forKey: .id)
        username = try c.decode(String.self, forKey: .username)
        // Lenient for the same reason every other field here is, and for
        // one more: a STRICT decode of this key threw a raw Foundation
        // DecodingError that escaped fetchCurrentUser uncaught, so an
        // account whose api_key is absent or null surfaced to the user as
        // "The data couldn't be read because it is missing" - a message
        // that names neither the field nor the fix (Discord 2026-08-16,
        // Dispatcharr dev running a superuser created outside the
        // api_key-minting path). Decoding to "" instead lets
        // fetchCurrentUser raise `.noAPIKeyForAccount`, which says what
        // to do about it. Android already behaved this way
        // (DispatcharrClient.fetchApiKey), so this is parity too.
        apiKey = (try? c.decodeIfPresent(String.self, forKey: .apiKey)) ?? ""
        // Lenient: is_staff / is_superuser only joined Dispatcharr's
        // /users/me/ payload in 2025-06 (serializer commit 1e91dd75);
        // a strict decode failed the WHOLE user object against older
        // servers, killing Direct Connect verify outright.
        isStaff = (try? c.decodeIfPresent(Bool.self, forKey: .isStaff)) ?? false
        isSuperuser = (try? c.decodeIfPresent(Bool.self, forKey: .isSuperuser)) ?? false
        // Default to 0 (lowest privilege) when absent so older
        // Dispatcharr builds that predate the field still decode.
        userLevel = (try? c.decodeIfPresent(Int.self, forKey: .userLevel)) ?? 0
        // Default to [] (no profile = show every channel) when absent so
        // older Dispatcharr builds that predate the field still decode.
        channelProfiles = (try? c.decodeIfPresent([Int].self, forKey: .channelProfiles)) ?? []
        // custom_properties is a free-form object; only xc_password is
        // read, permissively, so any other shape never fails the decode.
        let props = try? c.decodeIfPresent(CustomProps.self, forKey: .customProperties)
        let raw = (props ?? nil)?.xcPassword?.trimmingCharacters(in: .whitespaces)
        xcPassword = (raw?.isEmpty == false) ? raw : nil
        let p = props ?? nil
        dvrAccessRaw = p?.dvrAccess?.lowercased()
        // Server semantics: only an explicit `false` disables.
        vodMoviesEnabled = p?.vodMoviesEnabled != false
        vodSeriesEnabled = p?.vodSeriesEnabled != false
        catchupEnabled = p?.catchupEnabled != false
        // Second, key-agnostic pass over the SAME object: keep it whole so
        // the persisted capability snapshot survives new server-side keys.
        // A decode miss here is never fatal and never blanks anything.
        if let raw = (try? c.decodeIfPresent([String: AnyJSON].self, forKey: .customProperties)) ?? nil {
            customPropertiesJSON = DispatcharrCustomProperties(values: raw).jsonString
        } else {
            customPropertiesJSON = ""
        }
    }
}

/// DVR access level of the connected Dispatcharr account (0.30+).
enum DispatcharrDVRAccess: String {
    case none, view, manage
}

// MARK: - Token store

/// Per-server live JWT cache. Holds the access + refresh pair plus a
/// best-effort expiry timestamp parsed from the access token's `exp`
/// claim, so we can pre-emptively refresh before the server returns
/// 401. The store is **process-scoped only**, neither access nor
/// refresh is persisted; the username/password (which re-login uses)
/// are the only durable credential, kept in Keychain by the existing
/// `apiKey_` / `password_` pattern.
///
/// Thread safety: an internal `NSLock` guards the pair dictionary so
/// the store can be read/written from any execution context without
/// hopping to a specific actor. This matters because the call sites
/// (header-emission inside `DispatcharrAPI.headers(for:)`) are
/// nonisolated, building a header dictionary doesn't need an actor
/// hop, and forcing one would require every API call to become async
/// and await the main actor purely for a dictionary lookup.
///
/// `@unchecked Sendable` because we manually serialize access via
/// the lock; Swift can't prove the safety automatically because the
/// dictionary is mutable.
final class DispatcharrTokenStore: @unchecked Sendable {
    static let shared = DispatcharrTokenStore()
    private init() {}

    private struct TokenPair {
        let access: String
        let refresh: String
        let accessExpiresAt: Date
    }

    private let lock = NSLock()
    private var pairs: [UUID: TokenPair] = [:]

    // MARK: - Read

    /// The current access token for a server, if one is cached.
    /// Returns nil when the server has never logged in this session,
    /// or when `clear(serverID:)` was called explicitly.
    func accessToken(for serverID: UUID) -> String? {
        lock.lock(); defer { lock.unlock() }
        return pairs[serverID]?.access
    }

    /// The current refresh token for a server, if cached.
    func refreshToken(for serverID: UUID) -> String? {
        lock.lock(); defer { lock.unlock() }
        return pairs[serverID]?.refresh
    }

    /// True when the cached access token's `exp` claim is in the past
    /// or within `slack` seconds of expiring. Defaults to 30 seconds
    /// of slack so a request that lands right at the boundary doesn't
    /// race the server's clock. Returns true when no token is cached
    /// at all, since the caller should treat that as "needs login".
    func accessIsExpired(for serverID: UUID, slack: TimeInterval = 30) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard let pair = pairs[serverID] else { return true }
        return pair.accessExpiresAt.timeIntervalSinceNow < slack
    }

    // MARK: - Write

    /// Cache a freshly-issued JWT pair. Call after a successful
    /// `/api/accounts/token/` login.
    func store(serverID: UUID, access: String, refresh: String) {
        let exp = Self.expiry(of: access) ?? Date(timeIntervalSinceNow: 1500)
        lock.lock(); defer { lock.unlock() }
        pairs[serverID] = TokenPair(access: access, refresh: refresh, accessExpiresAt: exp)
    }

    /// Update only the access token after a successful refresh. The
    /// refresh token stays the same, Dispatcharr does not rotate it
    /// on `/api/accounts/token/refresh/`, only emits a new access.
    func storeRefreshedAccess(serverID: UUID, access: String) {
        let exp = Self.expiry(of: access) ?? Date(timeIntervalSinceNow: 1500)
        lock.lock(); defer { lock.unlock() }
        guard let existing = pairs[serverID] else { return }
        pairs[serverID] = TokenPair(access: access, refresh: existing.refresh, accessExpiresAt: exp)
    }

    /// Drop the cached pair for a server. Call when the server is
    /// removed, when the user explicitly logs out, or when the
    /// refresh token has expired (24h+ idle) and we need to fall back
    /// to a full re-login from Keychain credentials.
    func clear(serverID: UUID) {
        lock.lock(); defer { lock.unlock() }
        pairs.removeValue(forKey: serverID)
    }

    /// Drop every cached pair. Used by the iCloud-data-clear flow.
    func clearAll() {
        lock.lock(); defer { lock.unlock() }
        pairs.removeAll()
    }

    // MARK: - Helpers

    // MARK: - Warmup

    /// v1.7.x: refresh (or re-login from Keychain credentials) the
    /// JWT for a single server. Best-effort; errors are logged but
    /// never thrown. Called from `AerioApp`'s scene-phase observer
    /// on `.active` and from the initial-sync hook so cold launches
    /// land with a fresh access token in the cache before the first
    /// API call. The api_key fallback path in
    /// `ServerConnection.authHeaders` keeps the app functional even
    /// when warmup fails (e.g. server unreachable, network blip),
    /// so this method's failure modes are non-fatal.
    ///
    /// - Parameters:
    ///   - serverID: the `ServerConnection.id` keying this token
    ///     pair.
    ///   - baseURL: `server.effectiveBaseURL` snapshot. Captured by
    ///     the caller on main so this method can run off-main.
    ///   - username: `server.username` snapshot.
    ///   - password: `server.effectivePassword` snapshot
    ///     (Keychain-resolved before call).
    ///   - userAgent: `server.effectiveUserAgent` snapshot.
    ///
    /// Strategy: try refresh first if a refresh token is cached.
    /// On `.refreshExpired` (24h+ idle) or any other refresh
    /// failure, fall back to a fresh login from username + password.
    /// On both failures, log and return; the api_key fallback
    /// covers the resulting requests.
    func warmup(serverID: UUID,
                baseURL: String,
                username: String,
                password: String,
                userAgent: String) async {
        // Phase 1: try refresh.
        if let refresh = refreshToken(for: serverID) {
            do {
                let newAccess = try await DispatcharrAPI.refreshAccessToken(
                    baseURL: baseURL,
                    refresh: refresh,
                    userAgent: userAgent
                )
                storeRefreshedAccess(serverID: serverID, access: newAccess)
                debugLog("📺 Direct Connect warmup: refreshed access token (server=\(serverID.uuidString.prefix(8)))")
                return
            } catch DispatcharrDirectConnectError.refreshExpired {
                clear(serverID: serverID)
                // Fall through to login.
            } catch {
                debugLog("📺 Direct Connect warmup: refresh failed (\(error.localizedDescription)); falling back to login")
            }
        }

        // Phase 2: fresh login. Requires both fields to be present.
        guard !username.isEmpty, !password.isEmpty else {
            debugLog("📺 Direct Connect warmup: no credentials cached (server=\(serverID.uuidString.prefix(8))); skipping")
            return
        }
        if DispatcharrLoginGate.shared.isRejected(serverID: serverID) {
            debugLog("[AUTH] warmup login skipped for \(serverID.uuidString.prefix(8)): parked after a rejected login")
            return
        }
        do {
            let pair = try await DispatcharrLoginShare.shared.login(
                serverID: serverID,
                baseURL: baseURL,
                username: username,
                password: password,
                userAgent: userAgent,
                caller: "warmup"
            )
            store(serverID: serverID, access: pair.access, refresh: pair.refresh)
            debugLog("📺 Direct Connect warmup: logged in fresh (server=\(serverID.uuidString.prefix(8)))")
        } catch DispatcharrDirectConnectError.invalidCredentials {
            DispatcharrLoginGate.shared.noteRejected(serverID: serverID)
        } catch {
            debugLog("📺 Direct Connect warmup: login failed (\(error.localizedDescription))")
        }
    }

    // MARK: - Helpers

    /// Best-effort decode of the access token's `exp` claim (Unix
    /// epoch seconds). Returns `nil` on any parse failure (the
    /// caller falls back to a 25-minute heuristic, 5 min before the
    /// 30 min Dispatcharr default) so we still pre-emptively
    /// refresh without trusting a malformed token.
    private static func expiry(of jwt: String) -> Date? {
        let parts = jwt.split(separator: ".")
        guard parts.count >= 2 else { return nil }
        let payload = String(parts[1])
        // JWTs use base64url with no padding. Add padding back so
        // standard Foundation decoder accepts it.
        let padded = payload.padding(toLength: ((payload.count + 3) / 4) * 4,
                                     withPad: "=",
                                     startingAt: 0)
        let normalized = padded.replacingOccurrences(of: "-", with: "+")
                               .replacingOccurrences(of: "_", with: "/")
        guard let data = Data(base64Encoded: normalized),
              let obj  = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let exp  = obj["exp"] as? TimeInterval
        else { return nil }
        return Date(timeIntervalSince1970: exp)
    }
}

// MARK: - Errors

enum DispatcharrDirectConnectError: Error, LocalizedError {
    /// Server returned 401 on `/api/accounts/token/`. Wrong credentials.
    case invalidCredentials
    /// Server returned a successful response that didn't decode as
    /// `{ access, refresh }`. Indicates a protocol mismatch (older
    /// Dispatcharr build that doesn't emit JWT, or the SPA login
    /// page returned in place of the API).
    case unexpectedLoginResponse
    /// Refresh failed because the refresh token is itself expired
    /// (>24h since last login). Caller should re-login from the
    /// Keychain-stored username/password.
    case refreshExpired
    /// Login was throttled by Dispatcharr (HTTP 429 on
    /// `/api/accounts/token/`). Distinct from `.transport` because it
    /// is self-clearing and the user must be told to WAIT rather than
    /// to check their URL or credentials.
    case loginRateLimited
    /// `/api/accounts/users/me/` returned 200 but the account carries
    /// no `api_key`. AerioTV needs it for stream/logo headers, so this
    /// is fatal for setup, but it is entirely fixable server-side.
    case noAPIKeyForAccount(username: String)
    /// `/api/accounts/users/me/` returned 200 with a shape we could not
    /// decode. Carries the underlying decode failure so the message
    /// names the offending field instead of Foundation's opaque
    /// "The data couldn't be read because it is missing".
    case unexpectedUserResponse(detail: String)
    /// Generic transport failure, wraps the underlying URLError or
    /// HTTP status for telemetry.
    case transport(String)

    var errorDescription: String? {
        switch self {
        case .invalidCredentials:
            // v1.7.x: spell out the Dashboard-vs-XC distinction.
            // Field reports show users typing their XC API password
            // here (it's the more familiar one, they use it in
            // Xtream Codes URLs all the time) and assuming AerioTV
            // is broken when it 401s. Calling out the exact admin
            // path turns the error into a self-resolving signal.
            return "Invalid username or password. AerioTV uses your Dispatcharr Dashboard password (System → Users → Account tab), not your Dispatcharr XC password."
        case .unexpectedLoginResponse:
            return "Server returned an unexpected response shape during login. Verify the URL points at a Dispatcharr 0.23.0 or newer instance."
        case .refreshExpired:
            return "Your session expired. AerioTV will re-authenticate automatically."
        case .loginRateLimited:
            // stream-429-spec.md UPDATE; the wait is the gate default here
            // (flows that know the server's Retry-After count it down).
            return DispatcharrRateLimitCopy.rateLimitedMessage(DispatcharrRequestGate.defaultRetryAfter,
                                                               reason: .signInLockout)
        case .noAPIKeyForAccount(let username):
            return "The Dispatcharr account '\(username)' has no API key. In Dispatcharr, open System, then Users, edit this user, and generate an API key, then try again."
        case .unexpectedUserResponse(let detail):
            return "The server's user profile response was missing expected data (\(detail)). Verify the URL points at a Dispatcharr 0.23.0 or newer instance."
        case .transport(let detail):
            return "Login transport error: \(detail)"
        }
    }
}

// MARK: - User-facing error text

extension DispatcharrDirectConnectError {
    /// Turns any error from the Username & Password sign-in / verify / save
    /// flows into copy a user can act on. A raw DecodingError's
    /// localizedDescription is Foundation's "The data couldn't be read
    /// because it is missing", which names neither the request nor the
    /// field (field report on 1.8.40, 2026-10-02), so decode failures are
    /// translated here with the step that failed and the offending key.
    ///
    /// - Parameter step: the request that was running, in plain words
    ///   ("user profile", "server info", "token refresh").
    static func userMessage(for error: Error, step: String) -> String {
        if let error = error as? DispatcharrDirectConnectError {
            return error.errorDescription ?? "Sign-in failed."
        }
        if let decoding = error as? DecodingError {
            return decodeMessage(decoding, step: step)
        }
        if let api = error as? APIError {
            if case .decodingError(let inner) = api, let decoding = inner as? DecodingError {
                return decodeMessage(decoding, step: step)
            }
            return PlaylistErrorCopy.reason(api)
        }
        // Never the error's own text on a form: it can name the server.
        debugLog("[DirectConnect] \(step) failed: \(error.localizedDescription)")
        return PlaylistErrorCopy.reason(error)
    }

    private static func decodeMessage(_ error: DecodingError, step: String) -> String {
        let hint = "Verify the URL points at a Dispatcharr 0.23.0 or newer instance."
        func path(_ ctx: DecodingError.Context) -> String {
            let joined = ctx.codingPath.map(\.stringValue).joined(separator: ".")
            return joined.isEmpty ? "(top level)" : joined
        }
        switch error {
        case .keyNotFound(let key, let ctx):
            let parent = ctx.codingPath.map(\.stringValue)
            let field = (parent + [key.stringValue]).joined(separator: ".")
            return "Signed in, but the server's \(step) response was missing '\(field)'. \(hint)"
        case .valueNotFound(_, let ctx):
            return "Signed in, but the server's \(step) response was missing '\(path(ctx))'. \(hint)"
        case .typeMismatch(_, let ctx):
            return "Signed in, but the server's \(step) response had an unexpected value for '\(path(ctx))'. \(hint)"
        case .dataCorrupted:
            return "Signed in, but the server's \(step) response was not valid JSON. \(hint)"
        @unknown default:
            return "Signed in, but the server's \(step) response could not be read. \(hint)"
        }
    }
}

// MARK: - DispatcharrAPI Direct Connect extensions

extension DispatcharrAPI {
    /// One-shot static login. Doesn't require an authenticated
    /// `DispatcharrAPI` instance because it's the bootstrap call.
    /// Returns the JWT pair on success; throws
    /// `DispatcharrDirectConnectError` on protocol failures.
    ///
    /// - Note: This call is unauthenticated by definition (the
    ///   credentials ARE the auth). `userAgent` is still passed so
    ///   Dispatcharr's admin Stats panel attributes the login to the
    ///   right device.
    static func login(baseURL: String,
                      username: String,
                      password: String,
                      userAgent: String = DeviceInfo.defaultUserAgent,
                      heldCheck: Bool = false) async throws -> DispatcharrJWTPair {
        // v1.7.x diagnostic: log every login attempt + outcome so a
        // user with "can't sign in" reports can capture the exact
        // failure mode in Console.app. Neither the password nor the
        // full username is logged (both are half of a credential pair
        // and these logs get shared in bug reports). The masked form
        // (first character + length) still supports "wrong account
        // picked" self-diagnosis without leaking the account name.
        let usernameMasked = username.isEmpty ? "" : "\(username.prefix(1))***"
        debugLog("📺 Direct Connect login: attempting POST /api/accounts/token/ baseURL=\(baseURL.prefix(60)) username='\(usernameMasked)' usernameLen=\(username.count) passwordLen=\(password.count)")
        // An earlier 429 is still parking logins to this host: do not spend
        // another attempt against the client IP's throttle window.
        let parkedLeft = DispatcharrLoginGate.shared.serverParkedSeconds(baseURL: baseURL)
        if parkedLeft > 0 {
            debugLog("[AUTH] login throttled by the server; next attempt in \(parkedLeft)s")
            throw DispatcharrDirectConnectError.loginRateLimited
        }
        guard let url = URL(string: "\(normalizedBase(baseURL))/api/accounts/token/") else {
            debugLog("📺 Direct Connect login FAIL: malformed URL after normalization")
            throw DispatcharrDirectConnectError.transport("Malformed login URL")
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        if heldCheck { DispatcharrHTTPGate.markHeldCheck(&request) }
        let body: [String: String] = ["username": username, "password": password]
        request.httpBody = try? JSONSerialization.data(withJSONObject: body)

        let (data, response): (Data, URLResponse)
        do {
            (data, response) = try await HTTPRouter.data(for: request)
        } catch {
            debugLog("📺 Direct Connect login FAIL: transport error, \(error.localizedDescription)")
            throw DispatcharrDirectConnectError.transport(error.localizedDescription)
        }

        let status = (response as? HTTPURLResponse)?.statusCode ?? -1
        debugLog("📺 Direct Connect login: HTTP \(status), bodyBytes=\(data.count)")
        if status == 401 || status == 403 {
            // Echo a small body excerpt so users with custom
            // Dispatcharr deployments (proxy auth, custom error
            // shapes) can see what the server actually returned.
            let snippet = String(data: data.prefix(160), encoding: .utf8) ?? "<non-utf8>"
            debugLog("📺 Direct Connect login FAIL: invalid credentials, body=\(snippet)")
            throw DispatcharrDirectConnectError.invalidCredentials
        }
        if status == 429 {
            // Dispatcharr throttles /api/accounts/token/ (django-ratelimit).
            // Seen in the field when Test Connection and the token warmup
            // land close together: the SECOND login 429s and the generic
            // transport copy sent the user chasing URL/credential problems
            // that did not exist (Discord 2026-08-16).
            debugLog("📺 Direct Connect login FAIL: rate limited (HTTP 429)")
            DispatcharrLoginGate.shared.parkServer(
                baseURL: baseURL,
                retryAfterHeader: (response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Retry-After"),
                body: data
            )
            throw DispatcharrDirectConnectError.loginRateLimited
        }
        guard status == 200 else {
            let snippet = String(data: data.prefix(160), encoding: .utf8) ?? "<non-utf8>"
            debugLog("📺 Direct Connect login FAIL: HTTP \(status), body=\(snippet)")
            throw DispatcharrDirectConnectError.transport("HTTP \(status) on login")
        }

        // Reject the SPA-shell case: login route on a non-Dispatcharr
        // host might 200 with HTML. Decode strictly and error out if
        // the response isn't the expected JWT pair.
        do {
            let pair = try JSONDecoder().decode(DispatcharrJWTPair.self, from: data)
            debugLog("📺 Direct Connect login OK: access.len=\(pair.access.count), refresh.len=\(pair.refresh.count)")
            return pair
        } catch {
            let snippet = String(data: data.prefix(160), encoding: .utf8) ?? "<non-utf8>"
            debugLog("📺 Direct Connect login FAIL: 200 OK but decode failed, \(error.localizedDescription); body=\(snippet)")
            throw DispatcharrDirectConnectError.unexpectedLoginResponse
        }
    }

    /// Refresh the access token using a previously-issued refresh
    /// token. Throws `.refreshExpired` if the server rejects the
    /// refresh (typically a 401 from a 24h+ idle session) so the
    /// caller knows to re-login from Keychain credentials.
    static func refreshAccessToken(baseURL: String,
                                   refresh: String,
                                   userAgent: String = DeviceInfo.defaultUserAgent) async throws -> String {
        guard let url = URL(string: "\(normalizedBase(baseURL))/api/accounts/token/refresh/") else {
            throw DispatcharrDirectConnectError.transport("Malformed refresh URL")
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        let body: [String: String] = ["refresh": refresh]
        request.httpBody = try? JSONSerialization.data(withJSONObject: body)

        let (data, response): (Data, URLResponse)
        do {
            (data, response) = try await HTTPRouter.data(for: request)
        } catch {
            throw DispatcharrDirectConnectError.transport(error.localizedDescription)
        }
        let status = (response as? HTTPURLResponse)?.statusCode ?? -1
        if status == 401 || status == 403 {
            throw DispatcharrDirectConnectError.refreshExpired
        }
        if status == 429 {
            DispatcharrLoginGate.shared.parkServer(
                baseURL: baseURL,
                retryAfterHeader: (response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Retry-After"),
                body: data
            )
            throw DispatcharrDirectConnectError.loginRateLimited
        }
        guard status == 200,
              let decoded = try? JSONDecoder().decode(DispatcharrJWTRefreshResponse.self, from: data)
        else {
            throw DispatcharrDirectConnectError.transport("HTTP \(status) on refresh")
        }
        return decoded.access
    }

    /// Fetch the authenticated user's record from
    /// `/api/accounts/users/me/`. Used at first-time setup to grab the
    /// API key (so we can persist it locally and continue working in
    /// the existing `.apiKey` paths if desired) and to confirm
    /// authorization is healthy.
    func fetchCurrentUser() async throws -> DispatcharrUser {
        guard let url = URL(string: "\(Self.normalizedBase(baseURL))/api/accounts/users/me/") else {
            throw DispatcharrDirectConnectError.transport("Malformed users/me URL")
        }
        var request = URLRequest(url: url)
        for (key, value) in headersForUserDetail() {
            request.setValue(value, forHTTPHeaderField: key)
        }
        if heldCheck { DispatcharrHTTPGate.markHeldCheck(&request) }
        // Through the key broker (2026-11-10, Android parity): the
        // permissions probe re-runs this from the DVR tab's 30 s refresh,
        // and a 401 here used to count as an ordinary failure, so a dead key
        // never started the rejected-key hold and spent one of the server's
        // failed-key attempts on every pass. Bearer auth returns the 401 as is.
        let (data, response) = try await dataWithJWTRetry(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? -1
        guard status == 200 else {
            throw DispatcharrDirectConnectError.transport("HTTP \(status) on users/me")
        }
        // Decode failures used to escape here as raw DecodingErrors, whose
        // localizedDescription is the useless "The data couldn't be read
        // because it is missing". Wrap them with the failing key so the
        // Test Connection error names the actual mismatch.
        let user: DispatcharrUser
        do {
            user = try JSONDecoder().decode(DispatcharrUser.self, from: data)
        } catch {
            let snippet = String(data: data.prefix(160), encoding: .utf8) ?? "<non-utf8>"
            debugLog("📺 Direct Connect users/me FAIL: decode failed, \(error); body=\(snippet)")
            let detail: String
            if case let DecodingError.keyNotFound(key, _) = error {
                detail = "missing field '\(key.stringValue)'"
            } else if case let DecodingError.typeMismatch(_, ctx) = error {
                detail = "unexpected type at '\(ctx.codingPath.map(\.stringValue).joined(separator: "."))'"
            } else if case let DecodingError.valueNotFound(_, ctx) = error {
                detail = "null at '\(ctx.codingPath.map(\.stringValue).joined(separator: "."))'"
            } else {
                detail = "not valid JSON"
            }
            throw DispatcharrDirectConnectError.unexpectedUserResponse(detail: detail)
        }
        // AerioTV leans on api_key as the durable credential (stream and
        // logo headers, recording playback), so an account without one
        // cannot finish setup. Tell the user the server-side fix instead
        // of failing with a decode-shaped error (Discord 2026-08-16: a
        // superuser created before Dispatcharr's api_key-minting path
        // existed carried none).
        guard !user.apiKey.isEmpty else {
            debugLog("📺 Direct Connect users/me FAIL: account '\(user.username.prefix(1))***' has no api_key")
            throw DispatcharrDirectConnectError.noAPIKeyForAccount(username: user.username)
        }
        return user
    }

    /// Capability probe for admin status. Dispatcharr only added
    /// is_superuser / is_staff to the /users/me/ payload in 2025-06, so
    /// against older servers a legacy superuser reads as plain
    /// user_level 0 and `effectiveUserLevel` still under-reports. The
    /// users LIST endpoint is IsAdmin-gated server-side on every
    /// Dispatcharr version, so a 2xx here proves admin regardless of
    /// what /me/ claims. Callers use this to settle levels below 10;
    /// any failure means "not provably admin" (returns false, never
    /// throws). Matches Android DispatcharrClient.fetchUserLevel.
    func probeAdminAccess() async -> Bool {
        guard let url = URL(string: "\(Self.normalizedBase(baseURL))/api/accounts/users/") else {
            return false
        }
        var request = URLRequest(url: url)
        for (key, value) in headersForUserDetail() {
            request.setValue(value, forHTTPHeaderField: key)
        }
        guard let (_, response) = try? await HTTPRouter.data(for: request) else { return false }
        let status = (response as? HTTPURLResponse)?.statusCode ?? -1
        return (200...299).contains(status)
    }

    /// Headers for `/api/accounts/users/me/`. Pulled out so the
    /// Direct Connect path can fetch the user object regardless of
    /// auth mode (API key OR live JWT). Mirrors `headers(for:)`'s
    /// switch on auth without recomputing content negotiation.
    private func headersForUserDetail() -> [String: String] {
        var h: [String: String] = [
            "Accept": "application/json",
            "User-Agent": userAgent
        ]
        switch auth {
        case .apiKey(let key):
            // Same shape as the standard headers, match `authMode`.
            switch authMode {
            case .xapikey:
                h["X-API-Key"] = key
            case .both:
                h["Authorization"] = "ApiKey \(key)"
                h["X-API-Key"] = key
            case .bearer:
                h["Authorization"] = "Bearer \(key)"
            }
        case .bearer(let token):
            h["Authorization"] = "Bearer \(token)"
        case .jwtSession(let serverID):
            // Reach into the live token store. Same fallback pattern
            // as `headers(for:)`: emit Accept + UA even if the
            // access slot is empty, so the eventual 401 surfaces
            // cleanly to the caller.
            if let access = DispatcharrTokenStore.shared.accessToken(for: serverID) {
                h["Authorization"] = "Bearer \(access)"
            }
        }
        return h
    }

    // MARK: - Base URL normalization

    /// Strip trailing slashes from a base URL. Mirrors
    /// `ServerConnection.normalizedBaseURL` so the static login /
    /// refresh paths can be called without a `ServerConnection`
    /// instance (e.g. during the AddServerView Test Connection flow,
    /// where the user hasn't saved the server yet).
    fileprivate static func normalizedBase(_ baseURL: String) -> String {
        var url = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        while url.hasSuffix("/") { url = String(url.dropLast()) }
        return url
    }

    // MARK: - Silent api_key Re-Bootstrap (v1.7.x Save Credentials)

    /// Silent re-auth path for `.apiKey` 401s. When a Dispatcharr
    /// admin rotates a user's API key (or the key is revoked some
    /// other way), AerioTV's saved api_key in Keychain is suddenly
    /// rejected by the server. Without this helper the user would
    /// see channel-list refresh failures and have to manually
    /// re-enter the new key.
    ///
    /// With this helper, every api_key 401 from a server in
    /// `Username & Password` mode triggers a transparent recovery:
    ///
    ///   1. Read the saved username (passed by caller) + Keychain
    ///      password (`password_<serverID>`).
    ///   2. POST `/api/accounts/token/` to log in fresh, Dispatcharr
    ///      revoked the api_key but the credentials themselves are
    ///      still valid.
    ///   3. Cache the resulting JWT pair in `DispatcharrTokenStore`
    ///      so subsequent `.jwtSession` paths skip a round trip.
    ///   4. Use the fresh JWT to GET `/api/accounts/users/me/` and
    ///      extract the new `api_key` field.
    ///   5. Persist the new api_key to BOTH local and synchronizable
    ///      Keychain slots so other devices on iCloud Keychain
    ///      pick it up the next time they launch.
    ///   6. Return the new api_key so the caller can replay the
    ///      original 401-failed request with fresh headers.
    ///
    /// Mirrors the pattern Teamarr (`teamarr/dispatcharr/auth.py`
    /// `_authenticate`) and Enhanced Channel Manager
    /// (`backend/dispatcharr_client.py` `_request`) use for their
    /// server-to-server connections to Dispatcharr: store the admin
    /// credentials, re-login from them whenever a token expires.
    ///
    /// Returns `nil` on any failure (no creds in Keychain, login
    /// rejected, users/me decode error, etc.). Callers fall back to
    /// surfacing the original 401 so the existing error path stays
    /// intact, silent recovery is a best-effort upgrade, not a
    /// guarantee.
    ///
    /// - Parameters:
    ///   - serverID: `ServerConnection.id` for keying the Keychain
    ///     password lookup AND the resulting api_key write-back.
    ///   - baseURL: the server's `effectiveBaseURL` snapshot.
    ///   - username: the saved Dispatcharr admin username.
    ///   - userAgent: the server's `effectiveUserAgent` snapshot
    ///     so Dispatcharr's admin Stats panel attributes the
    ///     re-login to the right device.
    /// - Returns: the freshly-extracted api_key, or `nil` on any
    ///   failure. Caller should fall back to surfacing the 401.
    static func silentRebootstrapApiKey(
        serverID: UUID,
        baseURL: String,
        username: String,
        userAgent: String,
        refusedKey: String? = nil
    ) async -> String? {
        guard !username.isEmpty else {
            debugLog("📺 silentRebootstrapApiKey: SKIP empty username (server=\(serverID.uuidString.prefix(8)))")
            return nil
        }
        let pwKey = "password_\(serverID.uuidString)"
        // Match `ServerConnection.resolvedCredential` lookup order:
        // synchronizable first when iCloud sync is on, otherwise
        // local-first. Falling through both keeps the recovery path
        // working regardless of the user's iCloud state.
        let password = KeychainHelper.load(key: pwKey, synchronizable: true)
            ?? KeychainHelper.load(key: pwKey)
            ?? ""
        guard !password.isEmpty else {
            debugLog("📺 silentRebootstrapApiKey: SKIP no password in Keychain (server=\(serverID.uuidString.prefix(8))), server is in API Key mode without saved credentials")
            return nil
        }
        // The saved password goes only to a proven address (StoredSecretRules):
        // never to a new server address the same-server check has not passed.
        let pid = serverID.uuidString
        let mayUse = await MainActor.run { ProfileManager.shared.mayUseStoredSecret(pid, target: baseURL) }
        guard mayUse else {
            await MainActor.run { ProfileManager.shared.noteStoredSecretRefused(pid, .silentRelogin) }
            return nil
        }
        // The playlist's own identity (the default profile's sign-in): a re-login
        // that waits through a profile switch writes nothing (Android fc04722f).
        let atStart = await MainActor.run { ProfileManager.shared.activeIdentity(serverID.uuidString) }
        // One attempt per server per 60 s, shared by concurrent callers;
        // 429 and rejected logins park (DispatcharrLoginGate).
        return await DispatcharrLoginGate.shared.silentRelogin(serverID: serverID, refusedKey: refusedKey) {
        do {
            let pair = try await DispatcharrLoginShare.shared.login(
                serverID: serverID,
                baseURL: baseURL,
                username: username,
                password: password,
                userAgent: userAgent,
                caller: "silent re-login"
            )
            // Use the just-issued bearer to fetch the new api_key.
            let bearerAPI = DispatcharrAPI(
                baseURL: baseURL,
                auth: .bearer(pair.access),
                userAgent: userAgent
            )
            let user = try await bearerAPI.fetchCurrentUser()
            let activeNow = await MainActor.run { ProfileManager.shared.activeIdentity(serverID.uuidString) }
            if DispatcharrRelogin.overtaken(activeAtStart: atStart, activeNow: activeNow) {
                debugLog("📺 silentRebootstrapApiKey: a profile switch happened while it waited (\(atStart) -> \(activeNow)); nothing written")
                return .failed
            }
            // One request checks the key before anything stores or sends it.
            let proof = await DispatcharrKeyBroker.mintedKeyProof(user.apiKey, serverID: serverID,
                                                                  baseURL: baseURL, userAgent: userAgent)
            let outcome = DispatcharrRelogin.outcome(minted: user.apiKey, proof: proof)
            if case .keyRefused = outcome {
                debugLog("📺 silentRebootstrapApiKey: signed in, but the server refused the key it issued "
                         + "(server=\(serverID.uuidString.prefix(8))); not stored")
                return .keyRefused
            }
            DispatcharrTokenStore.shared.store(
                serverID: serverID,
                access: pair.access,
                refresh: pair.refresh
            )
            // Persist to both Keychain slots. Idempotent if iCloud
            // Keychain is off (the synchronizable write just lands
            // locally as if it were the regular slot, which Apple
            // documents as benign).
            let apiKeyKey = "apiKey_\(serverID.uuidString)"
            // A key that changed gets its change time, so iCloud never lets
            // an older copy from another device replace it (CredentialSyncRule).
            if user.apiKey != ServerConnection.resolveCredential(key: apiKeyKey, fallback: "") {
                SyncManager.setCredentialChangedAt(.apiKey, serverID, Date().timeIntervalSince1970)
            }
            KeychainHelper.save(user.apiKey, for: apiKeyKey)
            // iCloud Keychain only as saveCredentialsSynced does: iCloud sync
            // and the Credentials category on, and never a key held as rejected.
            if UserDefaults.standard.bool(forKey: "iCloudSyncEnabled"), SyncCategory.credentials.isEnabled,
               !DispatcharrRequestGate.shared.isKeyRejected(user.apiKey) {
                KeychainHelper.save(user.apiKey, for: apiKeyKey, synchronizable: true)
            }
            debugLog("📺 silentRebootstrapApiKey: SUCCESS, fresh api_key persisted for server \(serverID.uuidString.prefix(8))")
            DispatcharrLoginGate.shared.clearNoKey(serverID: serverID)
            return outcome
        } catch DispatcharrDirectConnectError.noAPIKeyForAccount {
            // Signed in, but the account has no API key: hold the dead key
            // (holdIfProven) instead of probing and re-signing in forever.
            DispatcharrLoginGate.shared.noteNoKey(serverID: serverID)
            return .failed
        } catch DispatcharrDirectConnectError.invalidCredentials {
            debugLog("📺 silentRebootstrapApiKey: FAIL, login rejected (server=\(serverID.uuidString.prefix(8)))")
            return .rejected
        } catch {
            debugLog("📺 silentRebootstrapApiKey: FAIL, \(error.localizedDescription) (server=\(serverID.uuidString.prefix(8)))")
            return .failed
        }
        }
    }
}

// MARK: - Login throttle gate

/// Keeps AerioTV from tripping Dispatcharr's login throttle (scope "login",
/// 3 POST /api/accounts/token/ per minute per client IP; 429 with a
/// Retry-After while the window lasts). Before this gate one 401 on an API
/// call fanned out into a silent re-login from every caller (player reload
/// ladder, DVR refresh, guide), several per minute, and once the throttle
/// tripped every later login on the same home IP was refused too.
///
/// Rules (Android twin: core/network/DispatcharrLoginGate.kt):
///  1. At most one silent re-login per server per 60 s; concurrent callers
///     await the in-flight attempt and share its result.
///  2. A 429 parks every login to that host until Retry-After (default 60 s).
///  3. A rejected login (401/403) parks that server for 60 s and the "enter
///     a new key" state is logged once per park.
///  4. Callers never reach the gate without a stored password (API Key mode).
///  5. A successful login changes nothing.
final class DispatcharrLoginGate: @unchecked Sendable {
    static let shared = DispatcharrLoginGate()
    static let attemptWindow: TimeInterval = 60
    static let defaultRetryAfter: TimeInterval = 60

    private let lock = NSLock()
    /// Rules 1 and 3, per identity (the playlist's own sign-in or one of its
    /// profiles, Android fc04722f): a fresh re-login is never handed to another
    /// identity of the same playlist. Also the no-API-key park.
    private var book = ReloginBook(window: attemptWindow)
    private var tasks: [String: Task<String?, Never>] = [:]
    private var serverParkedUntil: [String: Date] = [:]
    /// The server's reason for each login park (stream-429-spec.md UPDATE).
    private var serverParkedReason: [String: RateLimitReason] = [:]

    private static func hostKey(_ baseURL: String) -> String {
        if let c = URLComponents(string: baseURL.trimmingCharacters(in: .whitespaces)), let h = c.host {
            return "\(h.lowercased()):\(c.port ?? -1)"
        }
        return baseURL
    }

    /// Whole seconds left on a 429 park for this host, 0 when logins may go out.
    /// The server's reason for the current login park.
    func serverParkedReason(baseURL: String) -> RateLimitReason {
        lock.lock(); defer { lock.unlock() }
        return serverParkedReason[Self.hostKey(baseURL)] ?? .signInLockout
    }

    func serverParkedSeconds(baseURL: String) -> Int {
        lock.lock(); defer { lock.unlock() }
        guard let until = serverParkedUntil[Self.hostKey(baseURL)] else { return 0 }
        let left = until.timeIntervalSinceNow
        return left > 0 ? Int(left.rounded(.up)) : 0
    }

    /// Record a 429 from the login (or refresh) endpoint.
    func parkServer(baseURL: String, retryAfterHeader: String?, body: Data? = nil) {
        // Same parser as the API-call pause (seconds or HTTP date, 60 s
        // default, 120 s cap; DispatcharrRequestGate).
        let secs = TimeInterval(DispatcharrRequestGate.parseRetryAfter(retryAfterHeader))
        // A login 429 is the sign-in lockout unless the body says otherwise.
        var reason = RateLimitReason.signInLockout
        if case .rateLimited(let r, _) = Dispatcharr429.classify(body: body, retryAfter: retryAfterHeader), r != .other {
            reason = r
        }
        lock.lock()
        serverParkedUntil[Self.hostKey(baseURL)] = Date(timeIntervalSinceNow: secs)
        serverParkedReason[Self.hostKey(baseURL)] = reason
        lock.unlock()
        debugLog("[AUTH] login 429 reason=\(reason.rawValue)")
        debugLog("[AUTH] login throttled by the server; next attempt in \(Int(secs))s")
    }

    private static func now() -> TimeInterval { Date().timeIntervalSince1970 }

    func isRejected(serverID: UUID) -> Bool { isRejected(identity: .playlist(serverID.uuidString)) }

    func isRejected(identity who: DispatcharrIdentity) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return book.isRejected(who, now: Self.now())
    }

    /// The user signed in with a username and password that worked (the
    /// rejected-key prompt's Sign In): a parked rejection no longer applies,
    /// so a later key change can re-sign in silently again.
    func clearRejected(serverID: UUID) { clearRejected(identity: .playlist(serverID.uuidString)) }

    func clearRejected(identity who: DispatcharrIdentity) {
        lock.lock()
        book.clearRejected(who)
        lock.unlock()
    }

    /// The last silent re-login for `serverID` signed in but the account has no
    /// API key: the key is held like a refused re-login, so nothing keeps
    /// sending the dead key (2026-11-11, Android parity).
    func noteNoKey(serverID: UUID) { noteNoKey(identity: .playlist(serverID.uuidString)) }

    func noteNoKey(identity who: DispatcharrIdentity) {
        lock.lock()
        book.noteNoKey(who, now: Self.now())
        lock.unlock()
        debugLog("[AUTH] re-login for \(who) signed in, but the account has no API key; the key is held")
    }

    func foundNoKey(serverID: UUID) -> Bool { foundNoKey(identity: .playlist(serverID.uuidString)) }

    func foundNoKey(identity who: DispatcharrIdentity) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return book.foundNoKey(who, now: Self.now())
    }

    /// A re-login that found a key: the account has one again.
    func clearNoKey(serverID: UUID) { clearNoKey(identity: .playlist(serverID.uuidString)) }

    func clearNoKey(identity who: DispatcharrIdentity) {
        lock.lock()
        book.clearNoKey(who)
        lock.unlock()
    }

    func foundRefusedKey(serverID: UUID) -> Bool { foundRefusedKey(identity: .playlist(serverID.uuidString)) }

    func foundRefusedKey(identity who: DispatcharrIdentity) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return book.foundRefusedKey(who, now: Self.now())
    }

    /// A login outside `silentRelogin` (warmup) was rejected.
    func noteRejected(serverID: UUID) {
        let who = DispatcharrIdentity.playlist(serverID.uuidString)
        lock.lock()
        let fresh = book.noteRejected(who, now: Self.now())
        lock.unlock()
        if fresh { Self.surfaceRejected(who) }
    }

    private static func surfaceRejected(_ who: DispatcharrIdentity) {
        debugLog("[AUTH] login rejected for \(who); re-login parked for \(Int(attemptWindow))s. "
                 + (who.isPlaylist ? "The user must enter a new key or password in Edit Playlist."
                    : "The profile must sign in again (its own sign-in)."))
    }

    /// Run `attempt` (a silent re-login returning the fresh api_key, or nil)
    /// under the rules above. `attempt` reports a rejected login by returning
    /// `.rejected`.
    typealias Outcome = ReloginBook.Outcome

    private enum Claim {
        case wait(Task<String?, Never>)
        case parked(Int)
        case shared(String?, Int)
        case mine(Task<String?, Never>)
    }

    private func claim(_ who: DispatcharrIdentity, refusedKey: String?,
                       _ attempt: @escaping @Sendable () async -> Outcome) -> Claim {
        lock.lock(); defer { lock.unlock() }
        let now = Self.now()
        if book.isRotation(who, refusedKey: refusedKey, now: now) {
            debugLog("[AUTH] re-login for \(who): the key it issued passed its check and is refused now "
                     + "(rotated on the server); signing in again")
        }
        switch book.claim(who, now: now, refusedKey: refusedKey) {
        case .wait:
            if let task = tasks[who.key] { return .wait(task) }
            return .shared(nil, 0)
        case .parked(let left):
            return .parked(left)
        case .shared(let key, let ago):
            return .shared(key, ago)
        case .mine:
            // Created and registered under the lock so a concurrent caller
            // always finds it and waits instead of starting its own.
            let task = Task<String?, Never> { self.finish(who, await attempt()) }
            tasks[who.key] = task
            return .mine(task)
        }
    }

    private func finish(_ who: DispatcharrIdentity, _ outcome: Outcome) -> String? {
        lock.lock()
        tasks[who.key] = nil
        let key = book.finish(who, outcome, now: Self.now())
        lock.unlock()
        if outcome == .rejected { Self.surfaceRejected(who) }
        if outcome == .keyRefused {
            debugLog("[AUTH] re-login for \(who) signed in, but the server refused the key it issued; "
                     + "the key is held and no re-login runs for \(Int(Self.attemptWindow))s")
        }
        return key
    }

    func silentRelogin(serverID: UUID, refusedKey: String? = nil,
                       attempt: @escaping @Sendable () async -> Outcome) async -> String? {
        await silentRelogin(identity: .playlist(serverID.uuidString), refusedKey: refusedKey, attempt: attempt)
    }

    /// One re-login per identity at a time and per window; the result is shared
    /// with that identity's concurrent callers only. [refusedKey] is the key the
    /// server just refused: a finished result is shared only when its key
    /// differs, and a key that passed its check and is refused later runs a
    /// fresh re-login (ReloginBook.claim).
    func silentRelogin(identity who: DispatcharrIdentity, refusedKey: String? = nil,
                       attempt: @escaping @Sendable () async -> Outcome) async -> String? {
        switch claim(who, refusedKey: refusedKey, attempt) {
        case .wait(let task):
            debugLog("[AUTH] re-login for \(who) in flight; waiting for its result")
            return await task.value
        case .parked(let left):
            debugLog("[AUTH] re-login for \(who) parked after a rejected login; next attempt in \(left)s")
            return nil
        case .shared(let key, let ago):
            debugLog("[AUTH] re-login for \(who) already ran \(ago)s ago; sharing its result")
            return key
        case .mine(let task):
            return await task.value
        }
    }
}

// MARK: - Credential change (Edit Playlist)

/// What the app remembers about WHICH ACCOUNT a playlist is connected as,
/// captured when an edit surface opens so Save can tell a credential swap
/// apart from a rename.
///
/// Read through the `effective*` accessors, not the raw SwiftData columns:
/// `saveCredentialsSynced` blanks the in-memory copies once they reach the
/// Keychain, so the raw columns are empty for every already-saved row and
/// comparing them would report "changed" on every single save.
struct DispatcharrCredentialSnapshot: Equatable {
    let username: String
    let password: String
    let apiKey: String
    let credentialTypeRaw: String

    /// An in-memory column that is NON-empty is something the user just
    /// typed, and it wins: `effectivePassword` / `effectiveApiKey` are
    /// Keychain-first (so a cross-device iCloud update beats a stale local
    /// item), which means reading them alone would return the OLD value
    /// for a field the user is in the middle of replacing -- exactly the
    /// case this type exists to detect. Same precedence
    /// `SyncManager.saveCredentialsSynced` uses when it persists them.
    @MainActor
    static func capture(from server: ServerConnection) -> DispatcharrCredentialSnapshot {
        DispatcharrCredentialSnapshot(
            username: server.username,
            password: server.password.isEmpty ? server.effectivePassword : server.password,
            apiKey: server.apiKey.isEmpty ? server.baseApiKey : server.apiKey,
            credentialTypeRaw: server.dispatcharrCredentialTypeRaw
        )
    }
}

/// Re-authenticates a playlist end to end when its credentials changed.
///
/// The bug this exists for (Logan, iPad, 2026-09-15): Edit Playlist bound
/// the username and password fields straight at the SwiftData row and Save
/// did nothing but push them to the Keychain. Every Dispatcharr call
/// authenticates with `effectiveApiKey`, which still held the api_key
/// minted for the PREVIOUS account, and that key was still perfectly valid
/// server-side, so nothing ever 401'd and `silentRebootstrapApiKey` never
/// ran. The playlist went on acting as the old (admin) account forever:
/// admin DVR affordances, the old account's channel profiles, the old
/// account's stream limit, the old account's xc_password for catch-up.
///
/// `commit` is the one place that knows how to drop ALL of that. It is
/// deliberately ordered: local caches first (so nothing in flight can
/// re-seed them), then the re-login, then the capability probe, and only
/// then the `credentialGeneration` bump that restarts the load
/// orchestrator, so channels and VOD are fetched with the new identity's
/// channel-profile filter already in place rather than being loaded
/// unfiltered and corrected a moment later.
@MainActor
enum ServerCredentialChange {

    /// Did this edit replace the account the playlist is connected as?
    ///
    /// - Parameters:
    ///   - server: the edited row. Its credential fields already hold the
    ///     user's new values (the edit surfaces bind straight to them).
    ///   - previous: the snapshot taken when the edit surface opened.
    ///   - credentialType: the mode currently SHOWN by the edit surface,
    ///     which may still be staged in @State rather than written to the
    ///     row (the mode is only committed once the save is going through).
    ///
    /// Must be asked BEFORE `saveCredentialsSynced`: that call blanks the
    /// in-memory columns, after which `capture` reads the new values back
    /// out of the Keychain and every comparison matches.
    static func credentialsChanged(server: ServerConnection,
                                   previous: DispatcharrCredentialSnapshot?,
                                   credentialType: DispatcharrCredentialType) -> Bool {
        guard let previous else { return false }
        let current = DispatcharrCredentialSnapshot.capture(from: server)
        let staged = DispatcharrCredentialSnapshot(
            username: current.username,
            password: current.password,
            apiKey: current.apiKey,
            credentialTypeRaw: (credentialType == .apiKey) ? "" : credentialType.rawValue
        )
        return staged != previous
    }

    /// Prove the typed credentials actually work BEFORE anything is
    /// persisted or dropped. Returns nil on success, or a user-facing
    /// message the edit surface shows in its "Save Failed" section while
    /// staying open with the typed values.
    ///
    /// Same primitives the Playlist Detail "Test Connection" action uses,
    /// aimed at the values on screen (and at the URL the user just typed,
    /// which may not be on the row yet) instead of the stored ones.
    ///
    /// - Parameter onStep: fired with `.verify` at the moment a real login /
    ///   verification round trip is about to run, and NOT fired when there
    ///   is nothing to verify (an M3U playlist). The Edit Playlist save
    ///   screen drives its "Verifying credentials" row off this, so the row
    ///   exists only when the work does.
    static func verify(server: ServerConnection,
                       baseURL: String,
                       credentialType: DispatcharrCredentialType,
                       onStep: ((PlaylistSaveStep) -> Void)? = nil) async -> String? {
        let url = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !url.isEmpty else { return "Enter the server URL." }
        let userAgent = server.effectiveUserAgent
        // In-memory column wins: it is what the user just typed. Empty
        // means "unchanged", so fall back to the stored credential.
        let username = server.username
        // What the user typed, else the saved password only where it may go
        // (StoredSecretRules): a typed address on a new host is never proven.
        let mayUseStored = server.type != .dispatcharrAPI
            || ProfileManager.shared.mayUseStoredSecret(server.id.uuidString, target: url)
        let password = StoredSecretRules.password(typed: TypedSecretFields.shared.typedPassword(server.id.uuidString, field: server.password), stored: server.effectivePassword,
                                                  mayUseStored: mayUseStored)
        let apiKey   = server.apiKey.isEmpty ? server.baseApiKey : server.apiKey
        // An M3U playlist has no account model, so no login runs and no
        // "Verifying credentials" row is published for it.
        if server.type != .m3uPlaylist { onStep?(.verify) }
        var step = "sign-in"
        do {
            switch server.type {
            case .dispatcharrAPI:
                switch credentialType {
                case .usernamePassword:
                    if password.isEmpty, !mayUseStored, !server.effectivePassword.isEmpty {
                        // A new address and no typed password: the playlist's own key
                        // may go there (the user chose the address); the saved password
                        // may not. The key must answer as this playlist's user.
                        ProfileManager.shared.noteStoredSecretRefused(server.id.uuidString, .editPlaylistVerify)
                        guard !apiKey.isEmpty else { return StoredSecretCopy.typePasswordAtNewAddress }
                        step = "user profile"
                        let me = try await DispatcharrAPI(baseURL: url, auth: .apiKey(apiKey), userAgent: userAgent,
                                                          authMode: server.dispatcharrHeaderMode).fetchCurrentUser()
                        guard username.isEmpty || me.username.caseInsensitiveCompare(username) == .orderedSame else {
                            return StoredSecretCopy.typePasswordAtNewAddress
                        }
                        return nil
                    }
                    guard !username.isEmpty, !password.isEmpty else {
                        return "Enter the username and password for this server."
                    }
                    let pair = try await DispatcharrAPI.login(baseURL: url,
                                                             username: username,
                                                             password: password,
                                                             userAgent: userAgent)
                    let bearerAPI = DispatcharrAPI(baseURL: url,
                                                   auth: .bearer(pair.access),
                                                   userAgent: userAgent)
                    step = "user profile"
                    _ = try await bearerAPI.fetchCurrentUser()
                case .apiKey:
                    guard !apiKey.isEmpty else { return "Enter the API key for this server." }
                    step = "server info"
                    let api = DispatcharrAPI(baseURL: url,
                                             auth: .apiKey(apiKey),
                                             userAgent: userAgent,
                                             authMode: server.dispatcharrHeaderMode)
                    _ = try await api.verifyConnection()
                }
            case .xtreamCodes:
                guard !username.isEmpty, !password.isEmpty else {
                    return "Enter the username and password for this server."
                }
                let api = XtreamCodesAPI(baseURL: url, username: username, password: password)
                _ = try await api.verifyConnection()
            case .m3uPlaylist:
                // No account model to verify against.
                return nil
            }
        } catch {
            return shorten(DispatcharrDirectConnectError.userMessage(for: error, step: step))
        }
        return nil
    }

    /// Apply a verified credential change: drop everything derived from
    /// the old account, then re-authenticate as the new one. Returns nil
    /// on success or a user-facing message on failure.
    ///
    /// - Parameter onStep: fired with `.verify` when the re-login round trip
    ///   starts, so a caller that reached here WITHOUT a prior `verify` (or
    ///   whose row already completed) still shows the step that is running.
    static func applyChange(server: ServerConnection,
                            onStep: ((PlaylistSaveStep) -> Void)? = nil) async -> String? {
        debugLog("📺 [CRED] credentials changed for \(server.name); re-authenticating as the new account")
        dropCachedIdentity(server)
        return await reauthenticate(server: server, onStep: onStep)
    }

    private static func shorten(_ message: String?) -> String {
        let raw = (message ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { return "Couldn't save these credentials." }
        return raw.count > 200 ? String(raw.prefix(200)) + "…" : raw
    }

    /// Forget everything the app holds that was derived from the account
    /// this row USED to be connected as. Shared by the Edit Playlist save
    /// path and by the self-heal in `DispatcharrCapabilityProbe`.
    static func dropCachedIdentity(_ server: ServerConnection) {
        // 1. Nothing may keep streaming (or keep a proxy connection open)
        //    under the old identity: Dispatcharr counts live connections
        //    against the OLD user's stream_limit and the player would go on
        //    sending the old api_key for the life of the connection.
        PlayerSession.shared.stop()

        // 2. Process-local JWT pair for this row belongs to the old account.
        DispatcharrTokenStore.shared.clear(serverID: server.id)

        // 3. Memoized XC username + xc_password used by catch-up.
        CatchupSupport.invalidateCredentials(serverID: server.id)

        // 4. The cached api_key. In Username & Password mode it was MINTED
        //    for the old account and must be re-minted from the saved
        //    credentials; in API Key mode the key IS the credential the
        //    user supplied, so it stays.
        if server.dispatcharrCredentialType == .usernamePassword {
            server.apiKey = ""
            KeychainHelper.delete("apiKey_\(server.id.uuidString)")
            KeychainHelper.delete("apiKey_\(server.id.uuidString)", synchronizable: true)
        }

        // 5. Everything derived from users/me for the old account.
        server.resetDispatcharrAccountSnapshot()
    }

    /// Re-authenticate a playlist whose stored api_key turned out to belong
    /// to a DIFFERENT account than its saved username (see
    /// `DispatcharrCapabilityProbe.refresh`). Same work as a credential
    /// edit, minus the diff -- the mismatch already is the evidence.
    ///
    /// Not merged into `applyChange`: that one answers "did the user change
    /// anything?", this one answers "is what we cached still this account?".
    static func repairIdentityMismatch(server: ServerConnection) async {
        dropCachedIdentity(server)
        _ = await reauthenticate(server: server)
    }

    /// Mint a fresh api_key for the new account (Username & Password mode
    /// only -- API Key mode has no login to run), take a fresh capability
    /// snapshot, then bump `credentialGeneration` so the load orchestrator
    /// re-runs channels / EPG / VOD / DVR under the new identity.
    ///
    /// Returns nil on success, or a user-facing message the edit surface
    /// shows instead of dismissing.
    private static func reauthenticate(server: ServerConnection,
                                       onStep: ((PlaylistSaveStep) -> Void)? = nil) async -> String? {
        defer {
            // Bumped even when the re-auth failed. The account-scoped
            // snapshot was already cleared, so the cached channel and VOD
            // lists still belong to the old user and must not be shown; a
            // reload that fails is visibly broken, which is the correct
            // outcome for wrong credentials and is recoverable by fixing
            // them. Leaving the old data on screen is not.
            server.credentialGeneration &+= 1
            NotificationCenter.default.post(name: .dispatcharrCapabilitiesDidChange, object: nil)
        }

        guard server.type == .dispatcharrAPI else { return nil }

        if server.dispatcharrCredentialType == .usernamePassword {
            let username = server.username
            let mayUseStored = ProfileManager.shared.mayUseStoredSecret(server.id.uuidString, target: server.effectiveBaseURL)
            let password = StoredSecretRules.password(typed: TypedSecretFields.shared.typedPassword(server.id.uuidString, field: server.password), stored: server.effectivePassword,
                                                      mayUseStored: mayUseStored)
            if password.isEmpty, !mayUseStored {
                ProfileManager.shared.noteStoredSecretRefused(server.id.uuidString, .identityRepair)
                return StoredSecretCopy.typePasswordAtNewAddress
            }
            guard !username.isEmpty, !password.isEmpty else {
                debugLog("📺 [CRED] re-auth SKIP: Username & Password mode with an empty field")
                return "Enter the username and password for this server."
            }
            onStep?(.verify)
            var step = "sign-in"
            do {
                let pair = try await DispatcharrAPI.login(
                    baseURL: server.effectiveBaseURL,
                    username: username,
                    password: password,
                    userAgent: server.effectiveUserAgent
                )
                DispatcharrTokenStore.shared.store(serverID: server.id,
                                                   access: pair.access,
                                                   refresh: pair.refresh)
                let bearerAPI = DispatcharrAPI(baseURL: server.effectiveBaseURL,
                                               auth: .bearer(pair.access),
                                               userAgent: server.effectiveUserAgent)
                step = "user profile"
                let user = try await bearerAPI.fetchCurrentUser()
                server.apiKey = user.apiKey
                SyncManager.shared.saveCredentialsSynced(for: server)
                debugLog("📺 [CRED] re-auth OK: now connected as '\(user.username)' (was a different account)")
            } catch {
                debugLog("📺 [CRED] re-auth FAILED at \(step): \(error)")
                return shorten(DispatcharrDirectConnectError.userMessage(for: error, step: step))
            }
        }

        // Fresh capability snapshot for the NEW account, TTL ignored.
        await DispatcharrCapabilityProbe.refresh(server, reason: "credential-change")
        return nil
    }
}

// MARK: - Playlist host change

/// Editing a playlist's address (Remote URL or Local URL) to a different
/// host, scheme, or port.
///
/// Field report (Discord, 2026-10-14): a Dispatcharr playlist moved from a
/// LAN address to a public one behind an SSO reverse proxy did not work
/// until "Refresh Permissions" was tapped, even across relaunches. The edit
/// kept the playlist row (its id, favorites, recents, and DVR are all keyed
/// by it, which is correct) but also kept state that was learned against
/// the OLD host and is not re-learned on its own:
///  - the persisted auth header shape (`dispatcharrAuthMode`), discovered
///    against whatever sat in front of the old host; launch discovery only
///    runs while the field is empty, so it never re-ran;
///  - the process-local JWT pair and the memoized catch-up credentials;
///  - the capability snapshot read through the old host;
///  - cookies the old host set in the shared cookie store;
///  - the LAN probe's remembered candidate list (refreshed only on launch
///    and on a playlist count change), so a new Local URL was not probed;
///  - a live session whose stream URL embeds the old host.
///
/// `invalidate` drops all of that, re-discovers the header shape against
/// the new host, takes the same unthrottled capability probe "Refresh
/// Permissions" runs, and bumps `credentialGeneration` so the load
/// orchestrator refetches channels, guide, VOD, and DVR from the new host.
@MainActor
enum PlaylistHostChange {

    /// "scheme://host:port", lowercased, with the default port filled in.
    /// Empty for an empty or unparseable value. Shared with the profile
    /// sign-in hold (PlaylistRoute, Shared/Profiles/ProfileHostHold.swift).
    static func hostKey(_ raw: String) -> String { PlaylistRoute.hostKey(raw) }

    /// True when either route of the playlist now points somewhere else.
    static func hostChanged(oldBase: String, newBase: String,
                            oldLocal: String, newLocal: String) -> Bool {
        PlaylistRoute.changed(oldBase: oldBase, newBase: newBase, oldLocal: oldLocal, newLocal: newLocal)
    }

    static func invalidate(server: ServerConnection,
                           oldBase: String, oldLocal: String,
                           allServers: [ServerConnection]) async {
        var cleared: [String] = []

        // From now on a stream URL that still names the old address opens
        // without the key (StreamKeyGate.headersForOpen).
        DispatcharrKeyBroker.refreshKeyRoutes()
        cleared.append("stream key routes")

        // A live stream (or Dispatcharr proxy connection) opened against the
        // old host keeps that URL for its whole life.
        if server.isActive {
            PlayerSession.shared.stop()
            cleared.append("player session")
        }

        DispatcharrTokenStore.shared.clear(serverID: server.id)
        cleared.append("JWT pair")
        CatchupSupport.invalidateCredentials(serverID: server.id)
        cleared.append("catch-up credentials")

        // Cookies the old host(s) set (an SSO portal in front of the old
        // address, or Dispatcharr's own session cookie).
        let oldHosts = Set([oldBase, oldLocal].compactMap { raw -> String? in
            let key = hostKey(raw)
            guard !key.isEmpty, let url = URL(string: key) else { return nil }
            return url.host
        })
        let newHosts = server.ownHosts
        var cookieCount = 0
        if let cookies = HTTPCookieStorage.shared.cookies {
            for cookie in cookies {
                let domain = cookie.domain.lowercased()
                    .trimmingCharacters(in: CharacterSet(charactersIn: "."))
                guard oldHosts.contains(domain), !newHosts.contains(domain) else { continue }
                HTTPCookieStorage.shared.deleteCookie(cookie)
                cookieCount += 1
            }
        }
        cleared.append("\(cookieCount) cookie(s)")

        if server.type == .dispatcharrAPI {
            // Header shape learned against the old host. Re-discover it
            // against the new one right away rather than waiting for a
            // launch (discovery only runs while the field is empty).
            let previousMode = server.dispatcharrAuthMode
            server.dispatcharrAuthMode = ""
            cleared.append("auth header mode '\(previousMode.isEmpty ? "default" : previousMode)'")
        }

        // The new Local URL has never been probed, and the probe's candidate
        // list still holds the old one until the next launch.
        TVLANProbe.shared.probe(servers: allServers)
        cleared.append("LAN probe candidates")

        debugLog("[PLAYLIST] host changed \(hostKey(oldBase))\(oldLocal.isEmpty ? "" : " (local \(hostKey(oldLocal)))")"
                 + " -> \(hostKey(server.baseURL))\(server.localURL.isEmpty ? "" : " (local \(hostKey(server.localURL)))")"
                 + ": cleared \(cleared.joined(separator: ", ")) server=\(server.name)")

        guard server.type == .dispatcharrAPI else {
            server.credentialGeneration &+= 1
            return
        }

        // Re-authenticate against the new host before anything else loads.
        if server.dispatcharrCredentialType == .usernamePassword {
            // Only a password the user typed in this save: the new address is not
            // proven yet, so the saved one stays here (StoredSecretRules).
            let password = StoredSecretRules.password(
                typed: TypedSecretFields.shared.typedPassword(server.id.uuidString, field: server.password),
                stored: server.effectivePassword,
                mayUseStored: ProfileManager.shared.mayUseStoredSecret(server.id.uuidString, target: server.effectiveBaseURL))
            if password.isEmpty { ProfileManager.shared.noteStoredSecretRefused(server.id.uuidString, .hostChangeSignIn) }
            if !server.username.isEmpty, !password.isEmpty,
               let pair = try? await DispatcharrAPI.login(baseURL: server.effectiveBaseURL,
                                                         username: server.username,
                                                         password: password,
                                                         userAgent: server.effectiveUserAgent) {
                DispatcharrTokenStore.shared.store(serverID: server.id,
                                                   access: pair.access,
                                                   refresh: pair.refresh)
                debugLog("[PLAYLIST] host change: signed in again at the new host (server=\(server.name))")
            } else {
                debugLog("[PLAYLIST] host change: sign-in at the new host failed; the 401 path re-mints later (server=\(server.name))")
            }
        }
        let api = DispatcharrAPI(baseURL: server.effectiveBaseURL,
                                 auth: .apiKey(server.baseApiKey),
                                 userAgent: server.effectiveUserAgent,
                                 authMode: server.dispatcharrHeaderMode)
        if let info = try? await api.verifyConnection() {
            if let mode = info.discoveredAuthMode {
                server.dispatcharrAuthMode = mode.rawValue
            }
            debugLog("[PLAYLIST] host change: new host verified, auth header mode "
                     + "'\(server.dispatcharrAuthMode.isEmpty ? "default" : server.dispatcharrAuthMode)' (server=\(server.name))")
        } else {
            debugLog("[PLAYLIST] host change: verifying the new host failed; auth header mode left at default (server=\(server.name))")
        }

        // Exactly what "Refresh Permissions" runs: unthrottled, waits for an
        // in-flight pass.
        _ = await DispatcharrCapabilityProbe.refresh(server, reason: "playlist host change",
                                                     waitIfInFlight: true)
        server.credentialGeneration &+= 1
    }
}

// MARK: - Profiles (Android DispatcharrClient listUsers, generateUserApiKey, revokeUserApiKey)

/// One row of GET /api/accounts/users/ (admin only). Android DispatcharrUserSummary.
struct DispatcharrUserSummary: Decodable, Equatable, Sendable {
    let id: Int
    let username: String
    /// Returned to admins by Dispatcharr; nil or blank when the user never minted a key.
    let apiKey: String?
    let userLevel: Int?
    let isSuperuser: Bool
    let isStaff: Bool
    /// Assigned Channel Profile ids; empty = All channels.
    let channelProfiles: [Int]

    init(id: Int, username: String, apiKey: String? = nil, userLevel: Int? = nil,
         isSuperuser: Bool = false, isStaff: Bool = false, channelProfiles: [Int] = []) {
        self.id = id
        self.username = username
        self.apiKey = apiKey
        self.userLevel = userLevel
        self.isSuperuser = isSuperuser
        self.isStaff = isStaff
        self.channelProfiles = channelProfiles
    }

    private enum CodingKeys: String, CodingKey {
        case id, username
        case apiKey = "api_key"
        case userLevel = "user_level"
        case isSuperuser = "is_superuser"
        case isStaff = "is_staff"
        case channelProfiles = "channel_profiles"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(Int.self, forKey: .id)
        username = try c.decode(String.self, forKey: .username)
        apiKey = try? c.decodeIfPresent(String.self, forKey: .apiKey)
        userLevel = try? c.decodeIfPresent(Int.self, forKey: .userLevel)
        isSuperuser = (try? c.decodeIfPresent(Bool.self, forKey: .isSuperuser)) ?? false
        isStaff = (try? c.decodeIfPresent(Bool.self, forKey: .isStaff)) ?? false
        channelProfiles = (try? c.decodeIfPresent([Int].self, forKey: .channelProfiles)) ?? []
    }
}

extension DispatcharrAPI {
    private func profilesRequest(_ method: String, _ path: String, body: [String: Any]? = nil) throws -> URLRequest {
        var request = URLRequest(url: try appDataURL(path: path), timeoutInterval: 20)
        request.httpMethod = method
        appDataHeaders.forEach { request.setValue($1, forHTTPHeaderField: $0) }
        if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        return request
    }

    private static func reason(_ data: Data) -> String? {
        guard let o = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
        return (o["detail"] as? String) ?? (o["error"] as? String)
    }

    /// Profiles > Add Profile: GET /api/accounts/users/ with the ADMIN key.
    /// Accepts a bare array or a paginated {"results": [...]} body. A non-admin key answers 403.
    func listUsers() async throws -> [DispatcharrUserSummary] {
        let (data, response) = try await dataWithJWTRetry(for: profilesRequest("GET", "/api/accounts/users/"))
        let status = (response as? HTTPURLResponse)?.statusCode ?? -1
        guard (200...299).contains(status) else { throw DispatcharrDirectConnectError.transport("Users list: HTTP \(status)") }
        let root = try? JSONSerialization.jsonObject(with: data)
        let rows = (root as? [Any]) ?? ((root as? [String: Any])?["results"] as? [Any]) ?? []
        return rows.compactMap { row in
            guard let d = try? JSONSerialization.data(withJSONObject: row) else { return nil }
            return try? JSONDecoder().decode(DispatcharrUserSummary.self, from: d)
        }
    }

    /// Profiles > Enable API access (admin only): POST /api/accounts/api-keys/generate/
    /// with {"user_id": id} mints a key for that user (a second call overwrites it).
    /// Dispatcharr answers 201 {"key", "user"}; 403 for a non-admin, 404 for an unknown user.
    /// Returns the raw key. The key is a credential: never log it.
    func generateUserApiKey(userId: Int) async throws -> String {
        let (data, response) = try await dataWithJWTRetry(for: profilesRequest("POST", "/api/accounts/api-keys/generate/", body: ["user_id": userId]))
        let status = (response as? HTTPURLResponse)?.statusCode ?? -1
        guard (200...299).contains(status) else {
            throw DispatcharrDirectConnectError.transport("Enable API access: HTTP \(status)" + (Self.reason(data).map { " (\($0))" } ?? ""))
        }
        let o = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        func str(_ x: [String: Any]?, _ k: String) -> String? { (x?[k] as? String).flatMap { $0.isEmpty ? nil : $0 } }
        guard let key = str(o, "key") ?? str(o, "api_key") ?? str(o?["user"] as? [String: Any], "api_key") else {
            throw DispatcharrDirectConnectError.transport("Enable API access: the server sent no key")
        }
        return key
    }

    /// Profiles > Channel Profiles (admin only): PATCH /api/accounts/users/<id>/
    /// with {"channel_profiles": [ids]} (empty = All channels).
    func patchUserChannelProfiles(userId: Int, ids: [Int]) async throws {
        let (data, response) = try await dataWithJWTRetry(for: profilesRequest("PATCH", "/api/accounts/users/\(userId)/", body: ["channel_profiles": ids]))
        let status = (response as? HTTPURLResponse)?.statusCode ?? -1
        guard (200...299).contains(status) else {
            throw DispatcharrDirectConnectError.transport("Channel Profiles: HTTP \(status)" + (Self.reason(data).map { " (\($0))" } ?? ""))
        }
    }

    /// Profiles > Enable API access off (admin only): POST /api/accounts/api-keys/revoke/
    /// with {"user_id": id} clears that user's key (Dispatcharr answers {"success": true}).
    func revokeUserApiKey(userId: Int) async throws {
        let (data, response) = try await dataWithJWTRetry(for: profilesRequest("POST", "/api/accounts/api-keys/revoke/", body: ["user_id": userId]))
        let status = (response as? HTTPURLResponse)?.statusCode ?? -1
        guard (200...299).contains(status) else {
            throw DispatcharrDirectConnectError.transport("Revoke API access: HTTP \(status)" + (Self.reason(data).map { " (\($0))" } ?? ""))
        }
    }
}
