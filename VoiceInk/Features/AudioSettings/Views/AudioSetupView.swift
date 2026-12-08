import CoreAudio
import SwiftUI

@MainActor
struct AudioSetupView: View {
    @ObservedObject private var audioDeviceManager = AudioDeviceManager.shared
    @ObservedObject private var mediaController = MediaController.shared
    @ObservedObject private var playbackController = PlaybackController.shared
    @State private var refreshIconRotation = 0.0

    var body: some View {
        SettingsPage(title: "Audio") {
            SettingsSection("Audio Input") {
                inputSettingsRows
            } accessory: {
                refreshMicrophonesButton
            }

            if usesPriorityOrder {
                SettingsSection("Priority Order") {
                    priorityOrderRows
                }
            }

            SettingsSection("Recording Sounds") {
                CustomSoundSettingsView()
            }

            SettingsSection("Recording Behavior") {
                Toggle("Mute Audio While Recording", isOn: $mediaController.isSystemMuteEnabled)
                    .searchAnchor(.muteAudioWhileRecording)

                Toggle("Pause Media While Recording", isOn: $playbackController.isPauseMediaEnabled)
                    .searchAnchor(.pauseMediaWhileRecording)

                SettingsPicker(
                    "Resume Delay",
                    selection: $mediaController.audioResumptionDelay,
                    options: [0, 1, 2, 3, 4, 5],
                    title: { Self.resumeDelayTitle($0) }
                )
                .disabled(!canEditResumeDelay)
                .searchAnchor(.resumeDelay)
            }
        }
        .searchScrollTarget()
    }

    @ViewBuilder
    private var inputSettingsRows: some View {
        Picker("Microphone Mode", selection: inputRouteSelection) {
            Text("Follow macOS Default").tag(InputRoute.systemDefault)
            Text("Selected Microphone").tag(InputRoute.singleMicrophone)
            Text("Priority Order").tag(InputRoute.priorityOrder)
        }
        .pickerStyle(.menu)
        .searchAnchor(.microphoneMode)

        if audioDeviceManager.inputMode == .systemDefault {
            LabeledContent("macOS Default Input", value: systemDefaultSourceTitle)
            Text("ForIT Dictate follows the input selected in macOS, including during recording.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        } else if audioDeviceManager.inputMode == .custom {
            Picker("Microphone", selection: microphoneSelection) {
                if let selectedDeviceUID,
                    !audioDeviceManager.availableDevices.contains(where: { $0.uid == selectedDeviceUID }) {
                    Text("Saved Microphone (Unavailable)").tag(selectedDeviceUID)
                        .disabled(true)
                } else if audioDeviceManager.availableDevices.isEmpty {
                    Text("No microphones found").tag("")
                        .disabled(true)
                }
                ForEach(audioDeviceManager.availableDevices, id: \.uid) { device in
                    Text(device.name).tag(device.uid)
                }
            }
            .pickerStyle(.menu)
            .searchAnchor(.microphone)
        }

        if !usesPriorityOrder {
            if let deviceID = audioDeviceManager.resolveCurrentRecordingDevice().deviceID {
                AudioInputChannelsView(deviceID: deviceID)
            }
        }
    }

    private var refreshMicrophonesButton: some View {
        // Smaller to fit the section header.
        GlassIconButton(
            systemImage: "arrow.clockwise",
            help: "Refresh Microphones",
            rotation: .degrees(refreshIconRotation),
            size: 24
        ) {
            refreshMicrophones()
        }
    }

    @ViewBuilder
    private var priorityOrderRows: some View {
        if prioritizedDevicesInDisplayOrder.isEmpty {
            Text("Add microphones in the order ForIT Dictate should try them.")
                .foregroundStyle(.secondary)
        } else {
            ForEach(prioritizedDevicesInDisplayOrder) { device in
                priorityDeviceRow(for: device)
            }
        }

        if !availableDevicesNotInPriorityOrder.isEmpty {
            ForEach(availableDevicesNotInPriorityOrder, id: \.uid) { device in
                availablePriorityDeviceRow(for: device)
            }
        }
    }

    private var inputRouteSelection: Binding<InputRoute> {
        Binding(
            get: {
                switch audioDeviceManager.inputMode {
                case .systemDefault: return .systemDefault
                case .custom: return .singleMicrophone
                case .prioritized: return .priorityOrder
                }
            },
            set: { route in
                switch route {
                case .systemDefault:
                    audioDeviceManager.selectInputMode(.systemDefault)
                case .singleMicrophone:
                    selectSingleMicrophoneMode()
                case .priorityOrder:
                    selectPriorityOrderMode()
                }
            }
        )
    }

    private var microphoneSelection: Binding<String> {
        Binding(
            get: { selectedDeviceUID ?? "" },
            set: { uid in
                guard let device = audioDeviceManager.availableDevices.first(where: { $0.uid == uid }) else { return }
                audioDeviceManager.selectDeviceAndSwitchToCustomMode(id: device.id)
            }
        )
    }

    private func availablePriorityDeviceRow(for device: (id: AudioDeviceID, uid: String, name: String)) -> some View {
        Button {
            audioDeviceManager.addPrioritizedDevice(uid: device.uid, name: device.name)
        } label: {
            HStack(spacing: 8) {
                Label(device.name, systemImage: "plus.circle")
                    .lineLimit(1)

                Spacer()

                Text("Add")
                    .foregroundStyle(.secondary)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func priorityDeviceRow(for prioritizedDevice: PrioritizedDevice) -> some View {
        let device = audioDeviceManager.availableDevices.first { $0.uid == prioritizedDevice.id }
        let isAvailable = device != nil
        let isActive = device.map { audioDeviceManager.getCurrentDevice() == $0.id } ?? false

        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text("\(prioritizedDevice.priority + 1)")
                    .font(.body.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .frame(width: 22, alignment: .leading)

                VStack(alignment: .leading, spacing: 2) {
                    Text(prioritizedDevice.name)
                        .foregroundStyle(isAvailable ? .primary : .secondary)
                        .lineLimit(1)

                    if !isAvailable {
                        Text("Unavailable")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                Spacer()

                if isActive {
                    Label("Active", systemImage: "checkmark.circle.fill")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .labelStyle(.titleAndIcon)
                }

                HStack(spacing: 4) {
                    Button {
                        movePrioritizedDeviceUp(prioritizedDevice)
                    } label: {
                        Image(systemName: "chevron.up")
                    }
                    .disabled(prioritizedDevice.id == prioritizedDevicesInDisplayOrder.first?.id)
                    .help("Move up")

                    Button {
                        movePrioritizedDeviceDown(prioritizedDevice)
                    } label: {
                        Image(systemName: "chevron.down")
                    }
                    .disabled(prioritizedDevice.id == prioritizedDevicesInDisplayOrder.last?.id)
                    .help("Move down")

                    Button {
                        audioDeviceManager.removePrioritizedDevice(id: prioritizedDevice.id)
                    } label: {
                        Image(systemName: "minus.circle")
                    }
                    .help("Remove")
                }
                .buttonStyle(.borderless)
                .controlSize(.small)
            }

            if let device {
                AudioInputChannelsView(deviceID: device.id)
            }
        }
    }

    private func selectSingleMicrophoneMode() {
        // Follow/Priority changes leave the custom preference intact, including
        // when its device is temporarily absent or this view has been reopened.
        if let savedUID = UserDefaults.standard.selectedAudioDeviceUID {
            if let device = audioDeviceManager.availableDevices.first(where: { $0.uid == savedUID }) {
                audioDeviceManager.selectDeviceAndSwitchToCustomMode(id: device.id)
            } else {
                audioDeviceManager.selectInputMode(.custom)
            }
        } else {
            let defaultDeviceID = audioDeviceManager.getSystemDefaultDevice()
            if let device = audioDeviceManager.availableDevices.first(where: { $0.id == defaultDeviceID })
                ?? audioDeviceManager.availableDevices.first {
                audioDeviceManager.selectDeviceAndSwitchToCustomMode(id: device.id)
            } else {
                audioDeviceManager.selectInputMode(.custom)
            }
        }
    }

    private func selectPriorityOrderMode() {
        audioDeviceManager.selectInputMode(.prioritized)
    }

    private var selectedDeviceUID: String? {
        if let savedUID = UserDefaults.standard.selectedAudioDeviceUID { return savedUID }
        return audioDeviceManager.availableDevices.first { $0.id == audioDeviceManager.selectedDeviceID }?.uid
            ?? audioDeviceManager.availableDevices.first?.uid
    }

    private var systemDefaultSourceTitle: String {
        audioDeviceManager.getSystemDefaultDeviceName() ?? String(localized: "No microphones found")
    }

    private func refreshMicrophones() {
        withAnimation(.easeInOut(duration: 0.35)) {
            refreshIconRotation += 360
        }
        audioDeviceManager.loadAvailableDevices()
    }

    private var usesPriorityOrder: Bool {
        audioDeviceManager.inputMode == .prioritized
    }

    private var prioritizedDevicesInDisplayOrder: [PrioritizedDevice] {
        audioDeviceManager.prioritizedDevices.sorted { $0.priority < $1.priority }
    }

    private var availableDevicesNotInPriorityOrder: [(id: AudioDeviceID, uid: String, name: String)] {
        audioDeviceManager.availableDevices.filter { device in
            !audioDeviceManager.prioritizedDevices.contains { $0.id == device.uid }
        }
    }

    private static func resumeDelayTitle(_ delay: Double) -> String {
        switch delay {
        case 0: String(localized: "0s")
        case 1: String(localized: "1s")
        case 2: String(localized: "2s")
        case 3: String(localized: "3s")
        case 4: String(localized: "4s")
        case 5: String(localized: "5s")
        default: String(format: "%gs", delay)
        }
    }

    private var canEditResumeDelay: Bool {
        mediaController.isSystemMuteEnabled || playbackController.isPauseMediaEnabled
    }

    private func movePrioritizedDeviceUp(_ device: PrioritizedDevice) {
        var devices = prioritizedDevicesInDisplayOrder
        guard let currentIndex = devices.firstIndex(where: { $0.id == device.id }),
            currentIndex > 0
        else { return }

        devices.swapAt(currentIndex, currentIndex - 1)
        updatePriorities(devices)
    }

    private func movePrioritizedDeviceDown(_ device: PrioritizedDevice) {
        var devices = prioritizedDevicesInDisplayOrder
        guard let currentIndex = devices.firstIndex(where: { $0.id == device.id }),
            currentIndex < devices.count - 1
        else { return }

        devices.swapAt(currentIndex, currentIndex + 1)
        updatePriorities(devices)
    }

    private func updatePriorities(_ devices: [PrioritizedDevice]) {
        let updatedDevices = devices.enumerated().map { index, device in
            PrioritizedDevice(id: device.id, name: device.name, priority: index, modelUID: device.modelUID)
        }
        audioDeviceManager.updatePriorities(devices: updatedDevices)
    }
}

private enum InputRoute: Hashable {
    case systemDefault
    case singleMicrophone
    case priorityOrder
}
