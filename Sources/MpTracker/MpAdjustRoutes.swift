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

    @objc(adjustDeferredDeeplinkReceived:)
    public func deferred(_ url: URL?) -> Bool {
        if let url = url { DispatchQueue.main.async { [weak self] in self?.open(url) } }
        let selector = NSSelectorFromString("adjustDeferredDeeplinkReceived:")
        guard let old = original, old.responds(to: selector),
              let imp = old.method(for:selector) else { return true }
        typealias Callback = @convention(c) (AnyObject,Selector,NSURL?) -> Bool
        return unsafeBitCast(imp,to:Callback.self)(old,selector,url as NSURL?)
    }

    public func open(_ url: URL) {
        guard active, url.user == nil, url.password == nil,
              url.absoluteString.components(separatedBy:"?").first == target ||
              (url.scheme == "https" && (url.port ?? 443) == 443 && hosts.contains(url.host ?? "")) else { return }
        _ = client?.handleAdjustLink(url,target:target,completion:onLink)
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
                    !value.isEmpty, value.count <= 200, !value.contains("mp_handoff"),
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
