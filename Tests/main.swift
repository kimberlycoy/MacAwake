//
//  Tests for AlertPolicy. Run with ./test.sh.
//

import Foundation

let start = Date(timeIntervalSince1970: 0)
var failures = 0

func check(_ condition: Bool, _ name: String) {
    print("\(condition ? "ok  " : "FAIL") \(name)")
    if !condition {
        failures += 1
    }
}

func reading(cpuC: Double? = 60, batteryTempC: Double? = 30, percent: Int = 80, onAC: Bool = false) -> Reading {
    Reading(cpuC: cpuC, batteryTempC: batteryTempC, ssdC: nil, batteryPercent: percent,
            charging: false, onAC: onAC, minutesRemaining: nil, lidClosed: true)
}

/// Feeds one reading every 15 seconds, as the app does.
func run(_ readings: [Reading]) -> [AlertDecision] {
    var policy = AlertPolicy()
    return readings.enumerated().map { index, reading in
        policy.evaluate(reading, settings: AlertSettings(), now: start.addingTimeInterval(Double(index) * 15))
    }
}

let overSleepLimit = reading(batteryTempC: 56)   // 133°F
let warm = reading(batteryTempC: 51)             // 124°F
let cool = reading()

let render = run(Array(repeating: reading(cpuC: 105), count: 240))
check(render.allSatisfy { $0 == AlertDecision() }, "an hour of 221°F CPU neither alerts nor sleeps")

let steady = run(Array(repeating: overSleepLimit, count: 9))
check(!steady[7].isTooHotToRun, "battery over the sleep limit for 1:45 isn't critical")
check(steady[8].isTooHotToRun && steady[8].criticalReason != nil, "battery over the sleep limit for 2:00 is critical")

let stillHot = run(Array(repeating: overSleepLimit, count: 17))
check(stillHot.filter(\.isTooHotToRun).count == 1, "sleep isn't requested again on every reading")

let warmHour = run(Array(repeating: warm, count: 239))
check(warmHour.allSatisfy { $0.criticalReason == nil }, "a warm battery never turns wake mode off")
check(warmHour[0].alerts.map(\.tag) == ["batteryTemp"], "a warm battery alerts at once")
check(warmHour.flatMap(\.alerts).count == 2, "a battery that stays warm alerts every 30 minutes")

let hovering = run((0..<119).map { $0 % 2 == 0 ? warm : cool })
check(hovering.flatMap(\.alerts).count == 1, "a battery hovering around the limit doesn't repeat alerts")

let sensorGap = run(Array(repeating: overSleepLimit, count: 5) + [reading(batteryTempC: nil)] + Array(repeating: overSleepLimit, count: 5))
check(sensorGap.allSatisfy { $0.criticalReason == nil }, "a missing reading restarts the 2 minutes")

var sleptPolicy = AlertPolicy()
_ = sleptPolicy.evaluate(overSleepLimit, settings: AlertSettings(), now: start)
let afterSleep = sleptPolicy.evaluate(overSleepLimit, settings: AlertSettings(), now: start.addingTimeInterval(600))
check(afterSleep.criticalReason == nil, "time asleep doesn't count as heat")

check(!AlertPolicy.isSafeToResume(warm, settings: AlertSettings()), "wake mode waits for the battery to cool")
check(AlertPolicy.isSafeToResume(cool, settings: AlertSettings()), "wake mode returns once the battery is cool")

let draining = run([20, 20, 5, 5].map { reading(percent: $0) })
check(draining.map { $0.alerts.map(\.tag) } == [["low"], [], ["critical"], []], "each charge alert fires once")
check(draining.map { $0.criticalReason != nil } == [false, false, true, true], "only critical charge is critical")
check(run([reading(percent: 5, onAC: true)])[0].criticalReason == nil, "low charge on AC isn't critical")

var minute = HistoryMinute()
minute.add(reading(cpuC: 60, batteryTempC: 30))
minute.add(reading(cpuC: 100, batteryTempC: nil))
let load = MachineLoad(batteryWatts: -12.34, cycleCount: 244, fullChargeMAh: nil, thermalState: "fair",
                       loadAverage: 3, topProcess: "Render, Inc", topProcessCPU: "99.0")
let line = minute.csvLine(time: "T", wakeMode: true, load: load)
check(line == "T,176.0,212.0,86.0,86.0,,80,0,0,-12.3,1,1,fair,3.00,Render  Inc,99.0,244,\n", "a history line has averages, peaks and blanks")
check(line?.split(separator: ",", omittingEmptySubsequences: false).count
      == HistoryMinute.header.split(separator: ",").count, "history lines match the header")
check(HistoryMinute().csvLine(time: "T", wakeMode: true, load: load) == nil, "no readings means no history line")

let live = MachineLoad.current()
print("live: \(live)")
check(!live.topProcess.isEmpty && live.cycleCount != nil && live.batteryWatts != nil && live.fullChargeMAh != nil, "this Mac reports load and battery details")

exit(failures == 0 ? 0 : 1)
