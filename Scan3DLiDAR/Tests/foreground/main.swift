import Foundation

var count=0
func check(_ value: Bool, _ message: String) {
    guard value else { fatalError("FAIL: \(message)") }
    count += 1
}
let bounds = ForegroundHint.centeredBounds(width:8,height:8) { x,y in
    if (2...5).contains(x) && (2...5).contains(y) { return 7 }
    if x == 0 { return 3 }
    return 0
}
check(bounds == ForegroundHint.Bounds(label:7,minX:2,minY:2,maxX:5,maxY:5), "separate foreground labels not merged")
check(ForegroundHint.centeredBounds(width:8,height:8) { x,_ in x == 0 ? 1:0 } == nil, "background center is not a target")
check(ForegroundHint.centeredBounds(width:8,height:8) { x,y in x==4 && y==4 ? 1:0 } == nil, "single pixel is not a region")
check(ForegroundHint.centeredBounds(width:8,height:8) { _,_ in 0 } == nil, "empty mask")
check(ForegroundHint.centeredBounds(width:8,height:8) { _,_ in 5 }?.maxX == 7, "full-frame label includes last column")
check(ForegroundHint.centeredBounds(width:Int.max,height:8) { _,_ in fatalError("invalid input read") } == nil, "invalid dimensions bounded")
check(ForegroundHint.isFresh(sampledAt:10,now:12.5), "fresh boundary")
check(!ForegroundHint.isFresh(sampledAt:10,now:12.51), "expired result")
check(!ForegroundHint.isFresh(sampledAt:10,now:9), "backwards clock")
check(!ForegroundHint.isFresh(sampledAt:.nan,now:10), "invalid clock")
print("PASS \(count)/\(count) centered foreground hints and freshness")
