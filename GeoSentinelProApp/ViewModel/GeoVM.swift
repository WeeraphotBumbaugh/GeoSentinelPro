import Foundation
import CoreLocation
import Combine
import UIKit

@MainActor
final class GeoVM: NSObject, ObservableObject {
    @Published var regions: [GeoRegion] = []
    @Published var settings = GeoSettings()
    @Published var authStatusDescription: String = "Unknown"
    @Published var preciseEnabled: Bool = true
    @Published var logs: [LogEntry] = []
    @Published var presence: [UUID: RegionRuntimeState] = [:]
    @Published var canUpgradeToAlways: Bool = false
    @Published var toastText: String? = nil
    @Published var profiles: [GeoProfile] = []
    @Published var activeProfileID: UUID? = nil
    
    private var timers: [UUID: Task<Void, Never>] = [:]
    private var exitTimers: [UUID: Task<Void, Never>] = [:]
    private var cancellables: Set<AnyCancellable> = []
    private var lastKnownLocation: CLLocation? = nil
    private var lastRecenterLocation: CLLocation? = nil
    private let recenterThresholdMeters: CLLocationDistance = 1500
    
    private let location = LocationService.shared
    private let prioritizationStaleSeconds: TimeInterval = 300
    
    override init() {
        super.init()
        location.delegate = self
        NotificationCenter.default.addObserver(forName: .gsSnooze15, object: nil, queue: .main) { [weak self] n in
            Task { @MainActor in
                guard
                    let self,
                    let idStr = n.object as? String,
                    let uuid = UUID(uuidString: idStr)
                else { return }
                self.snooze(regionID: uuid, minutes: 15)
                self.log("SNOOZE tapped for region \(uuid). 15m.")
            }
        }

        NotificationCenter.default.addObserver(forName: .gsDone, object: nil, queue: .main) { [weak self] n in
            Task { @MainActor in
                guard
                    let self,
                    let idStr = n.object as? String,
                    let uuid = UUID(uuidString: idStr)
                else { return }

                // Quiet future alerts for roughly the dwell window (>= 1 minute)
                let minutes = max(1, Int(ceil(Double(self.settings.dwellSeconds) / 60.0)))
                self.snooze(regionID: uuid, minutes: minutes)
                self.log("DONE tapped for region \(uuid). Quiet \(minutes)m.")
            }
        }
    }
    
    func upgradeToAlwaysSmart() {
        let status = CLLocationManager().authorizationStatus
        if status == .authorizedAlways {
            showToast("Location access is already ‘Always’.")
            return
        }
        if status == .notDetermined {
            requestAuthIfNeeded()
            showToast("Grant ‘While Using’ first, then tap ‘Allow Always’.")
            return
        }
        if status == .denied || status == .restricted {
            showToast("Location access is denied. Open Settings to enable.")
            openAppSettings()
            return
        }
        // status == .authorizedWhenInUse → try to upgrade
        location.requestAlways()
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            let s = CLLocationManager().authorizationStatus
            if s != .authorizedAlways {
                showToast("Set Location to ‘Always’ in Settings → GeoSentinel Pro.")
                openAppSettings()
            } else {
                showToast("‘Always’ enabled.")
                await updateMonitoringMode()
            }
        }
    }

    private func openAppSettings() {
        guard let url = URL(string: UIApplication.openSettingsURLString) else { return }
        UIApplication.shared.open(url, options: [:], completionHandler: nil)
    }

    // MARK: - Debug dump
    func dumpLocationDebug(tag: String = "DEBUG_DUMP") {
        let status = CLLocationManager().authorizationStatus
        let statusStr: String = {
            switch status {
            case .notDetermined: return "notDetermined"
            case .restricted:    return "restricted"
            case .denied:        return "denied"
            case .authorizedWhenInUse: return "whenInUse"
            case .authorizedAlways:    return "always"
            @unknown default:    return "unknown(\(status.rawValue))"
            }
        }()

        let precise = LocationService.shared.currentAccuracyIsFull
        let servicesEnabled = CLLocationManager.locationServicesEnabled()
        let monitoringAvail = CLLocationManager.isMonitoringAvailable(for: CLCircularRegion.self)

        let info = Bundle.main.infoDictionary ?? [:]
        let whenInUse = info["NSLocationWhenInUseUsageDescription"] != nil
        let always    = info["NSLocationAlwaysAndWhenInUseUsageDescription"] != nil
        let legacy    = info["NSLocationAlwaysUsageDescription"] != nil
        let bgModes   = (info["UIBackgroundModes"] as? [String]) ?? []
        let hasBGLoc  = bgModes.contains("location")

        print("""
        \(tag):
          authStatus=\(statusStr)
          precise=\(precise)
          servicesEnabled=\(servicesEnabled)
          monitoringAvailable=\(monitoringAvail)
          Info.plist:
            whenInUseKey=\(whenInUse) alwaysAndWhenInUseKey=\(always) legacyAlwaysKey=\(legacy)
            UIBackgroundModes=\(bgModes) (has location=\(hasBGLoc))
        """)
    }


    
    func bootstrap() async {
        regions = Persistence.load([GeoRegion].self, key: StoreKeys.regions, default: [])
        settings = Persistence.load(GeoSettings.self, key: StoreKeys.settings, default: GeoSettings())
        presence = Persistence.load([UUID: RegionRuntimeState].self, key: StoreKeys.runtime, default: [:])
        
        // Load profiles & active selection (with migration-safe defaults)
        profiles = Persistence.load([GeoProfile].self, key: StoreKeys.profiles,
                                    default: [GeoProfile(name: "Default")])

        activeProfileID = Persistence.load(UUID?.self, key: StoreKeys.activeProfile,
                                           default: profiles.first?.id)

        // Backfill profileID for any existing regions that don’t have one
        if let active = activeProfileID {
            var changed = false
            for i in regions.indices where regions[i].profileID == nil {
                regions[i].profileID = active
                changed = true
            }
            if changed { save() }
        }
        
        await updateMonitoringMode()
        log("Bootstrap complete. Regions: \(regions.count). Mode: \(settings.batteryMode.title).")
        requestAuthIfNeeded()
    }
    
    func requestAuthIfNeeded() {
        location.requestWhenInUse()
    }
    
    func upgradeToAlways() {
        location.requestAlways()
    }
    
    func save() {
        Persistence.save(regions, key: StoreKeys.regions)
        Persistence.save(settings, key: StoreKeys.settings)
        Persistence.save(presence, key: StoreKeys.runtime)
    }
    
    // MARK: - Region CRUD
    func addRegion(_ r: GeoRegion) {
        log("ADD_ATTEMPT: \(r.name) @ \(r.latitude),\(r.longitude) r=\(Int(r.radius))")

        var r = r
        r.profileID = activeProfileID
        regions.append(r)
        presence[r.id] = RegionRuntimeState()
        save()
        Task { await updateMonitoringMode() }
        log("Added region: \(r.name) (\(Int(r.radius)) m).")
    }
    
    func updateRegion(_ r: GeoRegion) {
        guard let idx = regions.firstIndex(where: { $0.id == r.id }) else { return }
        regions[idx] = r
        save()
        Task { await updateMonitoringMode() }
        log("Updated region: \(r.name).")
    }
    
    func deleteRegion(_ id: UUID) {
        if let idx = regions.firstIndex(where: { $0.id == id }) {
            let r = regions.remove(at: idx)
            presence[id] = nil
            save()
            Task { await updateMonitoringMode() }
            log("Deleted region: \(r.name).")
        }
    }
    
    func toggleEnabled(_ id: UUID) {
        guard let idx = regions.firstIndex(where: { $0.id == id }) else { return }
        regions[idx].enabled.toggle()
        save()
        Task { await updateMonitoringMode() }
        log("Toggled \(regions[idx].name) to \(regions[idx].enabled ? "enabled" : "disabled").")
    }
    
    func toggleBatteryMode() {
        settings.batteryMode = settings.batteryMode == .saver ? .highFidelity : .saver
        save()
        Task { await updateMonitoringMode() }
        log("Battery mode: \(settings.batteryMode.title).")
    }
    
    // MARK: - Monitoring Strategy
    func updateMonitoringMode() async {
        // Stop all first
        for r in location.monitoredRegions() {
            if let c = r as? CLCircularRegion { location.stopMonitoring(region: c) }
        }
        location.stopSignificant()
        location.stopVisits()
        
        // Determine which regions to monitor (≤20)
        let capped = pickMonitoredRegions()
        if let loc = lastKnownLocation, isFresh(loc) {
            let sample = capped.prefix(5) // don’t spam; show a few
            let parts = sample.map { r in
                let d = CLLocation(latitude: r.latitude, longitude: r.longitude).distance(from: loc)
                return "\(r.name): \(Int(d))m"
            }.joined(separator: " • ")
            log("PRIORITIZE_NEAREST_SAMPLE: \(parts)")
        }

        for r in capped {
            let region = CLCircularRegion(center: CLLocationCoordinate2D(latitude: r.latitude, longitude: r.longitude),
                                          radius: clampRadius(r.radius),
                                          identifier: r.id.uuidString)
            region.notifyOnEntry = r.notifyOnEntry
            region.notifyOnExit = r.notifyOnExit
            location.startMonitoring(region: region)
        }
        
        switch settings.batteryMode {
        case .saver:
            location.startSignificant()
            location.startVisits()
        case .highFidelity:
            break
        }
    }
    
    private func clampRadius(_ rad: Double) -> Double {
        if rad < 50 {
            log("Warning: radius \(Int(rad))m is small—GPS jitter may cause noise. Clamped to 50 m.")
            return 50
        }
        if rad > 2000 {
            log("Warning: radius \(Int(rad))m exceeds 2000—clamped to 2000 m.")
            return 2000
        }
        return rad
    }
    
    func snooze(regionID: UUID, minutes: Int) {
        var st = state(for: regionID)
        st.snoozedUntil = Calendar.current.date(byAdding: .minute, value: minutes, to: Date())
        setState(st, for: regionID)
        log("Snoozed \(regionID) for \(minutes)m.")
    }
    
    func log(_ msg: String) {
        logs.insert(LogEntry(message: msg), at: 0)
        Persistence.save(logs, key: StoreKeys.logs)
    }
    
    // Returns "TAG: Name • extra" (but does NOT write the log)
    // Safe: doesn't overload log()
    private func tag(_ tag: String, id: UUID? = nil, extra: String? = nil) -> String {
        let name = id.map(regionName) ?? ""
        switch (id, extra?.isEmpty == false) {
        case (nil, false): return "\(tag): \(extra!)"
        case (nil, _):     return tag
        case (_, true):    return "\(tag): \(name) • \(extra!)"
        default:           return "\(tag): \(name)"
        }
    }
    
    
    // MARK: - Event Handling
    private func state(for id: UUID) -> RegionRuntimeState {
        presence[id] ?? RegionRuntimeState()
    }
    private func setState(_ s: RegionRuntimeState, for id: UUID) {
        presence[id] = s
        save()
    }
    
    private func isSnoozed(_ id: UUID) -> Bool {
        if let until = presence[id]?.snoozedUntil { return until > Date() }
        return false
    }
    
    func handleEnterRaw(id: UUID) {
        let now = Date()

        // record raw-enter timestamp
        var st = state(for: id)
        st.lastEnterRaw = now
        setState(st, for: id)

        // entering cancels any pending exit debounce for the same id
        exitTimers[id]?.cancel()
        log("RAW_ENTER: \(id). Dwell \(settings.dwellSeconds)s…")

        startEnterDwellTimer(for: id, startedAt: now)
    }

    func handleExitRaw(id: UUID) {
        let now = Date()

        // record raw-exit timestamp
        var st = state(for: id)
        st.lastExitRaw = now
        setState(st, for: id)

        // exiting cancels any pending enter dwell for the same id
        timers[id]?.cancel()
        log("RAW_EXIT: \(id). Debounce \(settings.exitDebounceSeconds)s…")

        startExitDebounceTimer(for: id, startedAt: now)
    }

    
    // MARK: - Helpers (safe defaults)
    private func mapStatus(_ s: CLAuthorizationStatus) -> String {
        switch s {
        case .notDetermined: return "Not determined"
        case .restricted:    return "Restricted"
        case .denied:        return "Denied"
        case .authorizedWhenInUse: return "When In Use"
        case .authorizedAlways:    return "Always"
        @unknown default:     return "Unknown"
        }
    }

    private func confirmEnter(id: UUID) {
        var st = state(for: id)
        st.presence = .inside
        st.lastConfirmedEnter = Date()
        setState(st, for: id)

        let name = regionName(id)
        log("ENTER_CONFIRMED: \(name) at \(st.lastConfirmedEnter!.formatted())")

        // Don’t notify if snoozed, disabled, or notifyOnEntry=false
        if isSnoozed(id) {
            log("SNOOZED_SUPPRESSED: ENTER for \(name)")
            return
        }
        if let r = regions.first(where: { $0.id == id }) {
            guard r.enabled else { return }
            guard r.notifyOnEntry else { return }
        }
        notify(event: "ENTERED", for: id)
    }

    private func confirmExit(id: UUID) {
        var st = state(for: id)
        st.presence = .outside
        st.lastConfirmedExit = Date()
        setState(st, for: id)

        let name = regionName(id)
        log("EXIT_CONFIRMED: \(name) at \(st.lastConfirmedExit!.formatted())")

        // Don’t notify if snoozed, disabled, or notifyOnExit=false
        if isSnoozed(id) {
            log("SNOOZED_SUPPRESSED: EXIT for \(name)")
            return
        }
        if let r = regions.first(where: { $0.id == id }) {
            guard r.enabled else { return }
            guard r.notifyOnExit else { return }
        }
        notify(event: "EXITED", for: id)
        
        
    }

    private func regionName(_ id: UUID) -> String {
        regions.first(where: { $0.id == id })?.name ?? id.uuidString
    }

    // Small parser that won't crash if the identifier isn't a UUID.
    private func parseUUID(_ region: CLRegion) -> UUID? {
        UUID(uuidString: region.identifier)
    }
    
    // MARK: - Dwell / Debounce timers
    private func startEnterDwellTimer(for id: UUID, startedAt: Date) {
        // cancel any prior enter dwell for this id
        timers[id]?.cancel()

        let seconds = max(1, settings.dwellSeconds)
        timers[id] = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(seconds) * 1_000_000_000)
            guard let self else { return }

            // If snoozed, skip confirming
            if self.isSnoozed(id) {
                self.log("DWELL_SUPPRESSED (snoozed): \(id)")
                self.timers[id] = nil
                return
            }

            // Guard against stale timer: make sure no newer EXIT or ENTER invalidates this dwell.
            let st = self.state(for: id)
            let lastEnterRaw = st.lastEnterRaw ?? .distantPast
            let lastExitRaw  = st.lastExitRaw  ?? .distantPast

            // Still "inside" if no exit after this dwell started.
            if lastExitRaw <= startedAt && lastEnterRaw >= startedAt {
                self.confirmEnter(id: id)
            } else {
                self.log("DWELL_ABORTED (conflict/newer raw): \(id)")
            }
            self.timers[id] = nil
        }
    }

    private func startExitDebounceTimer(for id: UUID, startedAt: Date) {
        // cancel any prior exit debounce for this id
        exitTimers[id]?.cancel()

        let seconds = max(1, settings.exitDebounceSeconds)
        exitTimers[id] = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(seconds) * 1_000_000_000)
            guard let self else { return }

            // Snooze suppresses alerts later; we still allow state to flip. We'll only confirm if no newer ENTER happened.
            let st = self.state(for: id)
            let lastEnterRaw = st.lastEnterRaw ?? .distantPast
            let lastExitRaw  = st.lastExitRaw  ?? .distantPast

            // Still "outside" if no enter after this debounce started and an exit did start this window.
            if lastEnterRaw <= startedAt && lastExitRaw >= startedAt {
                self.confirmExit(id: id)
            } else {
                self.log("DEBOUNCE_ABORTED (conflict/newer raw): \(id)")
            }
            self.exitTimers[id] = nil
        }
    }
    
    // MARK: - Notifications
    private func notify(event: String, for id: UUID) {
        let name = regions.first(where: { $0.id == id })?.name ?? id.uuidString
        let ts = Date().formatted(date: .abbreviated, time: .standard)
        let title = "GeoSentinel Pro — \(event)"
        let body  = "\(name) • \(ts)"
        NotificationService.shared.postGeofence(
            title: title,
            body: body,
            userInfo: ["regionID": id.uuidString]
        )
    }
    
    // Sort enabled regions by distance to a location (if known); otherwise keep order.
    private func prioritizeByDistance(_ regions: [GeoRegion], from loc: CLLocation?) -> [GeoRegion] {
        guard let loc else { return regions }
        return regions.sorted {
            let a = CLLocation(latitude: $0.latitude, longitude: $0.longitude)
            let b = CLLocation(latitude: $1.latitude, longitude: $1.longitude)
            return a.distance(from: loc) < b.distance(from: loc)
        }
    }
    
    private func isFresh(_ loc: CLLocation?) -> Bool {
        guard let loc else { return false }
        return abs(loc.timestamp.timeIntervalSinceNow) < prioritizationStaleSeconds
    }
    
    /// Returns the regions we will actually monitor, prioritized by nearest to the user's last known location.
    /// If we don't have a fresh location, we keep the existing order (non-breaking) and request one for next time.
    private func pickMonitoredRegions() -> [GeoRegion] {
        let enabled = regionsInActiveProfile.filter { $0.enabled }
        let limit = min(settings.maxMonitored, 20)

        // If we have a fresh location, sort by distance; else keep order
        let prioritized = isFresh(lastKnownLocation)
            ? prioritizeByDistance(enabled, from: lastKnownLocation)
            : enabled

        let capped = Array(prioritized.prefix(limit))

        // If we didn't have a fresh location, ask for one so next pass can be smarter
        if !isFresh(lastKnownLocation) {
            location.requestLocation()
            log("REQUEST_LOCATION_FOR_PRIORITIZATION")
        }

        // Helpful logging when trimming
        if enabled.count > limit {
            let keptNames = capped.map(\.name).joined(separator: ", ")
            log("PRIORITIZE_TRIM: enabled=\(enabled.count), keeping=\(limit) → [\(keptNames)]")
        }
        return capped
    }
    
    // MARK: - Geo helpers
    private func distanceMeters(_ a: CLLocationCoordinate2D, _ b: CLLocationCoordinate2D) -> CLLocationDistance {
        CLLocation(latitude: a.latitude, longitude: a.longitude)
            .distance(from: CLLocation(latitude: b.latitude, longitude: b.longitude))
    }

    private func nearestEnabledRegion(to coord: CLLocationCoordinate2D) -> (GeoRegion, CLLocationDistance)? {
        let enabled = regions.filter { $0.enabled }
        guard !enabled.isEmpty else { return nil }
        var best: (GeoRegion, CLLocationDistance)? = nil
        for r in enabled {
            let d = distanceMeters(coord, .init(latitude: r.latitude, longitude: r.longitude))
            if best == nil || d < best!.1 { best = (r, d) }
        }
        return best
    }
    
    // MARK: - UI status helpers
    func statusLine(for id: UUID) -> String {
        let st = presence[id] ?? RegionRuntimeState()
        let base = st.presence.rawValue.capitalized

        func fmt(_ d: Date?) -> String {
            guard let d else { return "—" }
            // Short, human-friendly relative format
            if #available(iOS 15.0, *) {
                return d.formatted(.relative(presentation: .named, unitsStyle: .abbreviated))
            } else {
                return DateFormatter.localizedString(from: d, dateStyle: .short, timeStyle: .short)
            }
        }

        switch st.presence {
        case .inside:
            return "\(base) • entered \(fmt(st.lastConfirmedEnter))"
        case .outside:
            return "\(base) • exited \(fmt(st.lastConfirmedExit))"
        case .unknown:
            // Show most recent raw ping if we have one
            let recent = max(st.lastEnterRaw ?? .distantPast, st.lastExitRaw ?? .distantPast)
            return recent == .distantPast ? base : "\(base) • last signal \(fmt(recent))"
        }
    }
    
    /// Ask Core Location for authoritative region states for all currently monitored regions.
    /// Handy after app launch or when debugging.
    func refreshStates() {
        for r in location.monitoredRegions() {
            location.requestState(for: r)
        }
        log("Requested region states for \(location.monitoredRegions().count) monitored regions")
    }

    // MARK: - Toast helper
    func showToast(_ text: String, autoHide seconds: Double = 3.0) {
        toastText = text
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            // Only clear if unchanged (so newer toasts aren’t hidden early)
            if toastText == text { toastText = nil }
        }
    }
    
    // Regions only for the active profile
    var regionsInActiveProfile: [GeoRegion] {
        guard let pid = activeProfileID else { return regions }
        return regions.filter { $0.profileID == pid }
    }

    private func isInActiveProfile(_ r: GeoRegion) -> Bool {
        guard let pid = activeProfileID else { return true }
        return r.profileID == pid
    }

    // Change signature to accept optional UUID
    func setActiveProfile(_ id: UUID?) {
        activeProfileID = id
        Persistence.save(activeProfileID, key: StoreKeys.activeProfile)
        Task { await updateMonitoringMode() }
        if let id, let name = profiles.first(where: { $0.id == id })?.name {
            log("Profile switched to \(name)")
        } else {
            log("Profile switched to (none)")
        }
    }


    // Create & select a new profile
    func addProfile(named name: String) {
        let p = GeoProfile(name: name.isEmpty ? "Untitled" : name)
        profiles.append(p)
        Persistence.save(profiles, key: StoreKeys.profiles)
        setActiveProfile(p.id)
    }

    // Rename a profile
    func renameProfile(id: UUID, to newName: String) {
        guard let i = profiles.firstIndex(where: { $0.id == id }) else { return }
        profiles[i].name = newName
        Persistence.save(profiles, key: StoreKeys.profiles)
    }

    // Delete a profile (moves regions to Default if available)
    func deleteProfile(id: UUID) {
        guard let idx = profiles.firstIndex(where: { $0.id == id }) else { return }
        // find a fallback profile
        let fallback = profiles.enumerated().first { $0.offset != idx }?.element
        // retag regions to fallback (or leave as-is if none)
        if let fb = fallback {
            for i in regions.indices where regions[i].profileID == id {
                regions[i].profileID = fb.id
            }
            Persistence.save(regions, key: StoreKeys.regions)
        }
        profiles.remove(at: idx)
        Persistence.save(profiles, key: StoreKeys.profiles)

        // ensure we still have an active selection
        if activeProfileID == id {
            setActiveProfile(fallback?.id ?? profiles.first?.id ?? nil)
        }
    }

    // A sensible default for the "Add" button (uses lastKnownLocation if we have it)
    func defaultNewRegionTemplate() -> GeoRegion {
        let coord = lastKnownLocation?.coordinate
            ?? CLLocationCoordinate2D(latitude: 32.5149, longitude: -117.0382) // fallback
        return GeoRegion(name: "New Fence",
                         latitude: coord.latitude,
                         longitude: coord.longitude,
                         radius: 200)
    }
}

// MARK: - LocationServiceDelegate
extension GeoVM: LocationServiceDelegate {
    func didChangeAuth(status: CLAuthorizationStatus, precise: Bool) {
        preciseEnabled = precise

        let old = authStatusDescription
        let new = mapStatus(status)
        authStatusDescription = new

        // Show CTA when we have When-In-Use (user can upgrade to Always)
        canUpgradeToAlways = (status == .authorizedWhenInUse)

        if old != new {
            log("AUTH_CHANGED: \(old) → \(new). Precise=\(precise)")
        } else {
            log("AUTH_CHANGED: \(new). Precise=\(precise)")
        }
        LocationService.shared.syncBackgroundLocationFlag()
    }


    func didEnter(region: CLRegion) {
        guard let id = parseUUID(region) else {
            log("ENTER_IGNORED: non-UUID id=\(region.identifier)")
            return
        }
        guard let r = regions.first(where: { $0.id == id }) else {
            log("ENTER_IGNORED: unknown region id \(region.identifier)")
            return
        }
        guard r.enabled else {
            log("ENTER_IGNORED: \(r.name) is disabled")
            return
        }
        guard r.notifyOnEntry else {
            log("ENTER_SUPPRESSED: notifyOnEntry=false for \(r.name)")
            return
        }
        log("RAW_ENTER_SIGNAL: \(r.name)")
        handleEnterRaw(id: id)
    }

    func didExit(region: CLRegion) {
        guard let id = parseUUID(region) else {
            log("EXIT_IGNORED: non-UUID id=\(region.identifier)")
            return
        }
        guard let r = regions.first(where: { $0.id == id }) else {
            log("EXIT_IGNORED: unknown region id \(region.identifier)")
            return
        }
        guard r.enabled else {
            log("EXIT_IGNORED: \(r.name) is disabled")
            return
        }
        guard r.notifyOnExit else {
            log("EXIT_SUPPRESSED: notifyOnExit=false for \(r.name)")
            return
        }
        log("RAW_EXIT_SIGNAL: \(r.name)")
        handleExitRaw(id: id)
    }

    func didVisit(_ visit: CLVisit) {
        // Save a last-known location for prioritization, too
        let coord = visit.coordinate
        lastKnownLocation = CLLocation(latitude: coord.latitude, longitude: coord.longitude)

        // If there are no regions, just log
        guard let (region, dist) = nearestEnabledRegion(to: coord) else {
            log("VISIT: no enabled regions; arrival/depart available.")
            return
        }

        // Heuristics: treat arrivals as likely ENTER if reasonably close,
        // and departures as likely EXIT if reasonably outside by a margin.
        // Use a soft threshold to avoid false flips on big fences.
        let radius = max(50.0, min(2000.0, region.radius))
        let enterThreshold  = min(300.0, max(100.0, radius * 0.6))   // closer → enter
        let exitThreshold   = max(radius * 1.2, 200.0)               // clearly beyond fence → exit

        // Build a CLCircularRegion to ask Core Location for an authoritative state too.
        let clRegion = CLCircularRegion(
            center: CLLocationCoordinate2D(latitude: region.latitude, longitude: region.longitude),
            radius: clampRadius(region.radius),
            identifier: region.id.uuidString
        )

        // Decide what to do based on visit timestamps
        let hasArrival   = visit.arrivalDate   != .distantPast
        let hasDeparture = visit.departureDate != .distantFuture

        if hasArrival {
            log("VISIT_ARRIVAL: ~\(Int(dist))m from \(region.name)")
            if dist <= enterThreshold, !isSnoozed(region.id), region.notifyOnEntry {
                // Start dwell path just like a raw enter (lets your normal dwell logic confirm)
                handleEnterRaw(id: region.id)
            }
            // Ask CL for state to firm up presence either way
            location.requestState(for: clRegion)
        }

        if hasDeparture {
            log("VISIT_DEPARTURE: ~\(Int(dist))m from \(region.name)")
            if dist >= exitThreshold, region.notifyOnExit {
                // Start debounce path just like a raw exit
                handleExitRaw(id: region.id)
            }
            location.requestState(for: clRegion)
        }
    }

    func didUpdateSignificant(_ location: CLLocation) {
        // Update last known location for distance prioritization
        lastKnownLocation = location

        // Only do recentering in Battery Saver mode
        guard settings.batteryMode == .saver else {
            log("SIGNIFICANT_CHANGE: \(location.coordinate.latitude), \(location.coordinate.longitude) (HF mode; no recenter)")
            return
        }

        // Decide whether to recenter based on movement
        if let last = lastRecenterLocation {
            let d = last.distance(from: location)
            if d < recenterThresholdMeters {
                log("SIGNIFICANT_CHANGE: moved \(Int(d))m (<\(Int(recenterThresholdMeters))m); keeping current monitored set")
                return
            }
        }

        // Recenter monitored set around the new area
        lastRecenterLocation = location
        Task { @MainActor in
            await updateMonitoringMode()
            log("SIGNIFICANT_CHANGE_RECENTER: monitoring prioritized near current area")
        }
    }


    func didFail(_ error: Error) {
        // Map common Core Location errors to human-readable text
        let msg: String
        if let e = error as? CLError {
            switch e.code {
            case .denied:
                msg = "Location access denied. Check Settings → Privacy → Location Services."
            case .locationUnknown:
                msg = "Temporary location issue (location unknown). Will retry."
                // Ask for a one-shot fix; harmless if already updating
                location.requestLocation()
            case .regionMonitoringDenied:
                msg = "Region monitoring denied on this device."
            case .regionMonitoringFailure:
                msg = "Region monitoring failed for one or more regions."
            case .regionMonitoringSetupDelayed:
                msg = "Region setup delayed by system. Will continue retrying."
            case .network:
                msg = "Network error affecting location. Check connectivity."
            case .deferredAccuracyTooLow:
                msg = "Deferred updates unavailable (accuracy too low)."
            default:
                msg = "Location error (\(e.code.rawValue)): \(e.localizedDescription)"
            }
        } else {
            msg = "Location error: \(error.localizedDescription)"
        }

        log("ERROR: \(msg)")
        showToast(msg)
    }


    func didDetermineState(_ regionState: CLRegionState, for region: CLRegion) {
        guard let id = parseUUID(region) else {
            log("STATE_IGNORED: non-UUID id=\(region.identifier) (\(regionState.rawValue))")
            return
        }
        var st = state(for: id)
        switch regionState {
        case .inside:
            st.presence = .inside
            log("STATE_REPORTED: INSIDE for \(regionName(id))")
        case .outside:
            st.presence = .outside
            log("STATE_REPORTED: OUTSIDE for \(regionName(id))")
        case .unknown:
            st.presence = .unknown
            log("STATE_REPORTED: UNKNOWN for \(regionName(id))")
        @unknown default:
            log("STATE_REPORTED: @unknown(\(regionState.rawValue)) for \(regionName(id))")
        }
        setState(st, for: id)
    }
}
