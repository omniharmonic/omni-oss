@preconcurrency import AVFoundation
import OmniCore
#if os(macOS)
import CoreAudio
#endif

/// Reads where audio would come out right now. Read when a voice session starts.
@MainActor enum VoiceOutputRouteReader {
    static func current() -> VoiceOutputRoute {
        #if os(iOS)
        // The first output of the current route. (The route can still change when capture starts; then the
        // usual protections apply: echo settling, the self-echo check, and the monitor's own failure notice.)
        guard let port = AVAudioSession.sharedInstance().currentRoute.outputs.first?.portType else { return .unknown }
        return route(forPort: port.rawValue)
        #else
        return route(forTransport: defaultOutputTransport())
        #endif
    }
    /// `AVAudioSession.Port` raw values, by name so the mapping is one table tested on any platform.
    nonisolated static func route(forPort port: String) -> VoiceOutputRoute {
        switch port {
        case "Speaker", "Receiver": .builtIn
        case "Headphones", "HeadsetMic": .headphones
        case "BluetoothHFP", "BluetoothA2DPOutput", "BluetoothLE": .bluetooth
        case "USBAudio", "Thunderbolt", "PCI", "Firewire", "FireWire": .usb // a wired audio interface, played by this device
        case "AirPlay": .airPlay
        case "HDMIOutput", "DisplayPort": .display
        case "CarAudio": .car
        case "LineOut": .lineOut
        default: .unknown
        }
    }
    /// CoreAudio transport types (four-character codes) of the Mac's default output device.
    nonisolated static func route(forTransport transport: UInt32?) -> VoiceOutputRoute {
        switch transport {
        case 0x626C_746E: .builtIn      // 'bltn'
        case 0x626C_7565, 0x626C_6561: .bluetooth // 'blue', 'blea'
        case 0x7573_6220, 0x7468_756E, 0x7063_6920, 0x3133_3934: .usb // 'usb ', 'thun', 'pci ', '1394': wired interfaces
        case 0x6169_7270: .airPlay      // 'airp'
        case 0x6864_6D69, 0x6470_7274: .display // 'hdmi', 'dprt'
        // Anything else ('virt', 'grup', 'eavb', Continuity, unreadable) has an unknown delay.
        default: .unknown
        }
    }
    #if os(macOS)
    private static func defaultOutputTransport() -> UInt32? {
        var device = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &device) == noErr, device != kAudioObjectUnknown else { return nil }
        var transport: UInt32 = 0
        size = UInt32(MemoryLayout<UInt32>.size)
        address.mSelector = kAudioDevicePropertyTransportType
        guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, &transport) == noErr else { return nil }
        return transport
    }
    #endif
}
