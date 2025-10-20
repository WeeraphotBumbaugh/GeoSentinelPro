import SwiftUI

struct SettingsView: View {
    @EnvironmentObject var vm: GeoVM

    var body: some View {
        Form {
            // Dwell & Debounce
            Section("Dwell & Debounce") {
                Stepper(
                    "Dwell: \(vm.settings.dwellSeconds)s",
                    value: Binding(
                        get: { vm.settings.dwellSeconds },
                        set: { vm.settings.dwellSeconds = $0 }
                    ),
                    in: 5...180,
                    step: 5
                )
                Stepper(
                    "Exit Debounce: \(vm.settings.exitDebounceSeconds)s",
                    value: Binding(
                        get: { vm.settings.exitDebounceSeconds },
                        set: { vm.settings.exitDebounceSeconds = $0 }
                    ),
                    in: 5...180,
                    step: 5
                )
            }

            // Battery
            Section("Battery") {
                Picker(
                    "Mode",
                    selection: Binding(
                        get: { vm.settings.batteryMode },
                        set: { vm.settings.batteryMode = $0 }
                    )
                ) {
                    ForEach(BatteryMode.allCases) { mode in
                        Text(mode.title).tag(mode)
                    }
                }
                .pickerStyle(.segmented)
            }

            // Limits
            Section("Limits") {
                Stepper(
                    "Monitor up to: \(vm.settings.maxMonitored)",
                    value: Binding(
                        get: { vm.settings.maxMonitored },
                        set: { vm.settings.maxMonitored = $0 }
                    ),
                    in: 1...20
                )
                Text("System hard limit is 20.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            // Persist
            Section {
                Button("Save Settings") { vm.save() }
            }

            // Troubleshooting
            Section("Troubleshooting") {
                VStack(alignment: .leading, spacing: 8) {
                    Button("Dump Location Debug") { vm.dumpLocationDebug() }
                    Button("Try Upgrade to Always") { vm.upgradeToAlwaysSmart() }
                }
                .font(.caption) // apply to the container, not Section
            }

            // Profiles (if you added Geo-Profiles)
            Section("Profiles") {
                Picker(
                    "Active Profile",
                    selection: Binding(
                        get: { vm.activeProfileID ?? vm.profiles.first?.id },
                        set: { id in if let id { vm.setActiveProfile(id) } }
                    )
                ) {
                    ForEach(vm.profiles) { p in
                        Text(p.name).tag(Optional.some(p.id))
                    }
                }

                HStack {
                    Button("Add Profile") {
                        vm.addProfile(named: "Profile \(vm.profiles.count + 1)")
                    }
                    .buttonStyle(.bordered)

                    if let active = vm.activeProfileID {
                        Button("Rename") {
                            vm.renameProfile(id: active, to: "Profile \(Int.random(in: 100...999))")
                        }
                        .buttonStyle(.bordered)

                        Button("Delete") {
                            vm.deleteProfile(id: active)
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(.red)
                    }
                }
                .font(.caption)
            }
        }
        .navigationTitle("Settings")
    }
}
