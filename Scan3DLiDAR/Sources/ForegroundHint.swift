import Foundation

/// A UI hint only: never changes measured LiDAR data or claims segmentation accuracy.
enum ForegroundHint {
    struct Bounds: Equatable {
        let label: UInt8
        let minX: Int, minY: Int, maxX: Int, maxY: Int
    }
    static func isFresh(sampledAt: TimeInterval, now: TimeInterval) -> Bool {
        sampledAt.isFinite && now.isFinite && now >= sampledAt && now-sampledAt <= 2.5
    }
    /// Require a non-background label at the image center. Do not combine
    /// separate object labels or guess a target when the center is background.
    static func centeredBounds(width: Int, height: Int, labelAt: (Int, Int) -> UInt8) -> Bounds? {
        guard width >= 2, height >= 2, width <= 1024, height <= 1024 else { return nil }
        let label = labelAt(width/2, height/2)
        guard label != 0 else { return nil }
        var minX = width, minY = height, maxX = -1, maxY = -1
        for y in 0..<height {
            for x in 0..<width where labelAt(x,y) == label {
                minX = min(minX,x); minY = min(minY,y); maxX = max(maxX,x); maxY = max(maxY,y)
            }
        }
        guard maxX > minX, maxY > minY else { return nil }
        return Bounds(label:label,minX:minX,minY:minY,maxX:maxX,maxY:maxY)
    }
}
