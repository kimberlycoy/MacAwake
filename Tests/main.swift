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

let overSleepLimit = reading(batteryTempC: 51)   // 124°F
let warm = reading(batteryTempC: 46)             // 115°F
let cool = reading()

let render = run(Array(repeating: reading(cpuC: 105), count: 240))
check(render.allSatisfy { $0 == AlertDecision() }, "an hour of 221°F CPU neither alerts nor sleeps")

let steady = run(Array(repeating: overSleepLimit, count: 9))
check(steady[7].criticalReason == nil, "battery over the sleep limit for 1:45 isn't critical")
check(steady[8].criticalReason != nil, "battery over the sleep limit for 2:00 is critical")

check(steady.allSatisfy { !$0.isTooHotToRun }, "the sleep limit alone doesn't sleep a Mac with its lid open")

let emergency = run(Array(repeating: reading(batteryTempC: 56), count: 17))   // 133°F
check(emergency.map(\.isTooHotToRun).firstIndex(of: true) == 8, "battery over the emergency limit for 2:00 is too hot to run")
check(emergency.filter(\.isTooHotToRun).count == 1, "the emergency isn't raised on every reading")
check(emergency[8].criticalReason != nil, "an emergency always has a reason")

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

let draining = run([20, 20, 10, 10].map { reading(percent: $0) })
check(draining.map { $0.alerts.map(\.tag) } == [["low"], [], ["critical"], []], "each charge alert fires once")
check(draining.map { $0.criticalReason != nil } == [false, false, true, true], "only critical charge is critical")
check(run([reading(percent: 5, onAC: true)])[0].criticalReason == nil, "low charge on AC isn't critical")

exit(failures == 0 ? 0 : 1)
