import Foundation
import CoreFoundation
import ObjectiveC

/// Adjust is optional. Copy only advertising dimensions, never an entire attribution object.
enum MpAdjustAttribution {
    static let path = "/api/v1/client/accounts/attribution"
    static let parameters = ["tracker_token", "tracker_name", "click_label", "cost_type", "cost_amount", "cost_currency"]
    static let levels = ["campaign", "adgroup", "creative"]
    static let allowed = parameters + ["channel"] + levels.flatMap { [$0, $0 + "_id"] }

    static func paid(_ value: String?) -> Bool {
        guard let value = value, value.utf16.count <= 64 else { return false }
        return !["", "organic", "direct", "unknown", "web", "ogannic", "null", "undefined",
                 "自然量", "未上报", "未知", "(not set)", "landing1", "landing2", "landing3", "landing4"]
            .contains(value.lowercased())
    }

    static func safe(_ raw: Any?) -> String? {
        guard let text = raw as? String else { return nil }
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = value.lowercased()
        guard !value.isEmpty, value.utf16.count <= 256,
              !["unknown", "null", "undefined", "(not set)"].contains(lower),
              !["mp_handoff","handoffid","access_token","purchasetoken","://","%3a%2f%2f"].contains(where: { lower.contains($0) }),
              !(value.hasPrefix("__") && value.hasSuffix("__")),
              value.rangeOfCharacter(from: CharacterSet.controlCharacters.union(CharacterSet(charactersIn:"{}"))) == nil else { return nil }
        return value
    }

    static func parse(_ object: NSObject?) -> [String:String] {
        guard let value = object else { return [:] }
        func field(_ name: String) -> Any? {
            guard value.responds(to: NSSelectorFromString(name)) else { return nil }
            return value.value(forKey: name)
        }
        var result = [String:String]()
        for (key,name) in [("tracker_token","trackerToken"),("tracker_name","trackerName"),("click_label","clickLabel")] {
            result[key] = safe(field(name))
        }
        if let raw = field("network") as? String, !raw.isEmpty {
            guard let network = safe(raw), paid(network) else { return [:] }
            result["channel"] = network
        }
        if let type = safe(field("costType")), type.range(of: "^[A-Za-z0-9_-]{1,32}$", options:.regularExpression) != nil {
            result["cost_type"] = type
        }
        if let number = field("costAmount") as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() {
            let amount = NSDecimalNumber(decimal:number.decimalValue).stringValue
            if amount.range(of: #"^[0-9]{1,12}(\.[0-9]{1,8})?$"#, options:.regularExpression) != nil {
                result["cost_amount"] = amount
            }
        }
        if let currency = safe(field("costCurrency"))?.uppercased(), currency.range(of:"^[A-Z]{3}$", options:.regularExpression) != nil {
            result["cost_currency"] = currency
        }
        guard !result.isEmpty else { return [:] }
        let json = field("jsonResponse") as? [String:Any]
        for name in levels {
            result[name] = safe(field(name))
            let key = name + "_id"
            let id = field(name + "Id") ?? json?[key] ?? json?[name + "Id"]
            if let number = id as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() {
                result[key] = safe(number.stringValue)
            } else { result[key] = safe(id) }
        }
        split(&result)
        if var raw = link(object)?.absoluteString {
            for _ in 0..<3 {
                if let match = raw.range(of:#"[?&#]mp_handoff=[A-Za-z0-9_-]{20,64}"#,options:.regularExpression) {
                    let code = String(raw[match].dropFirst(12))
                    result = result.filter { !$0.value.contains(code) }
                }
                guard raw.contains("%"), let decoded = raw.removingPercentEncoding else { break }
                raw = decoded
            }
        }
        return result
    }

    private static func split(_ fields: inout [String:String]) {
        for level in levels {
            guard let text = fields[level],
                  let suffix = text.range(of: #"[(（][0-9]{5,32}[)）]$"#, options: .regularExpression),
                  let name = safe(String(text[..<suffix.lowerBound])) else { continue }
            let id = String(text[suffix].dropFirst().dropLast())
            if let existing = fields[level + "_id"], existing != id { continue }
            fields[level] = name
            fields[level + "_id"] = id
        }
    }

    static func merge(_ existing: [String:String], _ incoming: [String:String]) -> [String:String]? {
        var fields = existing
        split(&fields)
        if !paid(fields["channel"]) { fields.removeValue(forKey:"channel") }
        for (key, value) in incoming {
            if let old = fields[key], old != value {
                if key != "channel" || old.lowercased() != value.lowercased() { return nil }
            } else { fields[key] = value }
        }
        return fields
    }

    static func link(_ object: NSObject?) -> URL? {
        guard let object = object, object.responds(to:NSSelectorFromString("jsonResponse")),
              let json = object.value(forKey:"jsonResponse") as? [String:Any] else { return nil }
        let links = ["deeplink","deep_link","deepLink","adj_deep_link"].compactMap { json[$0] as? String }
        guard links.count == 1, let raw = links.first, raw.utf8.count <= 8192 else { return nil }
        return URL(string:raw)
    }

    static func read(_ done: @escaping ([String:String], URL?) -> Void) {
        let selector = NSSelectorFromString("attributionWithCompletionHandler:")
        guard let cls = NSClassFromString("Adjust"), let method = class_getClassMethod(cls, selector) else { return }
        typealias Callback = @convention(block) (NSObject?) -> Void
        typealias Getter = @convention(c) (AnyObject, Selector, Callback) -> Void
        let callback: Callback = { value in done(parse(value),link(value)) }
        unsafeBitCast(method_getImplementation(method), to: Getter.self)(cls as AnyObject, selector, callback)
    }

    static func lastLink(_ done: @escaping (URL) -> Void) {
        let selector = NSSelectorFromString("lastDeeplinkWithCompletionHandler:")
        guard let cls = NSClassFromString("Adjust"), let method = class_getClassMethod(cls, selector) else { return }
        typealias Callback = @convention(block) (NSURL?) -> Void
        typealias Getter = @convention(c) (AnyObject, Selector, Callback) -> Void
        let callback: Callback = { value in if let value = value { done(value as URL) } }
        unsafeBitCast(method_getImplementation(method), to: Getter.self)(cls as AnyObject, selector, callback)
    }
}

extension MpTracker {
    /// Server/entry values win. Never combine fields from two different campaigns.
    func adjustFields() -> [String:String] {
        if adjustAds.isEmpty { return [:] }
        var known = [String:String]()
        for key in MpAdjustAttribution.allowed {
            known[key] = MpAdjustAttribution.safe(runtimeFields[key]) ?? entryAds[key]
        }
        let channel = ruleContextSnapshot()["channel"]
        if MpAdjustAttribution.paid(channel) { known["channel"] = channel }
        guard let merged = MpAdjustAttribution.merge(known, adjustAds) else { return [:] }
        if !MpAdjustAttribution.paid(merged["channel"]) {
            return merged.filter { MpAdjustAttribution.parameters.contains($0.key) }
        }
        return merged
    }
}
