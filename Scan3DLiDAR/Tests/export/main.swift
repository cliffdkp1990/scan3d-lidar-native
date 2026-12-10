import Foundation
var count = 0
func check(_ ok: Bool, _ message: String) {
    guard ok else { fatalError("TEST FEJLEDE: \(message)") }
    count += 1
}
let cloud = PointCollector(resolution:0.02,maxPoints:3)
let zero = CloudVertex(x:0,y:0,z:0)
cloud.add(zero,target:nil)
check(cloud.count == 1,"første punkt")
cloud.add(CloudVertex(x:0.006,y:0.004,z:0.003),target:nil)
check(cloud.count == 1,"voxel dublet")
cloud.add(CloudVertex(x:0.2,y:0,z:0),target:zero,radius:0.1)
check(cloud.count == 1,"udenfor mål")
cloud.add(CloudVertex(x:1,y:0,z:0),target:nil)
cloud.add(CloudVertex(x:2,y:0,z:0),target:nil)
cloud.add(CloudVertex(x:3,y:0,z:0),target:nil)
check(cloud.count == 3,"maksimumgrænse")
let invalid = CloudVertex(x:Float.nan,y:0,z:0)
check(!invalid.finite,"NaN-forkastelse")
let ply = String(decoding: GeometryExport.ply(points:cloud.snapshot()),as:UTF8.self)
check(ply.contains("element vertex 3"),"PLY-antal")
check(ply.hasPrefix("ply\nformat ascii 1.0\n"),"PLY-format")
check(ply.contains("property float z\nend_header"),"PLY-header")
let obj = String(decoding:GeometryExport.obj(vertices:[zero, CloudVertex(x:1,y:0,z:0),CloudVertex(x:0,y:1,z:0)],triangles:[(0,1,2),(-1,1,2)]),as:UTF8.self)
check(obj.contains("f 1 2 3"),"OBJ 1-baseret")
check(!obj.contains("f 0"),"OBJ udelader ugyldig flade")
// Index remapping must never connect a face to the wrong vertex after filtering.
let vx = CloudVertex(x:1,y:0,z:0)
let vy = CloudVertex(x:0,y:1,z:0)
let collinear = CloudVertex(x:2,y:0,z:0)
let samePosition = CloudVertex(x:0,y:0,z:0)
let infinite = CloudVertex(x:0,y:.infinity,z:0)
let clean = GeometryExport.validatedOBJ(
    vertices:[zero,invalid,vx,vy,collinear,samePosition,infinite],
    triangles:[(0,2,3),(3,2,0),(2,3,0),(0,0,3),(0,2,4),(0,2,5),(1,2,3),(0,2,6),(0,2,7),(-1,2,3),(0,3,2)])
let cleanText = String(decoding:clean.data,as:UTF8.self)
let cleanLines = cleanText.split(separator:"\n")
check(cleanLines.filter { $0.hasPrefix("v ") }.count == 5,"nonfinite vertices excluded")
check(cleanLines.filter { $0.hasPrefix("f ") }.map(String.init) == ["f 1 2 3"],"remapped indices preserve first valid winding")
check(clean.triangleCount == 1 && clean.discardedTriangleCount == 10,"reported face counts match output")
check(!cleanText.lowercased().contains("nan") && !cleanText.lowercased().contains("inf"),"no invalid numeric tokens")
let empty = GeometryExport.validatedOBJ(vertices:[invalid,infinite],triangles:[(0,1,0)])
check(empty.triangleCount == 0 && empty.discardedTriangleCount == 1,"no face when all vertices are invalid")
check(!String(decoding:empty.data,as:UTF8.self).split(separator:"\n").contains { $0.hasPrefix("v ") || $0.hasPrefix("f ") },"empty geometry does not fabricate vertices")
let tiny = GeometryExport.validatedOBJ(vertices:[zero,CloudVertex(x:1e-20,y:0,z:0),CloudVertex(x:0,y:1e-20,z:0)],triangles:[(0,1,2)])
check(tiny.triangleCount == 1,"very small nonzero-area triangle preserved")
let second = GeometryExport.validatedOBJ(vertices:[zero,vx,vy,collinear],triangles:[(0,1,2),(1,3,2)])
check(second.triangleCount == 2,"adjacent distinct faces retained")
// Edge counts use only exported faces, ignoring duplicates and rejected geometry.
check(clean.edgeAudit == .init(boundary:3,nonManifold:0,windingConflict:0),"single exported triangle has three boundary edges")
check(empty.edgeAudit == .init(boundary:0,nonManifold:0,windingConflict:0),"empty geometry has no edges, not a solid")
check(second.edgeAudit == .init(boundary:4,nonManifold:0,windingConflict:0),"opposite winding on shared edge")
let reversed = GeometryExport.validatedOBJ(vertices:[zero,vx,vy,collinear],triangles:[(0,1,2),(1,2,3)])
check(reversed.edgeAudit == .init(boundary:4,nonManifold:0,windingConflict:1),"same direction shared edge flagged")
let vz = CloudVertex(x:0,y:0,z:1)
let tetra = GeometryExport.validatedOBJ(vertices:[zero,vx,vy,vz],triangles:[(0,2,1),(0,1,3),(0,3,2),(1,2,3)])
check(tetra.edgeAudit == .init(boundary:0,nonManifold:0,windingConflict:0),"closed consistently oriented tetrahedron edges")
let crowded = GeometryExport.validatedOBJ(vertices:[zero,vx,vy,vz,CloudVertex(x:0,y:-1,z:0)],triangles:[(0,1,2),(1,0,3),(0,1,4)])
check(crowded.edgeAudit == .init(boundary:6,nonManifold:1,windingConflict:0),"three incident faces non-manifold")
let seam = GeometryExport.validatedOBJ(vertices:[zero,vx,vy,zero,vx,vz],triangles:[(0,1,2),(4,3,5)])
check(seam.edgeAudit == .init(boundary:6,nonManifold:0,windingConflict:0),"coincident distinct indices are not silently welded")
check(String(decoding:crowded.data,as:UTF8.self).contains("# boundary_edges 6, non_manifold_edges 1, winding_conflicts 0"),"diagnostic retained in exported OBJ")
// All six input permutations must retain exactly the first face and winding.
let permutations = [(0,1,2),(0,2,1),(1,0,2),(1,2,0),(2,0,1),(2,1,0)]
for first in permutations {
    let faces = [first] + permutations
    let result = GeometryExport.validatedOBJ(vertices:[zero,vx,vy],triangles:faces)
    check(result.triangleCount == 1 && result.discardedTriangleCount == 6,"all permutations collapse to one face")
    let expectedFace = "f \(first.0+1) \(first.1+1) \(first.2+1)"
    check(String(decoding:result.data,as:UTF8.self).split(separator:"\n").filter { $0.hasPrefix("f ") }.map(String.init) == [expectedFace],"first winding preserved for every ordering")
    check(result.edgeAudit == .init(boundary:3,nonManifold:0,windingConflict:0),"duplicate permutations never enter edge audit")
}
cloud.clear()
check(cloud.count == 0,"nulstil")
let meshProject = UUID(), meshSpace = UUID()
let checkpoint = MeshCheckpoint(projectID: meshProject, coordinateSpaceID: meshSpace,
    vertices: [zero,vx,vy], triangles: [(0,1,2)])
let restoredCheckpoint = try JSONDecoder().decode(MeshCheckpoint.self, from: JSONEncoder().encode(checkpoint))
let restoredFaces = restoredCheckpoint.validatedTriangles(projectID: meshProject, coordinateSpaceID: meshSpace)
check(restoredFaces?.count == 1, "mesh checkpoint roundtrip")
check(restoredCheckpoint.validatedTriangles(projectID: UUID(), coordinateSpaceID: meshSpace) == nil, "wrong project rejected")
check(restoredCheckpoint.validatedTriangles(projectID: meshProject, coordinateSpaceID: UUID()) == nil, "wrong coordinate space rejected")
let badCheckpoint = MeshCheckpoint(projectID: meshProject, coordinateSpaceID: meshSpace,
    vertices: [zero,vx,vy], triangles: [(0,1,3)])
check(badCheckpoint.validatedTriangles(projectID: meshProject, coordinateSpaceID: meshSpace) == nil, "invalid checkpoint index rejected")
if let restoredFaces {
    check(GeometryExport.validatedOBJ(vertices: restoredCheckpoint.vertices, triangles: restoredFaces).data ==
        GeometryExport.validatedOBJ(vertices: [zero,vx,vy], triangles: [(0,1,2)]).data, "offline OBJ is identical")
} else { fatalError("missing restored faces") }
print("PASS \(count)/\(count) point-cloud / PLY / OBJ")
