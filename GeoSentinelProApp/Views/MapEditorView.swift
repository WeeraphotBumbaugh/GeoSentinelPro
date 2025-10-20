import SwiftUI
import MapKit
import UIKit

struct MapEditorView: View {
    @EnvironmentObject var vm: GeoVM
    @Environment(\.openURL) private var openURL
    @State private var mapPosition: MapCameraPosition = .userLocation(fallback: .automatic)

    var body: some View {
        VStack {
            MapReader { proxy in
                Map(position: $mapPosition) {
                    ForEach(vm.regions.filter { $0.enabled }) { r in
                        let coord = CLLocationCoordinate2D(latitude: r.latitude, longitude: r.longitude)
                        Annotation(r.name, coordinate: coord) {
                            ZStack {
                                Circle().fill(.blue.opacity(0.2)).frame(width: 14, height: 14)
                                Circle().strokeBorder(.blue, lineWidth: 2).frame(width: 14, height: 14)
                            }
                        }
                        MapCircle(center: coord, radius: r.radius).stroke(.blue, lineWidth: 1)
                    }
                    UserAnnotation()
                }
                .mapControls {
                    MapUserLocationButton()
                    MapPitchToggle()
                    MapCompass()
                    MapScaleView()
                }
                // Tap to add a region at the touch point
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onEnded { value in
                            guard let coord = proxy.convert(value.location, from: .local) else { return }
                            let new = GeoRegion(
                                name: "Pin",
                                latitude: coord.latitude,
                                longitude: coord.longitude,
                                radius: 200
                            )
                            vm.addRegion(new)
                        }
                )
                // Status + CTAs overlay
                .overlay(alignment: .topLeading) {
                    VStack(alignment: .leading, spacing: 8) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Auth: \(vm.authStatusDescription)")
                            Text("Precise: \(vm.preciseEnabled.description)")
                        }
                        .font(.caption)

                        if vm.canUpgradeToAlways {
                            HStack(spacing: 8) {
                                Image(systemName: "location.circle")
                                Text("Upgrade to Always for reliable background enter/exit.")
                                Button("Allow Always") { vm.upgradeToAlways() }
                                    .buttonStyle(.borderedProminent)
                                    .font(.caption)
                            }
                            .font(.caption2)
                        }

                        if !vm.preciseEnabled {
                            HStack(spacing: 8) {
                                Image(systemName: "exclamationmark.triangle")
                                Text("Precise Location is off. Larger radii recommended.")
                                Button("Enable in Settings") {
                                    if let url = URL(string: UIApplication.openSettingsURLString) {
                                        openURL(url)
                                    }
                                }
                                .buttonStyle(.bordered)
                                .font(.caption)
                            }
                            .font(.caption2)
                        }
                    }
                    .padding(8)
                    .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 8))
                    .padding()
                }
            }

            HStack {
                Button {
                    vm.toggleBatteryMode()
                } label: {
                    Label(vm.settings.batteryMode.title,
                          systemImage: vm.settings.batteryMode == .saver ? "leaf" : "target")
                }

                Spacer()

                Button("Upgrade to Always") { vm.upgradeToAlways() }
                    .disabled(!vm.canUpgradeToAlways)
            }
            .padding(.horizontal)
            .padding(.bottom, 8)
        }
    }
}
