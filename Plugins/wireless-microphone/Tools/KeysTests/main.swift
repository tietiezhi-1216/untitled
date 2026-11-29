import Foundation

typealias Row = RemoteKeyRules.Row
let a: UInt64 = 0x700000028, b: UInt64 = 0x70000003e, other: UInt64 = 0x700000047
func row(_ src: UInt64, _ dst: UInt64) -> Row { [RemoteKeyRules.src:src,RemoteKeyRules.dst:dst] }
let original = [row(other,1),row(a,4)]
let plan = RemoteKeyRules(boot:"fixture",usages:[a,b],current:original)
let mask = plan.masked(original)
precondition(mask == [row(other,1),row(a,0),row(b,0)])
precondition(plan.restored(mask) == original)
precondition(plan.restored([row(other,3),row(a,0),row(b,7)]) == [row(other,3),row(b,7),row(a,4)])
precondition(plan.restored([row(other,1)]) == [row(other,1)])
print("Verified key isolation, restoration and concurrent external edits.")
