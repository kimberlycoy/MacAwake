//
//  Tests for AlertPolicy. Run with ./test.sh.
//

import Foundation

let start = Date(timeIntervalSince1970: 0)
let hotCPU = 85.0      // 185°F
let coolCPU = 60.0     // 140°F
var failures = 0

func check(_ condition: Bool, _ name: String) {
    print("\(condition ? "ok  " : "FAIL") \(name)")
    if !condition {
        failures += 1
    }
}

func reading(cpuC: Double? = coolCPU, batteryTempC: Double? = 30, percent: Int = 80, onAC: Bool = false) -> Reading {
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

let hot = reading(cpuC: hotCPU)
let cool = reading()

let spike = run([cool, hot, cool])
check(spike.allSatisfy { $0 == AlertDecision() }, "a CPU spike neither alerts nor turns wake mode off")

let steady = run(Array(repeating: hot, count: 9))
check(steady[7] == AlertDecision(), "CPU hot for 1:45 does nothing")
check(steady[8].isCritical && steady[8].alerts.map(\.tag) == ["cpu"], "CPU hot for 2:00 alerts and is critical")

let hovering = run((0..<220).map { $0 % 11 == 10 ? cool : hot })   // 55 minutes
check(hovering.flatMap(\.alerts).count == 1, "CPU hovering around the limit alerts once an hour")

let longJob = run(Array(repeating: hot, count: 260))   // 65 minutes
check(longJob.flatMap(\.alerts).count == 2, "CPU hot for over an hour alerts again")

let sensorGap = run(Array(repeating: hot, count: 5) + [reading(cpuC: nil)] + Array(repeating: hot, count: 5))
check(sensorGap.allSatisfy { !$0.isCritical }, "a missing CPU reading restarts the 2 minutes")

var sleptPolicy = AlertPolicy()
_ = sleptPolicy.evaluate(hot, settings: AlertSettings(), now: start)
let afterSleep = sleptPolicy.evaluate(hot, settings: AlertSettings(), now: start.addingTimeInterval(600))
check(!afterSleep.isCritical, "time asleep doesn't count as CPU heat")

let hotBattery = run([reading(batteryTempC: 50)])
check(hotBattery[0].isCritical && hotBattery[0].alerts.map(\.tag) == ["batteryTemp"], "a hot battery is critical at once")

let draining = run([20, 20, 10, 10].map { reading(percent: $0) })
check(draining.map { $0.alerts.map(\.tag) } == [["low"], [], ["critical"], []], "each charge alert fires once")
check(draining.map(\.isCritical) == [false, false, true, true], "only critical charge is critical")
check(!run([reading(percent: 5, onAC: true)])[0].isCritical, "low charge on AC isn't critical")

exit(failures == 0 ? 0 : 1)
