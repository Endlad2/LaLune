import Foundation

var policy = HttpRecoveryPolicy()
assert(policy.beginProbe() == nil)
policy.resume()
let first = policy.beginProbe()!
assert(policy.beginProbe() == nil)
assert(!policy.finishProbe(first, healthy: false, now: 1))
let second = policy.beginProbe()!
assert(policy.finishProbe(second, healthy: false, now: 2))
let third = policy.beginProbe()!
assert(!policy.finishProbe(third, healthy: false, now: 3))
let fourth = policy.beginProbe()!
assert(!policy.finishProbe(fourth, healthy: false, now: 4))
let fifth = policy.beginProbe()!
assert(policy.finishProbe(fifth, healthy: false, now: 5))
let stale = policy.beginProbe()!
policy.suspend()
assert(policy.beginProbe() == nil)
policy.resume()
let resumed = policy.beginProbe()!
assert(stale != resumed)
assert(!policy.finishProbe(stale, healthy: false, now: 10))
assert(policy.beginProbe() == nil)
assert(!policy.finishProbe(resumed, healthy: true, now: 10))
let failure = policy.beginProbe()!
assert(!policy.finishProbe(failure, healthy: false, now: 11))
let success = policy.beginProbe()!
assert(!policy.finishProbe(success, healthy: true, now: 12))
let isolated = policy.beginProbe()!
assert(!policy.finishProbe(isolated, healthy: false, now: 13))
print("HTTP recovery lifecycle checks passed")
