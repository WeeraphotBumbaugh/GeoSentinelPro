import SwiftUI
import MapKit

struct RootView: View {
    @EnvironmentObject var vm: GeoVM

    var body: some View {
        TabView {
            RegionListView()
                .tabItem { Label("Regions", systemImage: "mappin.and.ellipse") }
            MapEditorView()
                .tabItem { Label("Map", systemImage: "map.circle") }
            DebugConsoleView()
                .tabItem { Label("Debug", systemImage: "terminal") }
            SettingsView()
                .tabItem { Label("Settings", systemImage: "gearshape") }
        }
        .overlay(alignment: .top) {
            if let text = vm.toastText {
                ToastView(text: text)
                    .transition(.move(edge: .top).combined(with: .opacity))
                    .animation(.easeInOut(duration: 0.2), value: vm.toastText)
                    .zIndex(1)
            }
        }
    }
}

struct RegionListView: View {
    @EnvironmentObject var vm: GeoVM
    @State private var editing: GeoRegion? = nil

    var body: some View {
        NavigationStack {
            List {
                ForEach(vm.regionsInActiveProfile) { r in
                    HStack {
                        VStack(alignment: .leading) {
                            Text(r.name).font(.headline)
                            Text("\(r.latitude, specifier: "%.5f"), \(r.longitude, specifier: "%.5f") • \(Int(r.radius)) m")
                                .font(.caption).foregroundStyle(.secondary)
                            Text(vm.statusLine(for: r.id))
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Toggle("", isOn: Binding(
                            get: { r.enabled },
                            set: { _ in vm.toggleEnabled(r.id) }
                        ))
                        .labelsHidden()
                        Button { editing = r } label: { Image(systemName: "pencil") }
                            .buttonStyle(.borderless)
                    }
                }
                .onDelete { idx in
                    let items = vm.regionsInActiveProfile
                    for i in idx {
                        vm.deleteRegion(items[i].id)
                    }
                }
            }
            .navigationTitle("GeoSentinel Pro")
            .toolbar {
                // Add (+)
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        editing = vm.defaultNewRegionTemplate()
                    } label: {
                        Label("Add", systemImage: "plus")
                    }
                }
                // Check States
                ToolbarItem(placement: .automatic) {
                    Button {
                        vm.refreshStates()
                    } label: {
                        Label("Check States", systemImage: "dot.radiowaves.left.and.right")
                    }
                }
            }

            .sheet(item: $editing) { region in
                RegionEditorSheet(region: region) { updated in
                    if vm.regions.contains(where: { $0.id == updated.id }) { vm.updateRegion(updated) }
                    else { vm.addRegion(updated) }
                }
            }
        }
    }
}

struct RegionEditorSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State var region: GeoRegion
    var onSave: (GeoRegion) -> Void

    var body: some View {
        NavigationStack {
            Form {
                TextField("Name", text: $region.name)
                Stepper("Radius: \(Int(region.radius)) m", value: $region.radius, in: 50...2000, step: 25)
                Toggle("Notify on Entry", isOn: $region.notifyOnEntry)
                Toggle("Notify on Exit", isOn: $region.notifyOnExit)
                HStack {
                    Text("Lat"); TextField("Lat", value: $region.latitude, format: .number).keyboardType(.decimalPad)
                    Text("Lon"); TextField("Lon", value: $region.longitude, format: .number).keyboardType(.decimalPad)
                }
            }
            .navigationTitle("Edit Region")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) { Button("Save") { onSave(region); dismiss() } }
            }
        }
    }
}

private struct ToastView: View {
    let text: String
    var body: some View {
        Text(text)
            .font(.caption)
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .foregroundStyle(.white)
            .background(.black.opacity(0.85), in: Capsule())
            .shadow(radius: 6)
            .padding(.top, 12)
    }
}
