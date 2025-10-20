import Foundation
import CoreLocation

// MARK: - Delegate that your GeoVM already conforms to
protocol LocationServiceDelegate: AnyObject {
    func didChangeAuth(status: CLAuthorizationStatus, precise: Bool)
    func didEnter(region: CLRegion)
    func didExit(region: CLRegion)
    func didVisit(_ visit: CLVisit)
    func didUpdateSignificant(_ location: CLLocation)
    func didFail(_ error: Error)
    func didDetermineState(_ state: CLRegionState, for region: CLRegion)
}

final class LocationService: NSObject {
    static let shared = LocationService()

    // CoreLocation manager
    private let mgr = CLLocationManager()

    // App-level delegate (GeoVM)
    weak var delegate: LocationServiceDelegate?

    // MARK: Configuration / Introspection

    /// Whether the app has the "location" background mode entitlement in Info.plist.
    static var hasLocationBackgroundMode: Bool {
        let modes = Bundle.main.infoDictionary?["UIBackgroundModes"] as? [String] ?? []
        return modes.contains("location")
    }

    /// Convenience to expose current accuracy authorization.
    var currentAccuracyIsFull: Bool {
        mgr.accuracyAuthorization == .fullAccuracy
    }

    /// Re-check and (re)set the manager's allowsBackgroundLocationUpdates flag
    /// whenever capabilities or settings may have changed.
    func syncBackgroundLocationFlag() {
        // Only turn this on if the entitlement exists; leave it off otherwise
        mgr.allowsBackgroundLocationUpdates = Self.hasLocationBackgroundMode
    }

    // MARK: Lifecycle

    private override init() {
        super.init()
        mgr.delegate = self
        mgr.pausesLocationUpdatesAutomatically = true
        // Important: only enable background updates if the entitlement is present
        mgr.allowsBackgroundLocationUpdates = Self.hasLocationBackgroundMode
        mgr.activityType = .other
        mgr.desiredAccuracy = kCLLocationAccuracyHundredMeters
    }

    // MARK: Authorization

    func requestWhenInUse() { mgr.requestWhenInUseAuthorization() }
    func requestAlways()    { mgr.requestAlwaysAuthorization() }

    // MARK: Region Monitoring Wrappers

    func startMonitoring(region: CLCircularRegion) {
        mgr.startMonitoring(for: region)
        mgr.requestState(for: region)
    }

    func stopMonitoring(region: CLCircularRegion) {
        mgr.stopMonitoring(for: region)
    }

    func monitoredRegions() -> [CLRegion] {
        Array(mgr.monitoredRegions)
    }

    func requestState(for region: CLRegion) {
        mgr.requestState(for: region)
    }

    // MARK: Power Services

    func startSignificant() { mgr.startMonitoringSignificantLocationChanges() }
    func stopSignificant()  { mgr.stopMonitoringSignificantLocationChanges() }

    func startVisits() { mgr.startMonitoringVisits() }
    func stopVisits()  { mgr.stopMonitoringVisits() }

    // One-shot location (used for prioritization / recenter)
    func requestLocation() { mgr.requestLocation() }
}

// MARK: - CLLocationManagerDelegate
extension LocationService: CLLocationManagerDelegate {
    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        let status  = manager.authorizationStatus
        let precise = manager.accuracyAuthorization == .fullAccuracy
        delegate?.didChangeAuth(status: status, precise: precise)
    }

    func locationManager(_ manager: CLLocationManager, didEnterRegion region: CLRegion) {
        delegate?.didEnter(region: region)
    }

    func locationManager(_ manager: CLLocationManager, didExitRegion region: CLRegion) {
        delegate?.didExit(region: region)
    }

    func locationManager(_ manager: CLLocationManager, didVisit visit: CLVisit) {
        delegate?.didVisit(visit)
    }

    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard let loc = locations.last else { return }
        delegate?.didUpdateSignificant(loc)
    }

    func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        delegate?.didFail(error)
    }

    func locationManager(_ manager: CLLocationManager,
                         didDetermineState state: CLRegionState,
                         for region: CLRegion) {
        delegate?.didDetermineState(state, for: region)
    }
}
