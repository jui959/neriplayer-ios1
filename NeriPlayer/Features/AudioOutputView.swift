import SwiftUI
import AVFoundation
import AVKit
import Combine

// MARK: - 音訊輸出（目前裝置 / 取樣率 / AirPlay 路由選擇）
//
// 誠實限制：iOS 沒有 USB DAC 獨佔模式（不像 Android USB Audio / Windows WASAPI
// exclusive），App 無法繞過系統混音器、無法強制 bit-perfect 或指定 DAC 取樣率；
// 輸出裝置與取樣率由系統依目前路由決定，下方顯示的是 AVAudioSession
// currentRoute 與 sampleRate（系統音訊工作階段取樣率）。

@MainActor
final class AudioOutputMonitor: ObservableObject {
    static let shared = AudioOutputMonitor()

    @Published private(set) var outputNames: [String] = []
    @Published private(set) var outputTypes: [String] = []
    @Published private(set) var sampleRate: Double = 0
    @Published private(set) var outputChannels: Int = 0

    private var observers: [NSObjectProtocol] = []

    private init() {
        refresh()
        let center = NotificationCenter.default
        for name in [AVAudioSession.routeChangeNotification,
                     AVAudioSession.mediaServicesWereResetNotification] {
            observers.append(center.addObserver(forName: name, object: nil,
                                                queue: .main) { [weak self] _ in
                Task { @MainActor in self?.refresh() }
            })
        }
    }

    func refresh() {
        let session = AVAudioSession.sharedInstance()
        let outputs = session.currentRoute.outputs
        outputNames = outputs.map(\.portName)
        outputTypes = outputs.map { Self.portTypeLabel($0.portType) }
        sampleRate = session.sampleRate
        outputChannels = session.outputNumberOfChannels
    }

    var primaryOutputDescription: String {
        guard let name = outputNames.first else { return "未知裝置" }
        if let type = outputTypes.first, !type.isEmpty, type != name {
            return "\(name)（\(type)）"
        }
        return name
    }

    var sampleRateDescription: String {
        guard sampleRate > 0 else { return "—" }
        let khz = sampleRate / 1000
        return khz == khz.rounded()
            ? String(format: "%.0f kHz", khz)
            : String(format: "%.1f kHz", khz)
    }

    private static func portTypeLabel(_ type: AVAudioSession.Port) -> String {
        switch type {
        case .builtInSpeaker: return "內建喇叭"
        case .builtInReceiver: return "聽筒"
        case .headphones: return "有線耳機"
        case .bluetoothA2DP, .bluetoothLE, .bluetoothHFP: return "藍芽"
        case .airPlay: return "AirPlay"
        case .usbAudio: return "USB 音訊"
        case .carAudio: return "車用音響"
        case .HDMI: return "HDMI"
        case .lineOut: return "線路輸出"
        default: return type.rawValue
        }
    }
}

/// 系統路由選擇器（AirPlay / 輸出裝置），AVRoutePickerView 包裝。
struct AudioRoutePickerView: UIViewRepresentable {
    func makeUIView(context: Context) -> AVRoutePickerView {
        let picker = AVRoutePickerView()
        picker.prioritizesVideoDevices = false
        picker.activeTintColor = .systemBlue
        picker.tintColor = .label
        return picker
    }

    func updateUIView(_ uiView: AVRoutePickerView, context: Context) {}
}

// MARK: - 設定區塊（設定頁最小接線）

struct AudioOutputSettingsSection: View {
    @ObservedObject private var monitor = AudioOutputMonitor.shared

    var body: some View {
        Section("音訊輸出") {
            HStack {
                Label("目前輸出裝置", systemImage: "hifispeaker.fill")
                Spacer()
                Text(monitor.primaryOutputDescription)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            HStack {
                Label("取樣率", systemImage: "waveform.path")
                Spacer()
                Text(monitor.sampleRateDescription)
                    .foregroundStyle(.secondary)
            }
            if monitor.outputChannels > 0 {
                HStack {
                    Label("輸出聲道", systemImage: "speaker.wave.2")
                    Spacer()
                    Text("\(monitor.outputChannels) 聲道")
                        .foregroundStyle(.secondary)
                }
            }
            HStack {
                Label("選擇 AirPlay / 輸出路由", systemImage: "airplayaudio")
                Spacer()
                AudioRoutePickerView()
                    .frame(width: 44, height: 32)
            }
            Text("取樣率為系統音訊工作階段（AVAudioSession）的目前值，隨輸出裝置由系統決定。iOS 沒有 USB DAC 獨佔模式：App 無法繞過系統混音器、強制 bit-perfect 或指定 DAC 取樣率；接 USB DAC 時系統會自動切換路由，實際取樣率以系統與 DAC 協商結果為準。")
                .font(.caption).foregroundStyle(.secondary)
        }
        .onAppear { monitor.refresh() }
    }
}
