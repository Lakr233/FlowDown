#if DEBUG
    import Foundation
    import os
    import Storage

    /// Debug-only listing that lags the disk like iCloud's `NSMetadataQuery` does on a device: launch with
    /// `FLOWDOWN_DEBUG_STALE_LISTING=<seconds>` and a package this listing has not seen before is left out of it for that
    /// long. Works on the simulator, which has no iCloud, over the local data area.
    final class StaleListingScanner: DataAreaPackageScanner, @unchecked Sendable {
        static let environmentKey = "FLOWDOWN_DEBUG_STALE_LISTING"

        private struct State {
            var onUpdate: (@Sendable (DataAreaDiscovery) -> Void)?
            /// When each package was first seen, by relative path; nil for those of the first listing.
            var firstSeen: [String: Date] = [:]
            var hasListed = false
        }

        private let base: any DataAreaPackageScanner
        private let delay: TimeInterval
        private let state = OSAllocatedUnfairLock(initialState: State())

        init(base: any DataAreaPackageScanner, delay: TimeInterval) {
            self.base = base
            self.delay = delay
        }

        /// The lagging scanner for `area` when the environment asks for it.
        static func fromEnvironment(for area: any DataArea) -> (any DataAreaPackageScanner)? {
            guard let raw = ProcessInfo.processInfo.environment[environmentKey], let delay = TimeInterval(raw), delay > 0 else { return nil }
            Logger.app.infoFile("[Index] DEBUG: new packages are missing from the listing for \(delay) s")
            return StaleListingScanner(base: DataAreaPackageScanners.make(for: area), delay: delay)
        }

        func scan() -> DataAreaDiscovery { lagging(base.scan()) }

        func start(onUpdate: @escaping @Sendable (DataAreaDiscovery) -> Void, onDelta: @escaping @Sendable (DataAreaDelta) -> Void) {
            state.withLock { $0.onUpdate = onUpdate }
            base.start(onUpdate: { [weak self] discovery in
                guard let self else { return }
                let stale = lagging(discovery)
                rescanLater(missing: discovery.packages.count - stale.packages.count)
                state.withLock { $0.onUpdate }?(stale)
            }, onDelta: { [weak self] delta in
                guard let self else { return }
                var stale = delta
                stale.packages = lagging(DataAreaDiscovery(packages: delta.packages)).packages
                rescanLater(missing: delta.packages.count - stale.packages.count)
                onDelta(stale)
            })
        }

        private func rescanLater(missing: Int) {
            guard missing > 0 else { return }
            Logger.app.infoFile("[Index] DEBUG: stale listing without \(missing) packages")
            DispatchQueue.global().asyncAfter(deadline: .now() + delay) { [weak self] in self?.base.triggerScan() }
        }

        func checkForChanges() { base.checkForChanges() }

        func setOpenPackages(_ paths: Set<String>) { base.setOpenPackages(paths) }

        func triggerScan() { base.triggerScan() }

        func stop() {
            state.withLock { $0.onUpdate = nil }
            base.stop()
        }

        private func lagging(_ discovery: DataAreaDiscovery) -> DataAreaDiscovery {
            let now = Date()
            return state.withLock { s in
                var stale = discovery
                stale.packages = discovery.packages.filter { package in
                    let seen = s.firstSeen[package.relativePath] ?? (s.hasListed ? now : .distantPast)
                    s.firstSeen[package.relativePath] = seen
                    return now.timeIntervalSince(seen) >= delay
                }
                s.hasListed = true
                return stale
            }
        }
    }
#endif
