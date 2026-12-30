import Foundation
import ObjectiveC
import CoreFoundation
import CommonCrypto
import Security

/// Main-thread business facade. Reuses the tracker's installation identity; tokens persist in the installation-scoped Keychain.
public final class MpClient {
    private let paymentEnvironment: String
    private let guestRestoreMode: String?
    private let autoGuestLogin: Bool
    private var autoGuestEligible=false
    private var autoStartupCancelled=false
    public private(set) var initializationError: Error?
    public var onInitializationError: ((Error)->Void)?
    private var initializationWaiters: [(Result<[String:Any],Error>)->Void]=[]
    private var guestLoginWaiters: [(Result<[String:Any],Error>)->Void]=[]
    public func initializeSession(completion:@escaping(Result<[String:Any],Error>)->Void){
        precondition(Thread.isMainThread)
        initializationWaiters.append(completion);guard initializationWaiters.count==1 else{return}
        func finish(_ result:Result<[String:Any],Error>){let callbacks=self.initializationWaiters;self.initializationWaiters=[];callbacks.forEach{$0(result)}}
        if hasSession {refresh(completion:finish)}
        else if !guestLoginWaiters.isEmpty || (autoGuestEligible && !autoStartupCancelled){loginGuest(completion:finish)}
        else {finish(.failure(failure(sessionStorageError == nil ? "Login required" : "Token cache unavailable")))}
    }
    private let apiBase: String
    private let baseContext: [String: Any]
    private var context: [String: Any] {
        return baseContext.merging(tracker.ruleContextSnapshot().mapValues { $0 as Any }) { _, new in new }
    }
    private let tracker: MpTracker
    private var token: String?
    private let handoffStore: MpSessionStore
    private let lastLinkStore: MpSessionStore
    weak var adjustRoutes: MpAdjustRoutes?
    var hasConfiguredRoutes = false
    private let sessionStore: MpSessionStore
    public private(set) var sessionStorageError: String?
    public var hasSession: Bool { token != nil }
    public var onSessionChanged: (() -> Void)?
    private var renewalWaiters: [(Result<[String: Any], Error>) -> Void] = []
    private var renewing = false
    public struct AccountDeletedRecovery: LocalizedError {
        public let configuration: [String: Any]
        public let code = 40108
        public let sessionRecovered = true
        public var errorDescription: String? { "Account deleted; a new guest session is ready. Retry the operation explicitly." }
    }
    private var recoveringDeleted = false
    private func recoverDeletedSession(completion: @escaping (Result<[String: Any], Error>) -> Void) {
        guard !recoveringDeleted, let source=token else {completion(.failure(failure("Replacement session unavailable")));return}
        recoveringDeleted=true
        func finish(_ result: Result<[String: Any], Error>) { self.recoveringDeleted=false;completion(result) }
        var expected=epoch+1;setSession(source)
        guard epoch==expected,token==source else {finish(.failure(failure("Session changed; discarded recovery")));return}
        post("/api/v1/client/accounts/recover-deleted",body:["device":accountBody(),"deletedToken":source],authenticated:false){result in
            do {
                let login=try result.get();try self.validateGuestRestore(login)
                guard let next=login["accessToken"] as? String,!next.isEmpty else {throw self.failure("Missing access token")}
                expected=self.epoch+1;self.setSession(next)
                guard self.epoch==expected,self.token==next else {throw self.failure("Session changed; discarded recovery")}
                self.refresh(completion:finish)
            }catch{finish(.failure(error))}
        }
    }
    private var epoch = 0
    private var sequence = 0
    public init(apiBase: String, appCode: String, versionCode: Int? = nil, paymentChannel: String? = nil, contextFields: [String: String] = [:], paymentEnvironment: String = "production", tracker: MpTracker = .shared, guestRestoreMode: String? = nil, autoGuestLogin: Bool = true, monitoringConsent: Bool = true) {
        precondition(guestRestoreMode == nil || guestRestoreMode == "same_user_restricted", "Unsupported guestRestoreMode")
        self.guestRestoreMode = guestRestoreMode
        self.autoGuestLogin = autoGuestLogin
        let actualCode = DeviceInfo.shared.versionCode
        precondition(versionCode == nil || versionCode == actualCode, "versionCode differs from CFBundleVersion")
        let versionCode = actualCode
        precondition(Thread.isMainThread && MpTracker.shared.isStarted && versionCode >= 0 && versionCode <= Int(Int32.max) && !DeviceInfo.shared.deviceId.isEmpty, "Start MpTracker before MpClient")
        precondition(["production", "sandbox"].contains(paymentEnvironment))
        self.paymentEnvironment = paymentEnvironment
        self.apiBase = apiBase.hasSuffix("/") ? String(apiBase.dropLast()) : apiBase
        self.tracker = tracker
        var body: [String: Any] = ["appCode": appCode, "platform": 1, "versionCode": versionCode, "deviceId": DeviceInfo.shared.deviceId]
        if let channel = paymentChannel { body["paymentChannel"] = channel }
        tracker.entryAds = [:]
        tracker.attributionOwner = attributionOwner
        tracker.adjustAds = [:]
        tracker.setRuleContext(contextFields.filter { ["country", "language", "channel", "adGroup", "adCreative"].contains($0.key) }.mapValues { $0 as Any })
        baseContext = body
        var sessionScope = [self.apiBase, appCode, "1", DeviceInfo.shared.deviceId]
        if !DeviceInfo.shared.sessionScope.isEmpty { sessionScope.append(DeviceInfo.shared.sessionScope) }
        sessionStore = MpSessionStore(scope: sessionScope)
        handoffStore = MpSessionStore(scope: sessionScope + ["handoff"])
        lastLinkStore = MpSessionStore(scope: sessionScope + ["consumedAdjustCode"])
        do { token = try sessionStore.read() } catch { token = nil; sessionStorageError = "Token cache unavailable" }
        tracker.runtimeFields = ["user_id": "", "ab_snapshot": "{}", "config_version": ""]
        if tracker.collectionEndpoint == self.apiBase {
            tracker.setCollectionTokenProvider { [weak self] in self?.token }
        } else { tracker.setCollectionTokenProvider(nil) }
        autoGuestEligible=token == nil && sessionStorageError == nil
        tracker.refreshAttribution = { [weak self] in self?.readAttribution() }
        if monitoringConsent {
            adjustReader = Self.readAdjustAdid
            readAttribution()
            if token != nil { syncAdjust() }
        }
        let startupEpoch=epoch,startupSequence=sequence
        if autoGuestLogin {DispatchQueue.main.async{[weak self] in
            guard let self=self,self.epoch==startupEpoch,self.sequence==startupSequence,!self.autoStartupCancelled,
                  self.startupHandoff == nil, self.restoringCode == nil else{return}
            self.initializeSession{result in if case .failure(let error)=result{self.initializationError=error;self.onInitializationError?(error)}}
        }}
    }
    public func setSession(_ accessToken: String?) {
        precondition(Thread.isMainThread)
        resetAttribution()
        if token != nil { tracker.entryAds = [:] }
        epoch += 1; sequence += 1; token = accessToken.flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 }
        if adjustReader != nil { syncAdjust() }
        do { try sessionStore.write(token); sessionStorageError = nil }
        catch { sessionStorageError = "Token cache unavailable"; try? sessionStore.write(nil) }
        tracker.runtimeFields = ["user_id": "", "ab_snapshot": "{}", "config_version": ""]
        if token != nil { readAttribution() }
        onSessionChanged?()
    }
    public func clearLocalSession() { tracker.entryAds = [:]; tracker.cancelStartupIdentity(); setSession(nil) }
    private func failure(_ message: String) -> NSError { NSError(domain: "MpClient", code: 1, userInfo: [NSLocalizedDescriptionKey: message]) }
    private func validateGuestRestore(_ login: [String: Any]) throws {
        if let requested = guestRestoreMode, login["guestRestoreMode"] as? String != requested {
            throw failure("Server does not support requested guestRestoreMode")
        }
    }
    public typealias AdjustReader = (@escaping (String?) -> Void) -> Void
    private static func readAdjustAdid(_ done: @escaping (String?) -> Void) {
        let selector = NSSelectorFromString("adidWithCompletionHandler:")
        guard let cls = NSClassFromString("Adjust"),
              let method = class_getClassMethod(cls, selector) else { done(nil); return }
        typealias Callback = @convention(block) (NSString?) -> Void
        typealias Getter = @convention(c) (AnyObject, Selector, Callback) -> Void
        let callback: Callback = { value in done(value as String?) }
        unsafeBitCast(method_getImplementation(method), to: Getter.self)(cls as AnyObject, selector, callback)
    }
    private var adjustReader: AdjustReader?
    private var adjustRun = 0
    public func bindAdjustAdid(_ reader: AdjustReader?) {
        precondition(Thread.isMainThread)
        adjustReader = reader
        if reader == nil { resetAttribution() }
        else { readAttribution() }
        syncAdjust()
    }
    private let attributionOwner = UUID()
    private var attributionGeneration = 0
    private var attributionRead = 0
    private var attributionRequest = 0
    private var attributionUser: String?
    private var attributionBusy = false
    private var deliveredAttribution: [String:String]?
    private var canReadAttribution: Bool {
        adjustReader != nil && tracker.attributionOwner == attributionOwner
    }
    private func resetAttribution() {
        attributionGeneration += 1
        attributionRead += 1
        attributionUser = nil
        deliveredAttribution = nil
        attributionBusy = false
        if tracker.attributionOwner == attributionOwner { tracker.adjustAds = [:] }
    }
    private func acceptCachedLink(_ url: URL) {
        guard canReadAttribution, !autoStartupCancelled, restoringCode == nil else { return }
        if hasConfiguredRoutes {
            adjustRoutes?.receive(url,cached:true)
        } else if let app = baseContext["appCode"] as? String,
                  let target = MpAdjustRoutes.automaticTarget(url,app:app) {
            _ = receiveAdjustLink(url,target:target,cached:true) { [weak self] result in
                if case .failure(let error) = result { self?.onInitializationError?(error) }
            }
        }
    }
    func readAttribution() {
        guard canReadAttribution else { return }
        attributionRead += 1
        let read = attributionRead
        for seconds in [0,3,15,60,300] {
            DispatchQueue.main.asyncAfter(deadline:.now() + .seconds(seconds)) { [weak self] in
                guard let self = self, self.canReadAttribution, self.attributionRead == read else { return }
                self.attributionRequest += 1
                let request = self.attributionRequest
                MpAdjustAttribution.lastLink { [weak self] url in
                    DispatchQueue.main.async { [weak self] in
                        guard let self = self, self.attributionRead == read else { return }
                        self.acceptCachedLink(url)
                    }
                }
                MpAdjustAttribution.read { [weak self] fields, url in
                    DispatchQueue.main.async { [weak self] in
                        guard let self = self, self.attributionRead == read, self.attributionRequest == request else { return }
                        if let url = url { self.acceptCachedLink(url) }
                        self.acceptAttribution(fields)
                    }
                }
                self.syncAttribution()
            }
        }
    }
    func acceptAttribution(_ fields: [String:String]) {
        precondition(Thread.isMainThread)
        guard canReadAttribution, !fields.isEmpty,
              let merged = MpAdjustAttribution.merge(tracker.adjustAds, fields) else { return }
        attributionRequest += 1
        tracker.adjustAds = merged
        syncAttribution()
    }
    private func syncAttribution() {
        guard canReadAttribution, token != nil, !attributionBusy, restoringCode == nil else { return }
        var body = tracker.adjustFields()
        guard !body.isEmpty else { return }
        let generation = attributionGeneration
        let current = tracker.runtimeFields["user_id"] as? String ?? ""
        let user = current.isEmpty ? (attributionUser ?? "") : current
        if user.isEmpty {
            attributionBusy = true
            post("/api/v1/client/accounts/current", body:[:], authenticated:true, background:true) { [weak self] result in
                guard let self = self, self.canReadAttribution, self.attributionGeneration == generation else { return }
                self.attributionBusy = false
                if case .success(let account) = result, let uid = account["userId"] as? String, !uid.isEmpty {
                    self.attributionUser = uid
                    self.syncAttribution()
                }
            }
            return
        }
        body["userId"] = user
        guard deliveredAttribution != body else { return }
        attributionBusy = true
        post(MpAdjustAttribution.path, body:body, authenticated:true, background:true) { [weak self] result in
            guard let self = self, self.canReadAttribution, self.attributionGeneration == generation else { return }
            self.attributionBusy = false
            if case .success = result {
                self.deliveredAttribution = body
                self.syncAttribution()
            }
        }
    }
    private func syncAdjust() {
        adjustRun += 1
        guard let session = token else { return }
        let run = adjustRun
        let upload: (String?) -> Void = { [weak self] id in
            guard let self = self, self.adjustRun == run, self.token == session else { return }
            var body: [String: Any] = ["platform": 1, "consent": id != nil]
            body["appCode"] = self.context["appCode"]
            body["adjustAdid"] = id
            self.post("/api/v1/client/commerce/monitoring/native", body: body, authenticated: true) { result in
                if case .success(let data) = result, self.adjustRun == run,
                   id == nil || (data["registered"] as? Bool) == true { self.adjustRun += 1 }
            }
        }
        guard adjustReader != nil else { upload(nil); return }
        for delay in [0,3,15,60,300] {
            DispatchQueue.main.asyncAfter(deadline: .now() + .seconds(delay)) { [weak self] in
                guard let self = self, self.adjustRun == run, self.token == session else { return }
                self.adjustReader? { id in
                    guard let id = id, id.range(of: "^[a-fA-F0-9]{32}$", options: .regularExpression) != nil else { return }
                    DispatchQueue.main.async { upload(id) }
                }
            }
        }
    }
    private func post(_ path: String, body: [String: Any], authenticated: Bool, background: Bool = false, completion: @escaping (Result<[String: Any], Error>) -> Void) {
        precondition(Thread.isMainThread)
        let generation = epoch
        guard !authenticated || token != nil else { completion(.failure(failure("Login required"))); return }
        guard let url = URL(string: apiBase + path) else { completion(.failure(failure("Invalid API URL"))); return }
        var request = URLRequest(url: url, timeoutInterval: 15)
        request.setValue(paymentEnvironment, forHTTPHeaderField: "X-Payment-Environment")
        request.httpMethod = "POST"; request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if authenticated, let credential = token { request.setValue("Bearer " + credential, forHTTPHeaderField: "Authorization") }
        var payload = body
        if !background && ((path.hasPrefix("/api/v1/client/accounts/") && path != "/api/v1/client/accounts/recover-deleted") || path == "/api/v1/client/users/login/guest") {
            // The configured option, including its absence, takes precedence over caller proof fields.
            payload["guestRestoreMode"] = guestRestoreMode
        }
        do { request.httpBody = try JSONSerialization.data(withJSONObject: payload) }
        catch { completion(.failure(error)); return }
        URLSession.shared.dataTask(with: request) { data, response, error in
            DispatchQueue.main.async {
                guard generation == self.epoch else { completion(.failure(self.failure("Session changed; discarded response"))); return }
                do {
                    if let error = error { throw error }
                    if !background, path != "/api/v1/client/commerce/monitoring/native", authenticated,let data=data,let object=(try? JSONSerialization.jsonObject(with:data)) as? [String:Any],object["code"] as? Int==40108 {
                        self.recoverDeletedSession { result in completion(result.flatMap { .failure(AccountDeletedRecovery(configuration:$0)) }) };return
                    }
                    if !background, path != "/api/v1/client/commerce/monitoring/native", authenticated, let status = response as? HTTPURLResponse, status.statusCode == 401 { self.autoGuestEligible=false;self.clearLocalSession(); throw self.failure("Login expired") }
                    guard let data = data, let status = response as? HTTPURLResponse,
                          let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw self.failure("Invalid response") }
                    if !background && path != "/api/v1/client/commerce/monitoring/native" && authenticated && (status.statusCode == 401 || object["code"] as? Int == 40101 || object["code"] as? Int == 40302) { self.autoGuestEligible=false;self.clearLocalSession() }
                    guard (200..<300).contains(status.statusCode), object["code"] as? Int == 0,
                          let value = object["data"] as? [String: Any] else { throw self.failure(object["message"] as? String ?? "Request failed") }
                    completion(.success(value))
                } catch { completion(.failure(error)) }
            }
        }.resume()
    }
    public func loginGuest(completion: @escaping (Result<[String: Any], Error>) -> Void) {
        guestLoginWaiters.append(completion);guard guestLoginWaiters.count==1 else{return}
        loginGuestImpl {result in let callbacks=self.guestLoginWaiters;self.guestLoginWaiters=[];callbacks.forEach{$0(result)}}
    }
    private func loginGuestImpl(completion: @escaping (Result<[String: Any], Error>) -> Void) {
        if guestRestoreMode == nil { setSession(nil) }
        post("/api/v1/client/users/login/guest", body: accountBody(), authenticated: false) { result in
            switch result {
            case .success(let login):
                do { try self.validateGuestRestore(login) } catch { completion(.failure(error)); return }
                guard let token = login["accessToken"] as? String, !token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { completion(.failure(self.failure("Missing access token"))); return }
                self.autoGuestEligible=false;self.setSession(token); self.refresh(completion: completion)
            case .failure(let error): completion(.failure(error))
            }
        }
    }
    private func accountBody(_ fields: [String: Any] = [:]) -> [String: Any] {
        var body: [String: Any] = ["appCode": context["appCode"]!, "deviceId": context["deviceId"]!, "platform": "ios"]
        if let country = context["country"] { body["country"] = country }; fields.forEach { body[$0.key] = $0.value }; body["appCode"] = context["appCode"]!; body["deviceId"] = context["deviceId"]!; body["platform"] = "ios"; body["guestRestoreMode"] = guestRestoreMode; body["channel"] = context["channel"] ?? "organic"; return body
    }
    private func changeAccount(_ path: String, fields: [String: Any] = [:], authenticated: Bool = true, completion: @escaping (Result<[String: Any], Error>) -> Void) {
        if !authenticated {autoStartupCancelled=true;if !guestLoginWaiters.isEmpty{setSession(token)}}
        post("/api/v1/client/accounts/" + path, body: accountBody(fields), authenticated: authenticated) { result in
            if path=="session/refresh",case .failure(let error)=result,let recovery=error as? AccountDeletedRecovery {completion(.success(recovery.configuration));return}
            switch result {
            case .success(let login):
                do { try self.validateGuestRestore(login) } catch { completion(.failure(error)); return }
                guard let token = login["accessToken"] as? String, !token.isEmpty else { completion(.failure(self.failure("Missing access token"))); return }
                self.setSession(token); self.refresh(completion: completion)
            case .failure(let error): completion(.failure(error))
            }
        }
    }
    private func handoff(_ action: String, fields: [String: Any] = [:], authenticated: Bool = false, completion: @escaping (Result<[String: Any], Error>) -> Void) {
        post("/api/v1/client/handoff/" + action, body: accountBody(fields), authenticated: authenticated, background: action == "claim", completion: completion)
    }
    public func getAppHandoffSource(completion: @escaping (Result<[String: Any], Error>) -> Void) { handoff("current", authenticated:true, completion:completion) }
    public func handoffConfig(completion: @escaping (Result<[String: Any], Error>) -> Void) { handoff("config", completion: completion) }
    private func handoffHash(_ value: String) -> String {
        let bytes=Array(value.utf8);var digest=[UInt8](repeating:0,count:Int(CC_SHA256_DIGEST_LENGTH))
        bytes.withUnsafeBytes { pointer in _ = CC_SHA256(pointer.baseAddress, CC_LONG(bytes.count), &digest) }
        return digest.map {String(format:"%02x",$0)}.joined()
    }
    private func pendingHandoff() throws -> [String: Any] {
        guard let value=try handoffStore.read(),let data=value.data(using:.utf8),let object=try JSONSerialization.jsonObject(with:data) as? [String: Any] else {throw failure("No pending handoff")};return object
    }
    private func saveHandoff(_ value: [String: Any]?) throws {
        guard let value=value else {try handoffStore.write(nil);return}
        let data=try JSONSerialization.data(withJSONObject:value);guard let text=String(data:data,encoding:.utf8) else {throw failure("Pending storage failed")};try handoffStore.write(text)
    }
    private func handoffBody(_ p: [String: Any]) -> [String: Any] { ["claimId":p["claimId"] ?? "","verifier":p["verifier"] ?? ""] }
    /// Pass both cold-start and running-app URLs, or the provider's resolved callback payload.
    public func resolveAppHandoff(_ url: URL?, provider: String? = nil, payload: [String: Any] = [:], completion: @escaping (Result<[String: Any], Error>) -> Void) {
        handoffConfig { result in
            do {
                let config=try result.get();guard config["protocolVersion"] as? Int == 1,config["enabled"] as? Bool == true else {throw self.failure("Handoff unavailable")}
                var id: String?
                if let provider=provider {
                    guard provider == config["provider"] as? String,["appsflyer","adjust"].contains(provider),let parameter=config["parameter"] as? String else {throw self.failure("Provider mismatch")}
                    if provider == "appsflyer" {id=payload[parameter] as? String}
                    else if let url=url {id=URLComponents(url:url,resolvingAgainstBaseURL:false)?.queryItems?.first(where:{$0.name==parameter})?.value}
                } else {
                    guard let url=url,let baseText=config["baseUrl"] as? String,let base=URL(string:baseText) else {throw self.failure("Invalid URL")}
                    let items=URLComponents(url:url,resolvingAgainstBaseURL:false)?.queryItems ?? []
                    let scheme=config["scheme"] as? String ?? ""
                    let custom = !scheme.isEmpty && url.scheme == scheme && url.host == "handoff"
                    let allowed: Bool
                    if custom {allowed = items.first(where:{$0.name=="appCode"})?.value == (self.context["appCode"] as? String)}
                    else {allowed = url.scheme == "https" && url.host == base.host && url.port == base.port && url.path == "/api/v1/public/handoff/" + (self.context["appCode"] as? String ?? "")}
                    guard allowed else {throw self.failure("Untrusted handoff URL")}
                    id=items.first(where:{$0.name=="handoffId"})?.value
                }
                guard let id=id,id.range(of:"^[A-Za-z0-9_-]{20,64}$",options:.regularExpression) != nil else {throw self.failure("Missing handoff context")}
                self.handoff("resolve",fields:["handoffId":id]) { resolved in completion(resolved.map {var data=$0;data["handoffId"]=id;return data}) }
            } catch {completion(.failure(error))}
        }
    }
    public var onUserChanged: ((String?, String) -> Void)?
    private var startupHandoff: ((Result<[String:Any],Error>) -> Void)?
    private var restoringCode: String?
    private var restoreCallbacks: [(Result<[String:Any],Error>) -> Void] = []

    public func initializeWithHandoff(completion: @escaping (Result<[String:Any],Error>) -> Void) {
        precondition(Thread.isMainThread)
        guard startupHandoff == nil, restoringCode == nil else {
            completion(.failure(failure("Initialize only once"))); return
        }
        if hasSession { initializeSession(completion:completion); return }
        startupHandoff = completion
        DispatchQueue.main.asyncAfter(deadline:.now() + 2) { [weak self] in
            guard let self = self, let pending = self.startupHandoff else { return }
            self.startupHandoff = nil
            self.initializeSession(completion:pending)
        }
    }

    /// Register before Adjust initialization. The host keeps its original delegate.
    public func initializeWithAdjustLinks(target: String, subscribe: (@escaping (URL) -> Void) -> Void,
                                          onLink: @escaping (Result<[String:Any],Error>) -> Void,
                                          onReady: @escaping (Result<[String:Any],Error>) -> Void) {
        hasConfiguredRoutes = true
        initializeWithHandoff(completion: onReady)
        subscribe { [weak self] url in
            _ = self?.handleAdjustLink(url, target: target, completion: onLink)
        }
    }

    private var lastAdjustDigest: String?
    /// Forward Universal Links, URL schemes and Adjust deferred callbacks here.
    @discardableResult
    public func handleAdjustLink(_ input: URL, target: String,
                                 completion: @escaping (Result<[String:Any],Error>) -> Void) -> Bool {
        receiveAdjustLink(input, target:target, cached:false, completion:completion)
    }
    func receiveAdjustLink(_ input: URL, target: String, cached: Bool,
                           completion: @escaping (Result<[String:Any],Error>) -> Void) -> Bool {
        guard input.absoluteString.utf8.count <= 8192, input.user == nil, input.password == nil,
              let outer = URLComponents(url: input, resolvingAgainstBaseURL: false) else { return false }
        let items = outer.queryItems ?? []
        let links = items.filter { ["deep_link","adj_deep_link"].contains($0.name) }
        guard links.count <= 1, links.isEmpty || (outer.fragment == nil && links[0].value != nil &&
            !items.contains(where: { $0.name == "mp_handoff" })) else { return false }
        let raw = links.first?.value ?? input.absoluteString
        guard raw.prefix(while:{ $0 != "?" && $0 != "#" }) == target,
              let uri = URLComponents(string:raw), let scheme = uri.scheme, uri.host != nil, uri.user == nil,
              !["http","file","javascript","data","intent","content","about"].contains(scheme.lowercased()),
              let app = baseContext["appCode"] as? String else { return false }
        let fields = uri.queryItems ?? []
        let apps = fields.filter { $0.name == "appCode" }
        guard !fields.contains(where: { ["deep_link","adj_deep_link"].contains($0.name) }),
              (apps.count == 1 && apps.first?.value == app) ||
                (apps.isEmpty && hasConfiguredRoutes && adjustRoutes != nil) else { return false }
        if !links.isEmpty {
            let outside = items.filter { $0.name == "appCode" }
            guard outside.isEmpty || (outside.count == 1 && outside.first?.value == app) else { return false }
        }
        var codes = fields.filter { $0.name == "mp_handoff" }.map { $0.value ?? "" }
        if let fragment = uri.percentEncodedFragment, fragment.hasPrefix("mp_handoff=") {
            codes.append(String(fragment.dropFirst("mp_handoff=".count)))
        } else if uri.fragment != nil { return false }
        let ads = MpAdjustRoutes.ads(items) ?? MpAdjustRoutes.ads(fields)
        if codes.isEmpty && uri.fragment == nil {
            if let ads = ads {
                DispatchQueue.main.async { [weak self] in
                    guard let self = self, ["","organic","direct"].contains(
                        (self.context["channel"] as? String ?? "").lowercased()) else { return }
                    self.tracker.entryAds = ads

                }
            }
        }
        guard codes.count == 1, let code = codes.first,
              code.range(of:"^[A-Za-z0-9_-]{20,64}$", options:.regularExpression) != nil else { return false }
        let receivedEpoch = epoch
        DispatchQueue.main.async { [weak self] in
            guard let self = self, self.epoch == receivedEpoch, self.tracker.attributionOwner == self.attributionOwner,
                  self.restoringCode == nil else { return }
            let digest = self.handoffHash(code)
            guard self.lastAdjustDigest != digest else { return }
            let history: [String]
            do { history = (try self.lastLinkStore.read() ?? "").components(separatedBy:",").filter { !$0.isEmpty } }
            catch { return }
            if cached {
                guard self.canReadAttribution, !self.autoStartupCancelled, self.lastAdjustDigest == nil,
                      !history.contains(digest) else { return }
                guard self.lastCacheAttempt != digest else { return }
                self.lastCacheAttempt = digest
            }
            self.restoreByHandoffCode(code) { result in
                if case .success = result {
                    try? self.lastLinkStore.write(([digest] + Array(history.prefix(63))).joined(separator:","))
                    self.lastAdjustDigest = digest
                    self.tracker.entryAds = [:]
                    if ["","organic","direct"].contains((self.context["channel"] as? String ?? "").lowercased()) {
                        self.tracker.entryAds = ads?.filter { !$0.value.contains(code) } ?? [:]
                    }
                }
                completion(result)
            }
        }
        return true
    }
    private var lastCacheAttempt: String?

    public func restoreByHandoffCode(_ code: String, confirmPaidSwitch: Bool = false,
                                     completion: @escaping (Result<[String:Any],Error>) -> Void) {
        precondition(Thread.isMainThread)
        guard code.range(of:"^[A-Za-z0-9_-]{20,64}$",options:.regularExpression) != nil,
              sessionStorageError == nil, restoringCode == nil || restoringCode == code else {
            completion(.failure(failure("Invalid code, unavailable storage or conflicting handoff"))); return
        }
        restoreCallbacks.append(completion)
        guard restoringCode == nil else { return }
        restoringCode = code
        if let pending = startupHandoff { restoreCallbacks.append(pending); startupHandoff = nil }
        func finish(_ result:Result<[String:Any],Error>){
            let listeners = self.restoreCallbacks
            self.restoreCallbacks = []; self.restoringCode = nil
            listeners.forEach { $0(result) }
            self.syncAttribution()
        }
        func start(){
            self.beginAppHandoff(code) { result in
                do {
                    let claim = try result.get()
                    guard claim["delayedHandoff"] as? Bool == true else { throw self.failure("Server upgrade required") }
                    if claim["currentAccountType"] as? String == "registered" { throw self.failure("Cannot switch a registered account") }
                    if claim["currentAccountType"] as? String == "same" {
                        self.cancelAppHandoff { cancelled in
                            switch cancelled {
                            case .success: self.getAccount(completion:finish)
                            case .failure(let error): finish(.failure(error))
                            }
                        }
                        return
                    }
                    self.completeHandoff(switchConfirmed:true,confirmPaidSwitch:confirmPaidSwitch) { login in
                        if case .success(let value) = login, let user = value["userId"] as? String {
                            self.onUserChanged?(claim["previousUserId"] as? String,user)
                        }
                        finish(login)
                    }
                } catch { finish(.failure(error)) }
            }
        }
        func after(_ result:Result<[String:Any],Error>){
            switch result {
            case .success: start()
            case .failure(let error): finish(.failure(error))
            }
        }
        if !initializationWaiters.isEmpty { initializationWaiters.append(after) }
        else if !guestLoginWaiters.isEmpty { guestLoginWaiters.append(after) }
        else { start() }
    }
    private func applyHandoffAccount(_ account:[String:Any]) {
        tracker.entryAds = [:]
        var fields = tracker.runtimeFields
        if let acquisition = account["acquisition"] as? [String:Any] {
            fields.merge(acquisition) { _,new in new }
        }
        fields["user_id"] = account["userId"]
        tracker.runtimeFields = fields
        readAttribution()
    }
    public func beginAppHandoff(_ handoffId: String, completion: @escaping (Result<[String: Any], Error>) -> Void) {
        do {
            var p: [String: Any]
            if let stored=try handoffStore.read(),let data=stored.data(using:.utf8),let pending=try JSONSerialization.jsonObject(with:data) as? [String: Any] {p=pending}
            else {
                var bytes=[UInt8](repeating:0,count:32);guard SecRandomCopyBytes(kSecRandomDefault,bytes.count,&bytes)==errSecSuccess else {throw failure("Secure crypto unavailable")}
                p=["claimId":UUID().uuidString.lowercased(),"handoffId":handoffId,"verifier":bytes.map {String(format:"%02x",$0)}.joined(),"oldTokenHash":handoffHash(token ?? "")]
            }
            guard p["handoffId"] as? String == handoffId,let verifier=p["verifier"] as? String else {throw failure("Cancel existing handoff first")}
            try saveHandoff(p)
            handoff("claim",fields:["claimId":p["claimId"] ?? "","handoffId":handoffId,"challenge":handoffHash(verifier)],authenticated:hasSession,completion:completion)
        } catch {completion(.failure(error))}
    }
    public func appHandoffStatus(completion: @escaping (Result<[String: Any], Error>) -> Void) {do {handoff("status",fields:handoffBody(try pendingHandoff()),completion:completion)}catch {completion(.failure(error))}}
    public func cancelAppHandoff(completion: @escaping (Result<[String: Any], Error>) -> Void) {
        do {handoff("cancel",fields:handoffBody(try pendingHandoff())) {result in do {let value=try result.get();try self.saveHandoff(nil);completion(.success(value))}catch{completion(.failure(error))}}}catch {completion(.failure(error))}
    }
    public func completeAppHandoff(switchConfirmed: Bool, completion: @escaping (Result<[String: Any], Error>) -> Void) {
        completeHandoff(switchConfirmed:switchConfirmed,confirmPaidSwitch:false,completion:completion)
    }
    private func completeHandoff(switchConfirmed: Bool, confirmPaidSwitch: Bool, completion: @escaping (Result<[String: Any], Error>) -> Void) {
        do {
            guard switchConfirmed else {throw failure("Explicit switch confirmation required")}
            var p=try pendingHandoff();let current=handoffHash(token ?? ""),generation=epoch
            guard current == p["oldTokenHash"] as? String || current == p["newTokenHash"] as? String else {throw failure("Session changed; start a new handoff")}
            var body=handoffBody(p);body["switchConfirmed"]=true;body["confirmPaidSwitch"]=confirmPaidSwitch
            handoff("status",fields:body) {result in
                do {
                    let state=try result.get()
                    if ["acknowledged","delivered","recovery_expired"].contains(state["status"] as? String ?? ""),current == p["newTokenHash"] as? String {
                        self.getAccount {account in
                            do {
                                let value=try account.get();guard value["userId"] as? String == p["newUserId"] as? String else {throw self.failure("Handoff account mismatch")}
                                self.applyHandoffAccount(value)
                                if state["status"] as? String == "acknowledged" {try self.saveHandoff(nil);completion(.success(value))}
                                else {self.handoff("ack",fields:body,authenticated:true) {result in do {_ = try result.get();try self.saveHandoff(nil);completion(.success(value))}catch{completion(.failure(error))}}}
                            } catch {completion(.failure(error))}
                        };return
                    }
                    self.handoff("redeem",fields:body) {result in
                        do {
                            let login=try result.get();guard generation == self.epoch,let credential=login["accessToken"] as? String,!credential.isEmpty,let user=login["userId"] as? String else {throw self.failure("Session changed or invalid handoff session")}
                            p["newTokenHash"]=self.handoffHash(credential);p["newUserId"]=user;try self.saveHandoff(p)
                            // Persist before mutation; failure preserves the previous credentials.
                            try self.sessionStore.write(credential);self.token=credential;self.epoch += 1;self.sequence += 1;self.sessionStorageError=nil
                            self.resetAttribution()
                            if self.adjustReader != nil { self.syncAdjust() }
                            self.tracker.runtimeFields=["user_id":"","ab_snapshot":"{}","config_version":""];self.onSessionChanged?()
                            self.getAccount {result in
                                do {
                                    let account=try result.get();guard account["userId"] as? String == user else {throw self.failure("Handoff account mismatch")}
                                    self.applyHandoffAccount(account)
                                    self.handoff("ack",fields:body,authenticated:true) {result in do {_ = try result.get();try self.saveHandoff(nil);completion(.success(login))}catch{completion(.failure(error))}}
                                } catch {completion(.failure(error))}
                            }
                        } catch {completion(.failure(error))}
                    }
                } catch {completion(.failure(error))}
            }
        } catch {completion(.failure(error))}
    }
    public func reportAppHandoff(_ eventType: String, handoffId: String? = nil, eventId: String = UUID().uuidString.lowercased(), completion: @escaping (Result<[String: Any], Error>) -> Void) {
        handoff("event",fields:["eventType":eventType,"handoffId":handoffId ?? "","eventId":eventId],completion:completion)
    }
    public func getAccount(completion: @escaping (Result<[String: Any], Error>) -> Void) { post("/api/v1/client/accounts/current", body: [:], authenticated: true, completion: completion) }
    public func requestVerification(provider: String, identifier: String, purpose: String, completion: @escaping (Result<[String: Any], Error>) -> Void) { post("/api/v1/client/accounts/verification", body: accountBody(["provider":provider,"identifier":identifier,"purpose":purpose]), authenticated: purpose != "login" && purpose != "reset", completion: completion) }
    public func loginMethods(completion: @escaping (Result<[String: Any], Error>) -> Void) { post("/api/v1/client/accounts/login-methods", body: accountBody(), authenticated: false, completion: completion) }
    public func oauthChallenge(provider: String, completion: @escaping (Result<[String: Any], Error>) -> Void) { post("/api/v1/client/accounts/oauth/challenge", body: accountBody(["provider":provider]), authenticated: false, completion: completion) }
    public func loginIdentity(_ proof: [String: Any], completion: @escaping (Result<[String: Any], Error>) -> Void) { changeAccount("login", fields: proof, authenticated: false, completion: completion) }
    public func loginPassword(email: String, password: String, completion: @escaping (Result<[String: Any], Error>) -> Void) { changeAccount("password/login", fields: ["identifier":email,"password":password], authenticated: false, completion: completion) }
    public func loginOrBindIdentity(_ proof: [String: Any], completion: @escaping (Result<[String: Any], Error>) -> Void) {
        post("/api/v1/client/accounts/login-or-bind", body: accountBody(proof), authenticated: true) { result in
            switch result {
            case .failure(let error): completion(.failure(error))
            case .success(let login):
                do { try self.validateGuestRestore(login) } catch { completion(.failure(error)); return }
                // JSON number 0 also bridges to Bool; reauthentication requires an actual JSON boolean.
                guard let token=login["accessToken"] as? String, !token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                      let user=login["userId"] as? String, !user.isEmpty, let action=login["action"] as? String,
                      let switchedValue=login["accountSwitched"], let switched=switchedValue as? Bool,
                      (["guest_upgraded","existing_account_login"].contains(action) || (self.guestRestoreMode != nil && action == "account_reauthenticated" && CFGetTypeID(switchedValue as CFTypeRef) == CFBooleanGetTypeID())),
                      switched == (action == "existing_account_login") else { completion(.failure(self.failure("Invalid identity resolution")));return }
                let generation=self.epoch+1;self.setSession(token)
                guard generation==self.epoch,self.token==token else { completion(.failure(self.failure("Session changed; discarded response")));return }
                self.tracker.runtimeFields=["user_id":user,"ab_snapshot":"{}","config_version":""]
                self.refresh { configured in
                    guard generation==self.epoch, self.token != nil else { completion(.failure(self.failure("Session changed; discarded response")));return }
                    var output=login
                    switch configured {
                    case .success(let config): output["configuration"]=config;output["configurationRefreshRequired"]=false
                    case .failure: output["configuration"]=NSNull();output["configurationRefreshRequired"]=true
                    }
                    completion(.success(output))
                }
            }
        }
    }
    public func bindIdentity(_ proof: [String: Any], completion: @escaping (Result<[String: Any], Error>) -> Void) { changeAccount("bind", fields: proof, completion: completion) }
    public func replaceIdentity(previous: [String: Any], replacement: [String: Any], completion: @escaping (Result<[String: Any], Error>) -> Void) { changeAccount("replace", fields: ["previous":accountBody(previous),"replacement":accountBody(replacement)], completion: completion) }
    public func unbindIdentity(_ proof: [String: Any], completion: @escaping (Result<[String: Any], Error>) -> Void) { changeAccount("unbind", fields: proof, completion: completion) }
    public func renewSession(completion: @escaping (Result<[String: Any], Error>) -> Void) {
        precondition(Thread.isMainThread)
        renewalWaiters.append(completion); if renewing { return }; renewing = true
        changeAccount("session/refresh") { result in
            let callbacks = self.renewalWaiters; self.renewalWaiters = []; self.renewing = false
            let generation = self.epoch
            for callback in callbacks { callback(generation == self.epoch ? result : .failure(self.failure("Session changed"))) }
        }
    }
    public func renewSessionForBusiness(connectionId: String, completion: @escaping (Result<[String: Any], Error>) -> Void) {
        renewSession { result in
            switch result { case .success: self.businessTicket(connectionId: connectionId, completion: completion); case .failure(let error): completion(.failure(error)) }
        }
    }
    public func loginBusiness(connectionId: String, exchangeTicket: @escaping (String, @escaping (Result<[String: Any], Error>) -> Void) -> Void, completion: @escaping (Result<[String: Any], Error>) -> Void) {
        precondition(Thread.isMainThread)
        let generation = epoch
        businessTicket(connectionId: connectionId) { result in
            switch result {
            case .failure(let error): completion(.failure(error))
            case .success(let payload):
                guard generation == self.epoch else { completion(.failure(self.failure("Session changed; discarded business ticket"))); return }
                guard let ticket = payload["ticket"] as? String, !ticket.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { completion(.failure(self.failure("Missing ticket"))); return }
                exchangeTicket(ticket) { businessResult in DispatchQueue.main.async {
                    completion(generation == self.epoch ? businessResult : .failure(self.failure("Session changed; discarded business response")))
                } }
            }
        }
    }
    public func logout(allDevices: Bool = false, completion: @escaping (Result<[String: Any], Error>) -> Void) { changeAccount("logout" + (allDevices ? "?allDevices=true" : ""), completion: completion) }
    public func getSessions(completion: @escaping (Result<[String: Any], Error>) -> Void) { post("/api/v1/client/accounts/sessions", body: [:], authenticated: true, completion: completion) }
    public func revokeSession(_ id: String, completion: @escaping (Result<[String: Any], Error>) -> Void) { post("/api/v1/client/accounts/sessions/revoke", body: ["sessionId":id], authenticated: true, completion: completion) }
    public func businessTicket(connectionId: String, completion: @escaping (Result<[String: Any], Error>) -> Void) { post("/api/v1/client/accounts/business-ticket", body: ["connectionId":connectionId], authenticated: true, completion: completion) }
    public func resetPassword(_ proof: [String: Any], completion: @escaping (Result<[String: Any], Error>) -> Void) { post("/api/v1/client/accounts/password/reset", body: accountBody(proof), authenticated: false, completion: completion) }
    public func deletionPrecheck(completion: @escaping (Result<[String: Any], Error>) -> Void) { post("/api/v1/client/accounts/deletion/precheck", body: [:], authenticated: true, completion: completion) }
    public func deleteAccount(_ proof: [String: Any], completion: @escaping (Result<[String: Any], Error>) -> Void) {
        post("/api/v1/client/accounts/deletion", body: accountBody(proof), authenticated: true) { result in
            if case .success = result { self.clearLocalSession() }; completion(result)
        }
    }
    public func deletionStatus(_ receipt: [String: Any], completion: @escaping (Result<[String: Any], Error>) -> Void) { post("/api/v1/client/accounts/deletion/status", body: receipt, authenticated: false, completion: completion) }
    public func getUserInfo(completion: @escaping (Result<[String: Any], Error>) -> Void) {
        if autoGuestLogin && !hasSession && !autoStartupCancelled && (!guestLoginWaiters.isEmpty || autoGuestEligible){loginGuest{result in completion(result.flatMap{value in guard let user=value["user"] as? [String:Any] else{return .failure(self.failure("Missing user"))};return .success(user)})};return}
        post("/api/v1/client/runtime/user", body: context, authenticated: true) {result in
            if case .failure(let error)=result,let recovery=error as? AccountDeletedRecovery,let user=recovery.configuration["user"] as? [String:Any] {completion(.success(user));return};completion(result)
        }
    }
    public func refresh(completion: @escaping (Result<[String: Any], Error>) -> Void) {
        if autoGuestLogin && !hasSession && !autoStartupCancelled && (!guestLoginWaiters.isEmpty || autoGuestEligible){loginGuest(completion:completion);return}
        precondition(Thread.isMainThread); sequence += 1; let request = sequence
        if adjustReader != nil { syncAdjust() }
        post("/api/v1/client/runtime/config", body: context, authenticated: true) { result in
            if case .failure(let error)=result,let recovery=error as? AccountDeletedRecovery {completion(.success(recovery.configuration));return}
            guard request == self.sequence else { completion(.failure(self.failure("Superseded response"))); return }
            if case .success(let value) = result, let user = value["user"] as? [String: Any], let id = user["userId"] as? String {
                let ab = (try? JSONSerialization.data(withJSONObject: value["experiments"] as? [String: Any] ?? [:])) ?? Data("{}".utf8)
                let account = user["account"] as? [String:Any]
                var fields = account?["acquisition"] as? [String:Any] ?? [:]
                fields["user_id"] = id
                fields["ab_snapshot"] = String(data: ab, encoding: .utf8) ?? "{}"
                fields["config_version"] = value["configVersion"] as? String ?? ""
                self.tracker.runtimeFields = fields
                self.readAttribution()
                self.syncAttribution()
            }
            completion(result)
        }
    }
}
