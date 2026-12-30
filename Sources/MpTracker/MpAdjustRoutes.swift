import Foundation
import ObjectiveC
#if canImport(SwiftUI)
import SwiftUI
#endif

/// Hold strongly for the lifetime of the Adjust session. Register before initSdk.
public final class MpAdjustRoutes: NSObject {
    private weak var client: MpClient?
    private weak var config: NSObject?
    private weak var original: NSObject?
    private let target: String
    private let hosts: Set<String>
    private let onLink: (Result<[String:Any],Error>) -> Void
    private var active = false

    public init(client: MpClient, target: String, hosts: Set<String> = [],
                onLink: @escaping (Result<[String:Any],Error>) -> Void) {
        self.client = client
        self.target = target
        self.hosts = hosts
        self.onLink = onLink
        super.init()
    }

    public func start(config: NSObject, ready: @escaping (Result<[String:Any],Error>) -> Void) throws {
        precondition(Thread.isMainThread)
        guard !active, let client = client, config.responds(to:NSSelectorFromString("delegate")),
              config.responds(to:NSSelectorFromString("setDelegate:")),
              let proto = NSProtocolFromString("AdjustDelegate") else {
            throw NSError(domain:"MpAdjustRoutes",code:1)
        }
        let old = config.value(forKey:"delegate")
        guard old == nil || (old is NSObject && !(old is MpAdjustRoutes)) else {
            throw NSError(domain:"MpAdjustRoutes",code:2)
        }
        original = old as? NSObject
        if !class_conformsToProtocol(MpAdjustRoutes.self,proto) {
            class_addProtocol(MpAdjustRoutes.self,proto)
        }
        config.setValue(self,forKey:"delegate")
        guard config.value(forKey:"delegate") as? NSObject === self else {
            config.setValue(original,forKey:"delegate")
            throw NSError(domain:"MpAdjustRoutes",code:3)
        }
        self.config = config
        active = true
        client.adjustRoutes = self
        client.hasConfiguredRoutes = true
        client.initializeWithHandoff(completion:ready)
    }

    public func stop() {
        precondition(Thread.isMainThread)
        active = false
        if let config = config, config.value(forKey:"delegate") as? NSObject === self {
            config.setValue(original,forKey:"delegate")
        }
        config = nil
    }

    public override func responds(to selector: Selector!) -> Bool {
        super.responds(to:selector) || original?.responds(to:selector) == true
    }
    public override func forwardingTarget(for selector: Selector!) -> Any? {
        if original?.responds(to:selector) == true { return original }
        return super.forwardingTarget(for:selector)
    }

    @objc(adjustAttributionChanged:)
    public func attributionChanged(_ value: NSObject?) {
        let selector = NSSelectorFromString("adjustAttributionChanged:")
        if let old = original, old.responds(to: selector), let imp = old.method(for:selector) {
            typealias Handler = @convention(c) (AnyObject, Selector, NSObject?) -> Void
            unsafeBitCast(imp, to: Handler.self)(old, selector, value)
        }
        if Thread.isMainThread {
            if active {
                client?.acceptAttribution(MpAdjustAttribution.parse(value))
                if let url = MpAdjustAttribution.link(value) { receive(url,cached:true) }
            }
        } else {
            // Re-read the current value under the current session on the main thread.
            DispatchQueue.main.async { [weak self] in
                guard let self = self, self.active else { return }
                self.client?.readAttribution()
            }
        }
    }

    @objc(adjustDeferredDeeplinkReceived:)
    public func deferred(_ url: URL?) -> Bool {
        if let url = url { DispatchQueue.main.async { [weak self] in self?.open(url) } }
        let selector = NSSelectorFromString("adjustDeferredDeeplinkReceived:")
        guard let old = original, old.responds(to: selector),
              let imp = old.method(for:selector) else { return true }
        typealias Callback = @convention(c) (AnyObject,Selector,NSURL?) -> Bool
        return unsafeBitCast(imp,to:Callback.self)(old,selector,url as NSURL?)
    }

    public func open(_ url: URL) { receive(url, cached:false) }

    func receive(_ url: URL, cached: Bool) {
        guard active, url.user == nil, url.password == nil,
              url.absoluteString.prefix(while:{ $0 != "?" && $0 != "#" }) == target ||
              (url.scheme == "https" && (url.port ?? 443) == 443 && hosts.contains(url.host ?? "")) else { return }
        _ = client?.receiveAdjustLink(url,target:target,cached:cached,completion:onLink)
    }

    /// No route binding: recognize only the SDK handoff form, never an arbitrary URL on the device.
    static func automaticTarget(_ url: URL, app: String) -> String? {
        guard url.absoluteString.utf8.count <= 8192, url.user == nil, url.password == nil,
              let outer = URLComponents(url:url,resolvingAgainstBaseURL:false) else { return nil }
        let nested = (outer.queryItems ?? []).filter { ["deep_link","adj_deep_link"].contains($0.name) }
        var inner = outer
        if !nested.isEmpty {
            guard nested.count == 1, outer.scheme == "https", let host = outer.host?.lowercased(),
                  host.range(of:#"^(app\.adjust\.com|[a-z0-9-]+\.(go\.link|adj\.st))$"#,options:.regularExpression) != nil,
                  (outer.port ?? 443) == 443, let raw = nested[0].value,
                  let link = URLComponents(string:raw) else { return nil }
            inner = link
        }
        guard let scheme = inner.scheme, inner.host == "handoff", inner.port == nil,
              inner.user == nil, inner.password == nil, ["","/"].contains(inner.path),
              !["https","http","javascript","file","data","intent","content","about"].contains(scheme.lowercased()),
              let items = inner.queryItems, items.filter({ $0.name == "appCode" }).count == 1,
              items.first(where:{ $0.name == "appCode" })?.value == app else { return nil }
        return scheme + "://handoff" + inner.path
    }

    static func ads(_ items: [URLQueryItem]) -> [String:String]? {
        var result = [String:String]()
        for (key,names) in ["channel":"channel utm_source network adj_network source",
            "campaign":"campaign utm_campaign adj_campaign","adgroup":"adgroup adj_adgroup adset utm_term",
            "creative":"creative adj_creative utm_content","campaign_id":"campaign_id adj_campaign_id",
            "adgroup_id":"adgroup_id adset_id","creative_id":"creative_id ad_id"] {
            for name in names.components(separatedBy:" ") {
                let values = items.filter { $0.name == name }
                guard values.count == 1, let value = values.first?.value?.trimmingCharacters(in:.whitespacesAndNewlines),
                    !value.isEmpty, value.count <= 200, MpAdjustAttribution.safe(value) != nil,
                    value.rangeOfCharacter(from:CharacterSet.controlCharacters.union(CharacterSet(charactersIn:"{}"))) == nil else { continue }
                result[key] = value
                break
            }
        }
        return ["","organic","direct"].contains(result["channel"]?.lowercased() ?? "") ? nil : result
    }
}
#if canImport(SwiftUI)
@available(iOS 14.0, macOS 11.0, *)
public extension View {
    func mpAdjustLinks(_ routes: MpAdjustRoutes) -> some View {
        self.onOpenURL { url in routes.open(url) }
    }
}
#endif
