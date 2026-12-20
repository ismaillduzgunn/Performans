import SwiftUI
import UIKit

// MARK: - Ölçüm sınıfı

final class DeviceMonitor: NSObject, ObservableObject {
    @Published var batteryPercent: Int = 0
    @Published var chargeStateText: String = "-"
    /// Bataryanın saatlik değişimi (0...1 oranı). Şarjda pozitif, deşarjda negatif.
    @Published var chargeRatePerHour: Double? = nil
    @Published var thermalText: String = "-"
    @Published var thermalLevel: Int = 0
    @Published var lowPower: Bool = false
    @Published var fps: Int = 0
    @Published var cpuPercent: Double = 0
    @Published var appMemoryMB: Double = 0

    private var timer: Timer?
    private var displayLink: CADisplayLink?
    private var frameCount = 0
    private var lastFPSTime: CFTimeInterval = 0
    private var lastLevel: Float = -1
    private var lastState: UIDevice.BatteryState = .unknown
    // Yalnızca yüzde DEĞİŞTİĞİ anlar kaydedilir (ilk örnek yanlış olmasın diye)
    private var samples: [(date: Date, level: Float)] = []
    private var previousCPU: host_cpu_load_info?

    func start() {
        guard timer == nil else { return }
        UIDevice.current.isBatteryMonitoringEnabled = true
        UIApplication.shared.isIdleTimerDisabled = true   // ekran kapanmasın
        lastLevel = UIDevice.current.batteryLevel
        lastState = UIDevice.current.batteryState

        let link = CADisplayLink(target: self, selector: #selector(tick(_:)))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
        link.add(to: .main, forMode: .common)
        displayLink = link

        let t = Timer(timeInterval: 1, repeats: true) { [weak self] _ in self?.refresh() }
        RunLoop.main.add(t, forMode: .common)
        timer = t
        refresh()
    }

    func stop() {
        timer?.invalidate(); timer = nil
        displayLink?.invalidate(); displayLink = nil
        UIApplication.shared.isIdleTimerDisabled = false
    }

    // MARK: FPS (bu uygulamanın ekran yenileme hızı)

    @objc private func tick(_ link: CADisplayLink) {
        if lastFPSTime == 0 { lastFPSTime = link.timestamp; return }
        frameCount += 1
        let elapsed = link.timestamp - lastFPSTime
        if elapsed >= 1 {
            fps = Int((Double(frameCount) / elapsed).rounded())
            frameCount = 0
            lastFPSTime = link.timestamp
        }
    }

    // MARK: Saniyelik güncelleme

    private func refresh() {
        let device = UIDevice.current
        let level = device.batteryLevel
        let state = device.batteryState

        batteryPercent = level >= 0 ? Int((level * 100).rounded()) : 0

        switch state {
        case .charging: chargeStateText = "Şarj oluyor"
        case .full: chargeStateText = "Dolu"
        case .unplugged: chargeStateText = "Şarjda değil"
        default: chargeStateText = "Bilinmiyor"
        }

        // Şarj hızı tahmini: yüzde değişim anları arasındaki süreden hesaplanır
        if state != lastState {
            samples.removeAll()
            lastState = state
            lastLevel = level
            chargeRatePerHour = nil
        } else if level != lastLevel, level >= 0 {
            samples.append((Date(), level))
            if samples.count > 8 { samples.removeFirst() }
            lastLevel = level
        }
        if samples.count >= 2, let first = samples.first, let last = samples.last {
            let hours = last.date.timeIntervalSince(first.date) / 3600
            if hours > 0 {
                chargeRatePerHour = Double(last.level - first.level) / hours
            }
        }

        // Isı durumu (iOS gerçek derece vermez, 4 seviye verir)
        switch ProcessInfo.processInfo.thermalState {
        case .nominal: thermalText = "Normal"; thermalLevel = 0
        case .fair: thermalText = "Hafif ısınmış"; thermalLevel = 1
        case .serious: thermalText = "Yüksek"; thermalLevel = 2
        case .critical: thermalText = "Kritik"; thermalLevel = 3
        @unknown default: thermalText = "Bilinmiyor"; thermalLevel = 0
        }

        lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
        cpuPercent = readCPUUsage()
        appMemoryMB = readAppMemoryMB()
    }

    // MARK: CPU ve bellek

    private func readCPUUsage() -> Double {
        var size = mach_msg_type_number_t(MemoryLayout<host_cpu_load_info_data_t>.stride / MemoryLayout<integer_t>.stride)
        var info = host_cpu_load_info()
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(size)) {
                host_statistics(mach_host_self(), HOST_CPU_LOAD_INFO, $0, &size)
            }
        }
        guard result == KERN_SUCCESS else { return 0 }
        defer { previousCPU = info }
        guard let prev = previousCPU else { return 0 }

        let user = Double(info.cpu_ticks.0 &- prev.cpu_ticks.0)
        let system = Double(info.cpu_ticks.1 &- prev.cpu_ticks.1)
        let idle = Double(info.cpu_ticks.2 &- prev.cpu_ticks.2)
        let nice = Double(info.cpu_ticks.3 &- prev.cpu_ticks.3)
        let total = user + system + idle + nice
        return total > 0 ? (user + system + nice) / total * 100 : 0
    }

    private func readAppMemoryMB() -> Double {
        var info = mach_task_basic_info()
        var count = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size) / 4
        let kr = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: 1) {
                task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count)
            }
        }
        return kr == KERN_SUCCESS ? Double(info.resident_size) / 1_048_576 : 0
    }
}

// MARK: - Arayüz

struct ContentView: View {
    @StateObject private var monitor = DeviceMonitor()
    @AppStorage("capacityWh") private var capacityWh: Double = 13.0

    private var wattText: String {
        guard let rate = monitor.chargeRatePerHour else { return "Ölçülüyor…" }
        let watts = rate * capacityWh
        return (watts >= 0 ? "+" : "−") + String(format: "%.1f W", abs(watts))
    }

    private var thermalColor: Color {
        [Color.green, Color.yellow, Color.orange, Color.red][min(monitor.thermalLevel, 3)]
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    row("Batarya", "%\(monitor.batteryPercent)")
                    row("Durum", monitor.chargeStateText)
                    row("Tahmini güç", wattText, color: .blue)
                    Stepper(value: $capacityWh, in: 5...25, step: 0.5) {
                        Text("Batarya kapasitesi: \(capacityWh, specifier: "%.1f") Wh")
                    }
                } header: {
                    Text("Şarj")
                } footer: {
                    Text("Watt değeri, yüzde artış hızı × kapasiteden hesaplanan bir tahmindir; birkaç dakika sonra oturur. Kapasiteyi telefon modelinize göre ayarlayın.")
                }

                Section("Sıcaklık") {
                    row("Isı durumu", monitor.thermalText, color: thermalColor)
                    row("Düşük güç modu", monitor.lowPower ? "Açık" : "Kapalı")
                }

                Section {
                    row("FPS (bu uygulama)", "\(monitor.fps)")
                    row("CPU kullanımı", String(format: "%%%.0f", monitor.cpuPercent))
                    row("Uygulama belleği", String(format: "%.0f MB", monitor.appMemoryMB))
                } header: {
                    Text("Performans")
                } footer: {
                    Text("iOS, üçüncü taraf uygulamalara gerçek GPU sıcaklığını, derece cinsinden pil sıcaklığını, anlık watt değerini ve diğer uygulamaların FPS'ini vermez.")
                }
            }
            .navigationTitle("Telefon Monitörü")
        }
        .onAppear { monitor.start() }
        .onDisappear { monitor.stop() }
    }

    private func row(_ title: String, _ value: String, color: Color = .primary) -> some View {
        HStack {
            Text(title)
            Spacer()
            Text(value).monospacedDigit().foregroundColor(color).bold()
        }
    }
}

@main
struct TelefonMonitoruApp: App {
    var body: some Scene {
        WindowGroup { ContentView() }
    }
}
