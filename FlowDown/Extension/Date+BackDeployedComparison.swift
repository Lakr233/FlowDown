import Foundation

// Xcode 27.2 SDK marks `Date >=` / `Date <=` as `@backDeployed(before: iOS 27.2, macOS 27.2)`,
// which jumps to NULL on 27.2 beta 24B5089g because the OS does not export the symbols.
// Exporting them here binds external callers (MCP package) locally; the app module must not use `Date >=` / `Date <=`.

@_silgen_name("$s10Foundation4DateV2geoiySbAC_ACtFZ")
public func _flowDownDateGreaterThanOrEqual(_ lhs: Date, _ rhs: Date) -> Bool {
    !(lhs < rhs)
}

@_silgen_name("$s10Foundation4DateV2leoiySbAC_ACtFZ")
public func _flowDownDateLessThanOrEqual(_ lhs: Date, _ rhs: Date) -> Bool {
    !(rhs < lhs)
}
