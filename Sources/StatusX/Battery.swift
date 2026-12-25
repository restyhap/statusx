import Foundation
import IOKit
import IOKit.ps

/// 充满 / 剩余时间读数：`estimated == true` 表示按容量与电流推算，系统精确值到达后替换
struct BatteryTime: Equatable {
    var minutes: Double
    var estimated: Bool
}

/// 电池当前阶段（用于状态切换与界面展示）
enum BatteryPhase: String, Equatable {
    case charging
    case full
    case onAC
    case discharging
}

struct BatteryState: Equatable {
    var percent: Int
    /// 正在充电（充满后为 false）
    var charging: Bool
    /// 已接电源
    var onAC: Bool
    /// 已充满
    var full: Bool
    /// 当前实际容量（mAh）
    var currentCapacity: Int?
    /// 满充容量（mAh，电池健康度里的「真实容量」）
    var fullCapacity: Int?
    /// 设计容量（mAh）
    var designCapacity: Int?
    var cycles: Int?
    /// 电流绝对值（mA）。不同机型符号约定不同，统一取绝对值；读不到为 nil
    var amperage: Int?
    /// 充满时间：估算先行，系统精确值到达后替换
    var timeToFull: BatteryTime?
    /// 剩余使用时间（使用电池时）
    var timeToEmpty: BatteryTime?

    var phase: BatteryPhase {
        if !onAC { return .discharging }
        if full { return .full }
        if charging { return .charging }
        return .onAC
    }

    /// 充电电流（mA）：充电时取实测值，未充电显示 0；电流读不到为 nil
    var chargeCurrentMa: Int? {
        guard let amperage else { return nil }
        return charging ? amperage : 0
    }
}

/// 电池采样：直接读 AppleSmartBattery 注册表（0.25s 级），状态切换不再等 IOPS 两秒刷新。
/// 时间先用「剩余 mAh / 电流」算估算值；IOPS 给出精确时间后替换，避免界面空白或延迟。
final class BatterySampler {

    private var lastChargeCurrent: (ma: Int, at: TimeInterval)?

    func sample() -> BatteryState? {
        let now = CFAbsoluteTimeGetCurrent()
        if let path = ProcessInfo.processInfo.environment["STATUSX_BATTERY_SIM"], !path.isEmpty {
            return sampleSimulation(path: path, now: now)
        }

        let reg = registryProperties()
        let iops = powerSourceDescription()
        guard reg != nil || iops != nil else { return nil }

        let bd = reg?["BatteryData"] as? [String: Any]
        let cd = reg?["ChargerData"] as? [String: Any]

        // 百分比：优先 IOPS（系统显示口径），没有时用真实容量 / 满充容量推算
        let iopsCurrent = Self.int(iops?[kIOPSCurrentCapacityKey as String])
        let iopsMax = Self.int(iops?[kIOPSMaxCapacityKey as String])
        let rawCurrent = Self.int(bd?["AppleRawCurrentCapacity"])
            ?? Self.int(bd?["RemainingCapacity"])
            ?? Self.int(bd?["CurrentCapacity"])
            ?? Self.int(reg?["AppleRawCurrentCapacity"])
        let rawFull = Self.int(bd?["FullChargeCapacity"])
            ?? Self.int(bd?["AppleRawMaxCapacity"])
            ?? Self.int(reg?["AppleRawMaxCapacity"])
        let design = Self.int(bd?["DesignCapacity"]) ?? Self.int(reg?["DesignCapacity"])
        let cycles = Self.int(reg?["CycleCount"])

        let percent: Int
        if let c = iopsCurrent, let m = iopsMax, m > 0 {
            percent = min(100, max(0, Int((Double(c) / Double(m) * 100).rounded())))
        } else if let c = rawCurrent, let f = rawFull, f > 0 {
            percent = min(100, max(0, Int((Double(c) / Double(f) * 100).rounded())))
        } else if let c = Self.int(reg?["CurrentCapacity"]), (0...100).contains(c) {
            percent = c
        } else {
            return nil
        }

        let regOnAC = Self.bool(reg?["ExternalConnected"])
        let iopsOnAC: Bool? = iops.flatMap { desc -> Bool? in
            guard let state = desc[kIOPSPowerSourceStateKey as String] as? String else { return nil }
            if state == (kIOPSACPowerValue as String) { return true }
            if state == (kIOPSBatteryPowerValue as String) { return false }
            return nil
        }
        let onAC = regOnAC ?? iopsOnAC ?? false

        let chargerCharging = Self.int(cd?["IsCharging"]).map { $0 != 0 }
        let rawCharging = Self.bool(reg?["IsCharging"])
            ?? chargerCharging
            ?? Self.bool(iops?[kIOPSIsChargingKey as String])
            ?? false

        let bdFull = Self.int(bd?["FullyCharged"]).map { $0 != 0 }
        let rawFullFlag = Self.bool(reg?["FullyCharged"])
            ?? bdFull
            ?? Self.bool(iops?[kIOPSIsChargedKey as String])
            ?? false

        let ampCandidates = [Self.int(reg?["Amperage"]), Self.int(reg?["InstantAmperage"])]
        // Amperage 可能是 0 / -1 sentinel，优先取有实际幅度的 InstantAmperage
        let rawAmperage = ampCandidates.compactMap { $0 }.first { abs($0) >= 5 }
            ?? ampCandidates.compactMap { $0 }.first
        let amperage = Self.currentMagnitude(rawAmperage)

        // 系统精确时间：要求 IOPS 状态与本次注册表读数一致，避免切换瞬间显示上一状态的旧时间
        let iopsAgreesCharging = iopsOnAC == true && Self.bool(iops?[kIOPSIsChargingKey as String]) == true
        let iopsAgreesDischarging = iopsOnAC == false
        let preciseFull: Double? = {
            guard rawCharging, !rawFullFlag else { return nil }
            if iopsAgreesCharging,
               let m = Self.int(iops?[kIOPSTimeToFullChargeKey as String]),
               Self.validMinutes(m) { return Double(m) }
            if let m = Self.int(reg?["AvgTimeToFull"]), Self.validMinutes(m) { return Double(m) }
            return nil
        }()
        let preciseEmpty: Double? = {
            guard !onAC else { return nil }
            if iopsAgreesDischarging,
               let m = Self.int(iops?[kIOPSTimeToEmptyKey as String]),
               Self.validMinutes(m) { return Double(m) }
            if let m = Self.int(reg?["AvgTimeToEmpty"]), Self.validMinutes(m) { return Double(m) }
            return nil
        }()

        return compose(percent: percent, onAC: onAC, rawCharging: rawCharging,
                       fullFlag: rawFullFlag, currentCapacity: rawCurrent,
                       fullCapacity: rawFull, designCapacity: design, cycles: cycles,
                       amperage: amperage, preciseFull: preciseFull,
                       preciseEmpty: preciseEmpty, now: now)
    }

    // MARK: - 统一合成与估算（纯逻辑）

    private func compose(percent: Int, onAC: Bool, rawCharging: Bool, fullFlag: Bool,
                         currentCapacity: Int?, fullCapacity: Int?, designCapacity: Int?,
                         cycles: Int?, amperage: Int?, preciseFull: Double?,
                         preciseEmpty: Double?, now: TimeInterval) -> BatteryState {
        let full = onAC && (fullFlag || (!rawCharging && percent >= 100))
        let charging = onAC && rawCharging && !full
        let phase: BatteryPhase = !onAC ? .discharging : (full ? .full : (charging ? .charging : .onAC))

        // 充电瞬间电流可能还没刷新出来：短时间沿用上一次读数（≤ 8s），估算先顶上
        var estimateCurrent: Int?
        if phase == .charging {
            if let a = amperage, a >= Self.estimateCurrentThreshold {
                lastChargeCurrent = (a, now)
                estimateCurrent = a
            } else if let last = lastChargeCurrent, now - last.at <= 8 {
                estimateCurrent = last.ma
            }
        } else {
            lastChargeCurrent = nil
        }

        var timeToFull: BatteryTime?
        if phase == .charging {
            if let p = preciseFull, p > 0, p < 6000 {
                timeToFull = BatteryTime(minutes: p, estimated: false)
            } else if let a = estimateCurrent,
                      let cur = currentCapacity, let maxCap = fullCapacity, maxCap > cur {
                let minutes = Double(maxCap - cur) / Double(a) * 60
                if minutes.isFinite, minutes > 0, minutes < 6000 {
                    timeToFull = BatteryTime(minutes: minutes, estimated: true)
                }
            }
        }

        var timeToEmpty: BatteryTime?
        if phase == .discharging {
            if let p = preciseEmpty, p > 0, p < 6000 {
                timeToEmpty = BatteryTime(minutes: p, estimated: false)
            } else if let a = amperage, a >= Self.estimateCurrentThreshold,
                      let cur = currentCapacity {
                let minutes = Double(cur) / Double(a) * 60
                if minutes.isFinite, minutes > 0, minutes < 6000 {
                    timeToEmpty = BatteryTime(minutes: minutes, estimated: true)
                }
            }
        }

        return BatteryState(percent: percent, charging: charging, onAC: onAC, full: full,
                            currentCapacity: currentCapacity, fullCapacity: fullCapacity,
                            designCapacity: designCapacity, cycles: cycles, amperage: amperage,
                            timeToFull: timeToFull, timeToEmpty: timeToEmpty)
    }

    // MARK: - 测试替身（STATUSX_BATTERY_SIM 指向 JSON 文件，每次采样重读）

    private struct SimBattery: Decodable {
        var percent: Int
        var onAC: Bool
        var charging: Bool
        var full: Bool?
        var currentCapacity: Int?
        var fullCapacity: Int?
        var designCapacity: Int?
        var cycles: Int?
        var amperage: Int?
        var preciseTimeToFull: Double?
        var preciseTimeToEmpty: Double?
    }

    private func sampleSimulation(path: String, now: TimeInterval) -> BatteryState? {
        guard let data = FileManager.default.contents(atPath: path),
              let sim = try? JSONDecoder().decode(SimBattery.self, from: data) else { return nil }
        return compose(percent: sim.percent, onAC: sim.onAC, rawCharging: sim.charging,
                       fullFlag: sim.full ?? false, currentCapacity: sim.currentCapacity,
                       fullCapacity: sim.fullCapacity, designCapacity: sim.designCapacity,
                       cycles: sim.cycles, amperage: sim.amperage.map { abs($0) },
                       preciseFull: sim.preciseTimeToFull, preciseEmpty: sim.preciseTimeToEmpty,
                       now: now)
    }

    // MARK: - IOKit 读取

    private static let estimateCurrentThreshold = 100

    private static func validMinutes(_ m: Int) -> Bool { m > 0 && m < 6000 }

    private static func currentMagnitude(_ raw: Int?) -> Int? {
        guard let raw else { return nil }
        let a = abs(raw)
        // 部分机型空闲时给 1 / -1；与真实电流分开，按 0 处理
        guard a < 30_000 else { return nil }
        return a < 5 ? 0 : a
    }

    private func registryProperties() -> [String: Any]? {
        guard let match = IOServiceMatching("AppleSmartBattery") else { return nil }
        let service = IOServiceGetMatchingService(kIOMainPortDefault, match)
        guard service != 0 else { return nil }
        defer { IOObjectRelease(service) }
        var props: Unmanaged<CFMutableDictionary>?
        guard IORegistryEntryCreateCFProperties(service, &props, kCFAllocatorDefault, 0) == KERN_SUCCESS,
              let d = props?.takeRetainedValue() as? [String: Any] else { return nil }
        return d
    }

    /// 取内置电池的 IOPS 描述（百分比 / 充放电状态 / 系统时间）
    private func powerSourceDescription() -> [String: Any]? {
        guard let blob = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let list = IOPSCopyPowerSourcesList(blob)?.takeRetainedValue() as? [CFTypeRef] else {
            return nil
        }
        for ps in list {
            guard let raw = IOPSGetPowerSourceDescription(blob, ps)?.takeUnretainedValue(),
                  let d = raw as? [String: Any] else { continue }
            if Self.int(d[kIOPSCurrentCapacityKey as String]) != nil,
               let m = Self.int(d[kIOPSMaxCapacityKey as String]), m > 0 {
                return d
            }
        }
        return nil
    }

    private static func int(_ value: Any?) -> Int? {
        if let n = value as? NSNumber { return n.intValue }
        if let i = value as? Int { return i }
        return nil
    }

    private static func bool(_ value: Any?) -> Bool? {
        if let n = value as? NSNumber { return n.boolValue }
        if let b = value as? Bool { return b }
        return nil
    }
}
