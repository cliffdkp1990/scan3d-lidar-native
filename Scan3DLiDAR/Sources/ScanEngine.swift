import ARKit
import AVFoundation
import Combine
import CoreImage
import Foundation
import ImageIO
import UIKit
import simd
import Vision

enum ScanVideoState { case idle, preparing, recording, finishing }

/// Native Scan3D prototype for LiDAR-capable iPhones. All image processing is on-device.
/// World position is in ARKit session coordinates (meters), not a survey-grade global position.
final class ScanEngine: NSObject, ObservableObject, ARSessionDelegate {
    @Published var distanceText = "–"
    @Published var positionText = "–"
    @Published var trackingText = "Tryk Start"
    @Published var subjectText = "Intet objekt foreslået"
    @Published var orientationText = "–"
    @Published var guidanceText = "Peg mod genstanden, og gå roligt rundt om den."
    @Published var savedCount = 0
    @Published var lidarPointCount = 0
    @Published var exportedCloudURL: URL?
    @Published var exportedMeshURL: URL?
    @Published var exportedTriangleCount = 0
    @Published var exportMessage = "Tag billeder fra flere vinkler for at opbygge en LiDAR-punktsky."
    @Published private(set) var processingExport = false
    private var meshSnapshot: LiDARSceneMesh.Snapshot?
    var canExportOBJ: Bool { running || meshSnapshot != nil }
    @Published var surfaceMode: SurfaceVisualizationMode = .natural
    @Published private(set) var surfacePreview: SurfacePreviewFrame = .empty
    var showWireframe: Bool { surfaceMode == .wireframe }
    private var lastSurfacePreviewTime: TimeInterval = -1
    @Published private(set) var photoCondition: PhotoCondition = .unavailable
    @Published private(set) var depthSupport = "Venter på dybde"
    @Published private(set) var liveResolution = "—"
    @Published private(set) var highResolutionSupported = false
    @Published var preferHighResolution = true
    @Published var analyzeSubject = false
    @Published private(set) var photoSourceDescription = "Kamera ikke startet"
    @Published private(set) var targetScreenPoint: CGPoint?
    @Published private(set) var targetOutsideView = false
    @Published private(set) var trackingNormal = false
    @Published private(set) var depthReliable = false
    @Published private(set) var focusAdjusting = false
    @Published private(set) var cameraPermissionDenied = false
    @Published private(set) var cameraIssue: String?
    // Ignore late permission callbacks after the scanner is paused or removed.
    private var cameraPermissionRequestID: UUID?
    private var viewportSize = CGSize.zero
    private var interfaceOrientation: UIInterfaceOrientation = .portrait
    private var qualityTimestamp: TimeInterval?
    // An actual ARSession delegate callback, not an old cached session frame.
    private var lastPhysicalFrameAt: Date?
    private var lastQualityTime: TimeInterval = -1
    private var qualityBusy = false
    private var qualityGeneration = UUID()
    private var photoLifecycle = PhotoCaptureLifecycle()
    private var pendingHighResolution: UUID?
    private var previousForward: ScanPoint?
    private var previousUp: ScanPoint?
    private var lastProjectionTime: TimeInterval = -1
    private var lastGuidanceFrameTime: TimeInterval = -1
    @Published private(set) var energyStatus = "Klar"
    private let qualityQueue = DispatchQueue(label: "dk.scan3d.image-quality", qos: .userInitiated)
    private let cloud = PointCollector()
    private var depthPointsBySlot: [Int: [CloudVertex]] = [:]
    var hasMeshSupport: Bool { ARWorldTrackingConfiguration.supportsSceneReconstruction(.meshWithClassification) }

    /// A snapshot for the owner's explicit on-device self-test. No camera pixels
    /// or project files are persisted, logged or uploaded by this diagnostic.
    func sensorDiagnostic() -> Scan3DSensorDiagnostic {
        let fixture = isStudioFixture
        let frame = running && !fixture ? session?.currentFrame : nil
        let selection = frame.flatMap { LiDARFrameQuality.selected($0) }
        // Report the source actually approved for geometry. An available but
        // untrusted smoothed map must not mask valid discrete LiDAR data.
        let depth = selection?.depth ?? frame?.smoothedSceneDepth?.depthMap ?? frame?.sceneDepth?.depthMap
        let depthMode: String
        if let selection { depthMode = selection.origin.rawValue }
        else if frame?.smoothedSceneDepth != nil { depthMode = "smoothedSceneDepth (usikker)" }
        else if frame?.sceneDepth != nil { depthMode = "sceneDepth (usikker)" }
        else { depthMode = "ingen" }
        let resolution = depth.map {
            "\(CVPixelBufferGetWidth($0))x\(CVPixelBufferGetHeight($0))"
        } ?? "ingen"
        let recent = frame != nil && lastPhysicalFrameAt.map {
            let seconds = Date().timeIntervalSince($0)
            return seconds >= 0 && seconds <= 3
        } == true
        let stable: Bool
        if let frame, case .normal = frame.camera.trackingState { stable = true }
        else { stable = false }
        let center = selection?.center
        return Scan3DSensorDiagnostic(
            fixture: fixture,
            supportsLiDAR: Self.supportsLiDAR,
            cameraAuthorized: AVCaptureDevice.authorizationStatus(for:.video) == .authorized,
            scanning: running && !fixture,
            recentFrame: recent,
            depthMode: depthMode,
            depthResolution: resolution,
            confidenceMap: selection != nil || frame?.smoothedSceneDepth?.confidenceMap != nil || frame?.sceneDepth?.confidenceMap != nil,
            trackingNormal: stable,
            centerDepthMeters: center.map { Double($0.meters) },
            centerSupportedSamples: center?.supportedSamples ?? 0,
            savedPhotos: savedCount,
            savedPoints: lidarPointCount)
    }

    @Published var lastPhotoURL: URL?
    @Published var detectedRect: CGRect? // normalized Vision coordinates, diagnostic only
    @Published var running = false
    @Published var automaticPhotos = true
    @Published private(set) var savingPhoto = false
    @Published private(set) var activeProject: ScanProject?
    @Published private(set) var projects: [ScanProject] = []
    @Published private(set) var libraryMessage = ""
    @Published private(set) var captureSuspended = false
    @Published var automaticVideo = false
    @Published private(set) var videoState: ScanVideoState = .idle
    @Published private(set) var videoMessage = "Video er valgfri og starter ikke automatisk som standard. Ingen lyd optages."
    private var videoRecorder: VideoRecorder?
    private var pendingVideoStop: String?
    private var pendingAutomaticVideoStart = false
    private var videoBackgroundTask: UIBackgroundTaskIdentifier = .invalid
    var videoBusy: Bool { videoState != .idle }
    let projectStore:ProjectStore = {
        #if DEBUG
        if ProcessInfo.processInfo.environment["SCAN3D_STUDIO_FIXTURE"]=="1" {
            let folder=ProcessInfo.processInfo.environment["SCAN3D_DENSE_CLOUD_FIXTURE"]=="1" ? "Scan3D-Isolated-Dense-UI-Fixtures":"Scan3D-Isolated-UI-Fixtures"
            return ProjectStore(root:FileManager.default.temporaryDirectory.appendingPathComponent(folder,isDirectory:true))
        }
        #endif
        return ProjectStore()
    }()
    private let fileQueue = DispatchQueue(label: "dk.scan3d.project-files", qos: .userInitiated)
    private var automaticCapture = AutomaticCapture()
    private var needsNewCoordinateSpace = false
    @Published var missionTargetLocked = false
    @Published var missionReady = false
    @Published var missionCurrentSlot = "Lås genstanden for at begynde"
    @Published var missionCoverage: [Bool] = Array(repeating: false, count: 36)
    @Published var missionNext = "Først: peg på genstanden, og tryk Lås genstand."
    @Published var missionProgress = "0/36 vinkler"
    @Published var missionNavigation = "Lås genstanden for at få næste bevægelse."
    @Published var retakeSlotIndex: Int? = nil
    @Published var retakeHint = "Tryk en grøn position for at tage billedet om."
    private var targetPoint: ScanPoint?
    private var capturedSlots = Set<Int>()
    private var currentSlotIndex: Int?
    private var previousCamera: ScanPoint?
    private var previousTimestamp: TimeInterval?
    private var stableSince: TimeInterval?

    weak var session: ARSession?
    private let visionQueue = DispatchQueue(label: "dk.scan3d.vision", qos: .userInitiated)
    private var lastVisionTime: TimeInterval = 0
    private var visionBusy = false
    private let ciContext = CIContext()
    private var latestDistance: Float?
    private var latestPosition: SIMD3<Float>?

    static var supportsLiDAR: Bool {
        ARWorldTrackingConfiguration.isSupported &&
        (ARWorldTrackingConfiguration.supportsFrameSemantics(.smoothedSceneDepth) ||
         ARWorldTrackingConfiguration.supportsFrameSemantics(.sceneDepth))
    }

    var isStudioFixture:Bool {
        #if DEBUG
        return ProcessInfo.processInfo.environment["SCAN3D_STUDIO_FIXTURE"]=="1"
        #else
        return false
        #endif
    }
    var cameraAvailable:Bool { Self.supportsLiDAR || isStudioFixture }
    func prepareStudioFixtureIfNeeded() {
        #if DEBUG
        guard isStudioFixture, activeProject == nil else { return }
        do {
            let dense=ProcessInfo.processInfo.environment["SCAN3D_DENSE_CLOUD_FIXTURE"]=="1"
            let project=try StudioFixtures.project(in:projectStore,dense:dense)
            let captures=project.currentCaptures.count
            activeProject=project; projects=[project]
            running=true; trackingNormal=true; depthReliable=true
            missionTargetLocked=true; targetPoint=ScanPoint(x:0,y:0,z:0)
            capturedSlots=Set(0..<captures); savedCount=captures
            missionCoverage=(0..<36).map { $0 < captures };missionProgress="\(captures)/36 vinkler"
            missionNavigation="Gå roligt til næste side og bevar afstanden."
            distanceText="≈ 0,72 m"; depthSupport="Dybde 23/25";lidarPointCount=dense ? 48_000:480
            photoSourceDescription="Simulator — testmotiv";liveResolution="Testdata"
            trackingText="Position følges";targetScreenPoint=CGPoint(x:0.5,y:0.47)
            let scenario=ProcessInfo.processInfo.environment["SCAN3D_QUALITY_SCENARIO"]
            let dark=scenario=="dark"
            photoCondition=dark ? .tooDark : .ready
            missionReady = !dark
            guidanceText=dark ? PhotoCondition.tooDark.guidance : "God vinkel. Hold telefonen roligt."
            if scenario=="denied" || scenario=="interrupted" {
                cameraPermissionDenied=scenario=="denied"
                cameraIssue=cameraPermissionDenied ? "Kameraadgang mangler. Tillad kameraet i iPhones indstillinger, og tryk Start kamera." : "Kameraet er afbrudt. Gemte optagelser er bevaret."
                running=false;missionReady=false;guidanceText=cameraIssue ?? "Kameraet er afbrudt."
            }
        } catch { libraryMessage="Simulatorens testprojekt kunne ikke klargøres: \(error.localizedDescription)" }
        #endif
    }

    func start(using session: ARSession) {
        guard !savingPhoto, !videoBusy, !processingExport else { return }
        self.session=session
        if thermalRequiresPause {
            pauseForThermalProtection()
            return
        }
        let permission=AVCaptureDevice.authorizationStatus(for:.video)
        if permission == .notDetermined {
            // Request only once per active session. Never start ARKit using black
            // frames while the first camera permission dialog is unanswered.
            guard cameraPermissionRequestID == nil else { return }
            let requestID=UUID()
            cameraPermissionRequestID=requestID
            running=false
            trackingText="Afventer kameratilladelse"
            guidanceText="Tillad adgang til kameraet for at begynde rigtig LiDAR-scanning."
            AVCaptureDevice.requestAccess(for:.video) { [weak self,weak session] granted in
                DispatchQueue.main.async { [weak self,weak session] in
                    guard let self,let session,
                          self.cameraPermissionRequestID == requestID,
                          self.session === session else { return }
                    self.cameraPermissionRequestID=nil
                    guard granted else {
                        self.cameraPermissionDenied=true
                        self.cameraIssue="Kameraadgang mangler. Tillad kameraet i iPhones indstillinger, og tryk Start kamera."
                        self.trackingText="Kameraadgang afvist"
                        self.guidanceText=self.cameraIssue ?? "Kameraadgang mangler."
                        self.running=false
                        return
                    }
                    // If the permission prompt was left open while the app
                    // entered the background, wait for a deliberate restart.
                    guard UIApplication.shared.applicationState != .background else { return }
                    self.start(using:session)
                }
            }
            return
        }
        guard permission == .authorized else {
            cameraPermissionDenied=true
            cameraIssue="Kameraadgang mangler. Tillad kameraet i iPhones indstillinger, og tryk Start kamera."
            guidanceText=cameraIssue ?? "Kameraadgang mangler."
            running=false
            return
        }
        cameraPermissionDenied=false;cameraIssue=nil
        guard Self.supportsLiDAR else {
            trackingText = "LiDAR-dybde er ikke understøttet på denne enhed."
            return
        }
        self.session = session
        session.delegate = self
        session.delegateQueue = .main // ARKit callbacks and mission state stay on main thread.
        if needsNewCoordinateSpace {
            resetMission()
            needsNewCoordinateSpace = false
        }
        if !running && previousTimestamp == nil { resetMission() }
        let config = ARWorldTrackingConfiguration()
        config.worldAlignment = .gravity
        config.isAutoFocusEnabled = true
        if let format=ARWorldTrackingConfiguration.recommendedVideoFormatForHighResolutionFrameCapturing {
            config.videoFormat=format
            highResolutionSupported=true
        } else { highResolutionSupported=false }
        photoSourceDescription=highResolutionSupported && preferHighResolution ? "Højopløsningsfoto" : "Kameraframe"
        config.planeDetection = [.horizontal, .vertical]
        // Apple's Depth Cloud sample requests both modes together. Enabling
        // smoothed depth alone does not guarantee sceneDepth is populated,
        // so raw confidence fallback requires requesting BOTH when supported.
        // Otherwise keep the existing supported single-depth behavior.
        let bothDepthModes: ARConfiguration.FrameSemantics = [.sceneDepth, .smoothedSceneDepth]
        if ARWorldTrackingConfiguration.supportsFrameSemantics(bothDepthModes) {
            config.frameSemantics.formUnion(bothDepthModes)
        } else if ARWorldTrackingConfiguration.supportsFrameSemantics(.smoothedSceneDepth) {
            config.frameSemantics.insert(.smoothedSceneDepth)
        } else if ARWorldTrackingConfiguration.supportsFrameSemantics(.sceneDepth) {
            config.frameSemantics.insert(.sceneDepth)
        } else {
            cameraIssue="LiDAR-dybde er ikke understøttet af denne ARKit-konfiguration."
            running=false
            return
        }
        if ARWorldTrackingConfiguration.supportsSceneReconstruction(.meshWithClassification) {
            config.sceneReconstruction = .meshWithClassification
        }
        session.run(config, options: previousTimestamp == nil ? [.resetTracking, .removeExistingAnchors] : [])
        running = true
        trackingText = "Starter ARKit …"
    }

    private var thermalRequiresPause: Bool {
        let state = ProcessInfo.processInfo.thermalState
        return state == .serious || state == .critical
    }

    private func pauseForThermalProtection() {
        stopCamera(videoReason: "thermal")
        cameraIssue = "iOS melder høj varmebelastning. Kamera og LiDAR er sat på pause. Lad telefonen køle af, og start kameraet igen."
        trackingText = "Temperaturpause"
        energyStatus = "Temperaturpause"
        guidanceText = cameraIssue ?? "Temperaturpause"
    }

    func stop() { stopCamera(videoReason: "cameraPaused") }

    private func stopCamera(videoReason: String) {
        cameraPermissionRequestID=nil
        lastPhysicalFrameAt=nil
        invalidateQuality()
        pendingAutomaticVideoStart = false
        stopVideo(reason: videoReason)
        session?.pause()
        surfacePreview = .empty
        lastSurfacePreviewTime = -1
        self.running = false
        self.trackingText = "Sat på pause"
        self.missionReady = false
        stableSince = nil
        // A paused device may move. Preserve stored projects, but never assume the
        // old world coordinates are still valid on resume without relocalization.
        needsNewCoordinateSpace = true
    }

    func suspendCapture(_ suspended: Bool) {
        if suspended { stopVideo(reason: "captureSuspended") }
        captureSuspended = suspended
        missionReady = false
        stableSince = nil
        if !suspended, pendingAutomaticVideoStart {
            pendingAutomaticVideoStart = false
            if automaticVideo { startVideo() }
        }
    }

    func refreshLibrary() {
        fileQueue.async { [weak self] in
            guard let self = self else { return }
            do {
                let library = try self.projectStore.library()
                DispatchQueue.main.async {
                    self.projects = library.projects
                    self.libraryMessage = library.unreadableCount == 0 ? ""
                        : "\(library.unreadableCount) projekt(er) kunne ikke læses. Filerne er bevaret i Filer → Scan3D."
                }
            } catch {
                DispatchQueue.main.async { self.libraryMessage = "Biblioteket kunne ikke læses: \(error.localizedDescription)" }
            }
        }
    }

    func resetMission() {
        guard !savingPhoto, !videoBusy, !processingExport else { return }
        invalidateQuality()
        activeProject = nil
        meshSnapshot = nil
        automaticCapture.reset()
        savedCount = 0
        lastPhotoURL = nil
        targetPoint = nil
        cloud.clear()
        surfacePreview = .empty
        lastSurfacePreviewTime = -1
        depthPointsBySlot.removeAll()
        lidarPointCount = 0
        exportedCloudURL = nil
        exportedMeshURL = nil
        exportedTriangleCount = 0
        exportMessage = "Scan flere vinkler, og eksporter derefter PLY eller OBJ."
        capturedSlots.removeAll()
        retakeSlotIndex = nil
        retakeHint = "Tryk en grøn position for at tage billedet om."
        currentSlotIndex = nil
        previousCamera = nil
        previousTimestamp = nil
        stableSince = nil
        missionTargetLocked = false
        missionReady = false
        missionCoverage = Array(repeating: false, count: 36)
        missionProgress = "0/36 vinkler"
        missionNavigation = "Lås genstanden for at få næste bevægelse."
        missionCurrentSlot = "Lås genstanden for at begynde"
        missionNext = "Peg på genstanden, og tryk Lås genstand."
    }

    /// Approximate 3D target by projecting a center LiDAR depth reading along the camera forward ray.
    /// This is NOT a semantic segmentation, a calibrated object center, or an ARAnchor.
    func lockCenteredTarget() {
        guard !savingPhoto, !videoBusy else {
            guidanceText = "Afslut og gem optagelsen, før du vælger et nyt mål."
            return
        }
        guard running, let frame = session?.currentFrame else {
            guidanceText = "Start ARKit-kameraet først."
            return
        }
        guard case .normal = frame.camera.trackingState else {
            guidanceText = "Vent på stabil sporing, før du låser målet."
            return
        }
        guard let estimate=LiDARFrameQuality.center(frame), estimate.meters >= 0.3, estimate.meters <= 2.2 else {
            guidanceText = "Centrér en tydelig overflade mellem 30 cm og 2,2 m. Vent på sikker dybde."
            return
        }
        let depth=estimate.meters
        let matrix = frame.camera.transform
        let intrinsics=frame.camera.intrinsics
        let width=Float(CVPixelBufferGetWidth(frame.capturedImage)), height=Float(CVPixelBufferGetHeight(frame.capturedImage))
        guard let world=DepthBufferSampler.worldPoint(x:width/2,y:height/2,depth:depth,
            intrinsics:intrinsics,imageSize:SIMD2<Float>(width,height),mapSize:SIMD2<Float>(width,height),transform:matrix) else {
            guidanceText="Venter på gyldige kamerakoordinater. Hold telefonen roligt og prøv igen."
            return
        }
        // Commit the new project before replacing any in-memory target/state.
        do { activeProject = try projectStore.create() }
        catch {
            guidanceText = "Kunne ikke oprette projekt: \(error.localizedDescription)"
            return
        }
        automaticCapture.reset()
        meshSnapshot = nil
        targetPoint = ScanPoint(x:Double(world.x),y:Double(world.y),z:Double(world.z))
        cloud.clear()
        depthPointsBySlot.removeAll()
        lidarPointCount = 0
        exportedCloudURL = nil
        exportedMeshURL = nil
        exportedTriangleCount = 0
        savedCount = 0
        lastPhotoURL = nil
        capturedSlots.removeAll()
        retakeSlotIndex = nil
        retakeHint = "Tryk en grøn position for at tage billedet om."
        missionCoverage = Array(repeating: false, count: 36)
        missionProgress = "0/36 vinkler"
        missionTargetLocked = true
        missionReady = false
        stableSince = nil
        previousCamera = nil
        currentSlotIndex = nil
        guidanceText = "Genstanden er låst cirka. Gå roligt rundt om den."
        missionNext = "Find første vinkel og hold telefonen stille."
        missionNavigation = "Ret kameraet mod genstanden, og gå roligt omkring den."
        refreshLibrary()
        if automaticVideo {
            if captureSuspended { pendingAutomaticVideoStart = true }
            else { startVideo() }
        }
    }

    func startVideo() {
        if thermalRequiresPause {
            pauseForThermalProtection()
            return
        }
        guard !savingPhoto else {
            videoMessage = "Vent til fotoet er gemt, før du starter video."
            return
        }
        guard !videoBusy, running, !captureSuspended, let projectID = activeProject?.id else {
            videoMessage = "Lås først et objekt med kameraet aktivt."
            return
        }
        let orientation: ScanVideoOrientation
        let interface = (UIApplication.shared.connectedScenes.first { $0.activationState == .foregroundActive } as? UIWindowScene)?.interfaceOrientation
        switch interface {
        case .landscapeLeft: orientation = .landscapeLeft
        case .landscapeRight: orientation = .landscapeRight
        case .portraitUpsideDown: orientation = .portraitUpsideDown
        default: orientation = .portrait
        }
        videoState = .preparing
        missionReady = false
        stableSince = nil
        pendingVideoStop = nil
        videoMessage = "Klargør video …"
        fileQueue.async { [weak self] in
            guard let self = self else { return }
            do {
                let (pending, url) = try self.projectStore.beginVideo(projectID: projectID)
                DispatchQueue.main.async {
                    let recorder = VideoRecorder(url: url, orientation: orientation, onFinishing: { [weak self] in
                        DispatchQueue.main.async {
                            self?.videoState = .finishing
                            self?.videoMessage = "Afslutter og kontrollerer video …"
                        }
                    }) { [weak self] result in
                        self?.completeVideo(result, projectID: projectID, videoID: pending.id, url: url)
                    }
                    self.videoRecorder = recorder
                    self.videoState = .recording
                    self.videoMessage = "Optager uden lyd · højst 5 min · retning fastlagt ved start."
                    if let reason = self.pendingVideoStop { self.stopVideo(reason: reason) }
                    else if !self.running || self.captureSuspended { self.stopVideo(reason: "captureSuspended") }
                }
            } catch {
                DispatchQueue.main.async {
                    self.videoState = .idle
                    self.videoMessage = "Video kunne ikke starte: \(error.localizedDescription)"
                    self.endVideoBackgroundTask()
                }
            }
        }
    }

    func stopVideo(reason: String = "user") {
        guard videoBusy else { return }
        if videoBackgroundTask == .invalid {
            videoBackgroundTask = UIApplication.shared.beginBackgroundTask(withName: "Scan3D video finish") { [weak self] in
                self?.videoMessage = "iOS afbrød afslutningen. Kontroller den bevarede video i Mine scanninger."
                self?.endVideoBackgroundTask()
            }
        }
        if videoState == .preparing { pendingVideoStop = pendingVideoStop ?? reason; return }
        videoState = .finishing
        videoMessage = "Afslutter og kontrollerer video …"
        videoRecorder?.finish(reason: reason)
    }

    private func completeVideo(_ result: Result<VideoDetails, Error>, projectID: UUID, videoID: UUID, url: URL) {
        // This callback may run on the encoder queue. Inspection and hashing stay
        // off the main thread, including when iOS is ending a background task.
        Task.detached(priority: .userInitiated) { [self] in
            let message: String
            do {
                let encoded = try result.get()
                let checked = try await VideoFileInspector.inspect(url, expected: encoded)
                let details = VideoDetails(width: checked.width, height: checked.height, duration: checked.duration,
                    frames: encoded.frames, firstARTimestamp: encoded.firstARTimestamp,
                    orientation: encoded.orientation, stopReason: encoded.stopReason)
                _ = try projectStore.finishVideo(projectID: projectID, videoID: videoID, details: details)
                let reason: String
                switch encoded.stopReason {
                case "lowStorage": reason = " Stoppet ved lav lagerplads."
                case "thermal": reason = " Stoppet, fordi telefonen blev varm."
                case "durationLimit": reason = " Grænsen på 5 minutter er nået."
                case "coverageComplete": reason = " Alle 36 fotovinkler er registreret."
                default: reason = ""
                }
                message = "Video gemt i Mine scanninger.\(reason)"
            } catch {
                try? projectStore.noteVideoFailure(projectID: projectID, videoID: videoID, message: error.localizedDescription)
                message = "Video ikke godkendt: \(error.localizedDescription) Se den bevarede optagelse i Mine scanninger."
            }
            await MainActor.run {
                self.videoState = .idle
                self.videoRecorder = nil
                self.pendingVideoStop = nil
                self.videoMessage = message
                self.endVideoBackgroundTask()
                self.refreshLibrary()
            }
        }
    }

    private func endVideoBackgroundTask() {
        if videoBackgroundTask != .invalid {
            UIApplication.shared.endBackgroundTask(videoBackgroundTask)
            videoBackgroundTask = .invalid
        }
    }

    /// A previously covered angle may be replaced once the iPhone is physically back at that slot.
    /// The requested index does NOT override ARKit slot verification or camera stability.
    func requestRetake(_ slot: Int) {
        guard !savingPhoto else { return }
        guard missionTargetLocked, MissionRetake.select(slot: slot, covered: capturedSlots) != nil else {
            retakeHint = "Lås en genstand og vælg en grøn position med et eksisterende foto."
            return
        }
        retakeSlotIndex = slot
        let selected = ScanSlot(ring: slot / 12, sector: slot % 12)
        retakeHint = "Tag om: \(selected.label). Gå tilbage til samme vinkel; foto tages kun ved grønt lys."
        missionNext = "Genfoto: \(selected.label)"
        missionReady = false
    }

    func cancelRetake() {
        retakeSlotIndex = nil
        retakeHint = "Genfotografering annulleret. Tidligere billeder er bevaret."
        missionReady = false
    }

    func session(_ session: ARSession, didFailWithError error: Error) {
        lastPhysicalFrameAt=nil
        invalidateQuality()
        stopVideo(reason: "sessionError")
        running = false
        missionReady = false
        stableSince = nil
        needsNewCoordinateSpace = true
        trackingText = "ARKit-fejl: \(error.localizedDescription)"
        cameraPermissionDenied=AVCaptureDevice.authorizationStatus(for:.video) == .denied
        cameraIssue=cameraPermissionDenied ? "Tillad kameraet i iPhones indstillinger, og start kameraet igen." : "Kameraet kunne ikke fortsætte: \(error.localizedDescription). Gemte optagelser er bevaret."
        guidanceText=cameraIssue ?? trackingText
    }

    func sessionWasInterrupted(_ session: ARSession) {
        lastPhysicalFrameAt=nil
        invalidateQuality()
        stopVideo(reason: "sessionInterrupted")
        // Apple: do not pause inside this callback, or interruption-ended is lost.
        running = false
        missionReady = false
        stableSince = nil
        needsNewCoordinateSpace = true
        trackingText = "Kamera afbrudt. Projektet er bevaret."
        cameraIssue="Kameraet blev afbrudt. Fortsæt og lås genstanden igen, når du er klar."
    }

    func sessionInterruptionEnded(_ session: ARSession) {
        trackingText = "Tryk Fortsæt og lås objektet igen. Tidligere optagelser ligger i Mine scanninger."
    }

    func session(_ session: ARSession, cameraDidChangeTrackingState camera: ARCamera) {
        DispatchQueue.main.async { self.trackingText = self.name(for: camera.trackingState) }
    }

    private func name(for tracking: ARCamera.TrackingState) -> String {
        switch tracking {
        case .normal: return "Position følges"
        case .notAvailable: return "Sporing ikke tilgængelig"
        case .limited(let reason):
            switch reason {
            case .excessiveMotion: return "Bevæg telefonen langsommere."
            case .insufficientFeatures: return "Find en vinkel med mere struktur og jævnt lys."
            case .initializing: return "Kameraet finder positionen …"
            case .relocalizing: return "Finder positionen igen. Vent, eller start med et nyt mål."
            @unknown default: return "Begrænset sporing. Hold kameraet roligt."
            }
        }
    }

    func updateViewport(size: CGSize, orientation: UIInterfaceOrientation) {
        guard size.width > 0, size.height > 0 else { return }
        viewportSize=size
        interfaceOrientation=orientation
    }

    private func invalidateQuality() {
        qualityGeneration=UUID()
        qualityTimestamp=nil
        lastQualityTime = -1
        photoCondition = .unavailable
        previousForward=nil; previousUp=nil
        depthSupport="Venter på dybde"
        targetScreenPoint=nil
        targetOutsideView=false
        distanceText="—"
        focusAdjusting=false
        trackingNormal=false; depthReliable=false
        lastProjectionTime = -1
        lastGuidanceFrameTime = -1
    }

    private func updateImageQuality(_ frame: ARFrame) {
        guard !qualityBusy, !savingPhoto, !captureSuspended, frame.timestamp-lastQualityTime >= 0.25 else { return }
        qualityBusy=true; lastQualityTime=frame.timestamp
        let buffer=frame.capturedImage, timestamp=frame.timestamp, generation=qualityGeneration
        qualityQueue.async { [weak self] in
            let measured=CameraImageQuality.analyze(buffer)
            DispatchQueue.main.async {
                guard let self else { return }
                self.qualityBusy=false
                guard self.qualityGeneration==generation, self.running, !self.captureSuspended else { return }
                self.qualityTimestamp=timestamp
                self.photoCondition=measured?.condition ?? .unavailable
            }
        }
    }

    private func updateTargetProjection(_ frame: ARFrame, forward: ScanPoint, camera: ScanPoint) {
        guard frame.timestamp-lastProjectionTime >= 0.08 else { return }
        lastProjectionTime=frame.timestamp
        guard let target=targetPoint, viewportSize.width > 0, viewportSize.height > 0,
              forward.dot(target-camera) > 0 else { targetScreenPoint=nil; targetOutsideView=false; return }
        let point=frame.camera.projectPoint(SIMD3<Float>(Float(target.x),Float(target.y),Float(target.z)),
            orientation:interfaceOrientation,viewportSize:viewportSize)
        guard point.x.isFinite, point.y.isFinite else { targetScreenPoint=nil; return }
        let normalized=CGPoint(x:point.x/viewportSize.width,y:point.y/viewportSize.height)
        let outside=normalized.x < 0 || normalized.x > 1 || normalized.y < 0 || normalized.y > 1
        if targetScreenPoint != normalized { targetScreenPoint=normalized }
        if targetOutsideView != outside { targetOutsideView=outside }
    }

    /// Live visual guidance only. Original photos, videos and PLY/OBJ remain untouched.
    private func updateSurfacePreview(for frame: ARFrame) {
        let thermal = ProcessInfo.processInfo.thermalState
        guard surfaceMode == .surfaces, missionTargetLocked,
              !captureSuspended, trackingNormal,
              thermal == .nominal,
              let targetPoint, viewportSize.width > 0, viewportSize.height > 0 else {
            if !surfacePreview.isEmpty { surfacePreview = .empty }
            lastSurfacePreviewTime = -1
            return
        }
        // Limit UI updates / mesh projection to approximately 3 Hz on a physical iPhone.
        guard lastSurfacePreviewTime < 0 || frame.timestamp - lastSurfacePreviewTime >= 0.32 else { return }
        lastSurfacePreviewTime = frame.timestamp
        surfacePreview = SurfacePreviewProjector.project(
            frame: frame, viewport: viewportSize, orientation: interfaceOrientation,
            target: SIMD3<Float>(Float(targetPoint.x), Float(targetPoint.y), Float(targetPoint.z)))
    }

    func session(_ session: ARSession, didUpdate frame: ARFrame) {
        guard Self.supportsLiDAR, running, self.session === session else { return }
        if thermalRequiresPause {
            pauseForThermalProtection()
            return
        }
        lastPhysicalFrameAt = Date()
        let thermal = ProcessInfo.processInfo.thermalState
        let status = thermal == .nominal ? "Normal belastning" : "Energisparetilstand"
        if energyStatus != status { energyStatus = status }
        // Video is an exclusive capture mode: no photo, depth sampling for photos,
        // mission evaluation or optional image analysis while the encoder is active.
        if videoBusy {
            if videoState == .recording && !captureSuspended {
                videoRecorder?.append(frame.capturedImage, timestamp: frame.timestamp)
            }
            if missionReady { missionReady = false }
            stableSince = nil
            previousCamera = nil
            previousTimestamp = nil
            if !surfacePreview.isEmpty { surfacePreview = .empty }
            return
        }
        // Limit our own guidance/analysis loop, not ARKit sensor acquisition.
        let interval: TimeInterval = thermal == .nominal ? 1.0/15.0 : 1.0/8.0
        guard lastGuidanceFrameTime < 0 || frame.timestamp-lastGuidanceFrameTime >= interval else { return }
        lastGuidanceFrameTime = frame.timestamp
        let t = frame.camera.transform.columns.3
        let position = SIMD3<Float>(t.x, t.y, t.z)
        let estimate=LiDARFrameQuality.center(frame)
        if depthReliable != (estimate != nil) { depthReliable=estimate != nil }
        let normal:Bool
        if case .normal=frame.camera.trackingState { normal=true } else { normal=false }
        if trackingNormal != normal { trackingNormal=normal }
        updateSurfacePreview(for: frame)
        let adjusting=ARWorldTrackingConfiguration.configurableCaptureDeviceForPrimaryCamera?.isAdjustingFocus ?? false
        if focusAdjusting != adjusting { focusAdjusting=adjusting }
        let depth=estimate?.meters
        let support=estimate.map { "Dybde \($0.supportedSamples)/25" } ?? "Usikker dybde"
        if depthSupport != support { depthSupport=support }
        let resolution="\(CVPixelBufferGetWidth(frame.capturedImage)) × \(CVPixelBufferGetHeight(frame.capturedImage))"
        if liveResolution != resolution { liveResolution=resolution }
        updateImageQuality(frame)
        latestPosition = position
        latestDistance = depth
        let cameraPoint = ScanPoint(x: Double(position.x), y: Double(position.y), z: Double(position.z))
        let forwardColumn = frame.camera.transform.columns.2
        let lookDirection = ScanPoint(x: -Double(forwardColumn.x),
                                      y: -Double(forwardColumn.y),
                                      z: -Double(forwardColumn.z))
        let time = frame.timestamp
        let up=ScanPoint(x:Double(frame.camera.transform.columns.1.x),y:Double(frame.camera.transform.columns.1.y),z:Double(frame.camera.transform.columns.1.z))
        let velocity: Double
        let angular: Double
        if let last = previousCamera, let lastTime = previousTimestamp, time > lastTime {
            velocity = (cameraPoint-last).length / (time-lastTime)
            angular=max(CaptureMotion.angularRate(from:previousForward ?? lookDirection,to:lookDirection,interval:time-lastTime),
                CaptureMotion.angularRate(from:previousUp ?? up,to:up,interval:time-lastTime))
        } else { velocity = Double.infinity; angular = .infinity }
        previousForward=lookDirection; previousUp=up
        previousCamera = cameraPoint
        previousTimestamp = time
        let still = CaptureMotion.held(linear:velocity,angular:angular)
        if !still { stableSince = nil }
        else if stableSince == nil { stableSince = time }
        let heldSteady = stableSince.map { time-$0 > 0.65 } ?? false
        if let target = targetPoint {
            let trackingGood: Bool
            if case .normal = frame.camera.trackingState { trackingGood = true } else { trackingGood = false }
            if let feedback = MissionGeometry.evaluate(camera: cameraPoint,
                 forward: lookDirection, target: target,
                 trackingGood: trackingGood, still: heldSteady) {
                currentSlotIndex = feedback.slot.index
                missionCurrentSlot = feedback.slot.label
                let alreadyCaptured = capturedSlots.contains(feedback.slot.index)
                let thermal=ProcessInfo.processInfo.thermalState
                let resourceOK=thermal != .serious && thermal != .critical
                let imageOK=CaptureMotion.fresh(qualityTime:qualityTimestamp,frameTime:time) && photoCondition.allowsCapture
                let retakeThisSlot = MissionRetake.canCapture(slot: feedback.slot.index,
                    covered: capturedSlots, retake: retakeSlotIndex, cameraReady: feedback.ready && imageOK && estimate != nil && resourceOK && !adjusting)
                if missionReady != retakeThisSlot { missionReady=retakeThisSlot }
                guidanceText = alreadyCaptured && retakeSlotIndex != feedback.slot.index
                    ? "Denne vinkel er allerede dækket. Vælg den grønne position, hvis billedet skal tages om."
                    : feedback.ready && retakeSlotIndex == feedback.slot.index
                        ? "Klar til genfoto: \(feedback.slot.label)."
                        : feedback.instruction
                if feedback.ready && !imageOK { guidanceText=photoCondition.guidance }
                else if feedback.ready && estimate == nil { guidanceText="Dybden er usikker. Undgå blanke kanter, og centrér genstanden." }
                else if feedback.ready && adjusting { guidanceText="Vent et øjeblik — kameraet stiller skarpt." }
                else if !resourceOK { guidanceText="Telefonen er varm. Hold pause, før du tager flere fotos." }
                if !trackingGood { guidanceText=trackingText }
                if let desired = retakeSlotIndex {
                    let retakeSlot = ScanSlot(ring: desired / 12, sector: desired % 12)
                    let route = MissionRoute.navigateTo(from: feedback.slot, target: retakeSlot)
                    missionNext = "Genfoto: \(retakeSlot.label)"
                    missionNavigation = route.message
                } else if let route = MissionRoute.navigate(from: feedback.slot, covered: capturedSlots) {
                    missionNext = "Næste ledige: \(route.target.label)."
                    missionNavigation = route.message
                } else {
                    missionNext = "Alle 36 positioner registreret – tjek billederne før 3D-behandling."
                    missionNavigation = "Missionen er dækket. Kontrollér fotos for sløring og overlap."
                }
            } else {
                missionReady = false
                guidanceText = "Flyt lidt tilbage fra den låste genstand."
            }
        } else {
            missionReady = false
        }
        updateTargetProjection(frame,forward:lookDirection,camera:cameraPoint)
        if automaticCapture.shouldCapture(enabled: automaticPhotos, running: running,
            suspended: captureSuspended, saving: savingPhoto, ready: missionReady,
            slot: currentSlotIndex, covered: capturedSlots, retake: retakeSlotIndex,
            timestamp: time) {
            captureCurrentFrame()
        }
        let positionString = String(format: "X %.2f · Y %.2f · Z %.2f m", position.x, position.y, position.z)
        let distanceString = depth.map { String(format: "≈ %.2f m", $0) } ?? "Ingen gyldig dybde"
        let moveAdvice: String
        if let d = depth, d < 0.28 { moveAdvice = "Gå lidt længere fra motivet." }
        else if let d = depth, d > 1.6 { moveAdvice = "Gå lidt tættere på motivet." }
        else if depth == nil { moveAdvice = "Ret kameraet mod en synlig, ikke-blank overflade." }
        else { moveAdvice = "God afstand. Gå langsomt rundt og bevar overlap." }
        // ARSession delegate already runs on the main queue. Avoid redundant queued UI work.
        if distanceText != distanceString { distanceText = distanceString }
        if positionText != positionString { positionText = positionString }
        if targetPoint == nil && guidanceText != moveAdvice { guidanceText = moveAdvice }
        // Throttle Vision inference to ~1 frame/s to avoid saturating iPhone CPU/GPU.
        let timestamp = frame.timestamp
        if thermal == .nominal && analyzeSubject && !savingPhoto && !captureSuspended && !missionTargetLocked && timestamp - lastVisionTime > 1.0 && !visionBusy {
            lastVisionTime = timestamp
            visionBusy = true
            let image = frame.capturedImage
            let orientation=CameraImageQuality.orientation(interfaceOrientation)
            visionQueue.async { [weak self] in
                self?.analyze(image: image, orientation:orientation)
                DispatchQueue.main.async { self?.visionBusy = false }
            }
        }
    }

    private func analyze(image: CVPixelBuffer, orientation:CGImagePropertyOrientation) {
        let handler = VNImageRequestHandler(cvPixelBuffer: image, orientation: orientation, options: [:])
        let foreground = VNGenerateForegroundInstanceMaskRequest()
        let labels = VNClassifyImageRequest()
        do {
            try handler.perform([foreground, labels])
            let rect = Self.foregroundRect(from: foreground.results?.first)
            // Classification is of the entire image, not guaranteed to be the masked object.
            let possible = labels.results?.first
            let caption: String
            if let possible = possible, possible.confidence >= 0.35 {
                caption = "Muligt motiv: \(possible.identifier) (\(Int(possible.confidence*100)) %)"
            } else {
                caption = rect == nil ? "Intet tydeligt forgrundsobjekt" : "Forgrundsobjekt fundet – ukendt type"
            }
            let orientation: String
            if let r = rect, r.height > r.width*1.3 { orientation = "Lodret (forslag)" }
            else if let r = rect, r.width > r.height*1.3 { orientation = "Vandret (forslag)" }
            else { orientation = "Valgfri" }
            DispatchQueue.main.async {
                self.detectedRect = rect
                self.subjectText = caption
                self.orientationText = orientation
            }
        } catch {
            DispatchQueue.main.async {
                self.subjectText = "Vision kunne ikke analysere billedet. Ret kameraet manuelt."
                self.detectedRect = nil
            }
        }
    }

    /// The low-res instance mask is used to find a rough subject region for a UI hint.
    /// No exact image-aligned overlay is claimed before testing orientation transforms on-device.
    private static func foregroundRect(from observation: VNInstanceMaskObservation?) -> CGRect? {
        guard let obs = observation, !obs.allInstances.isEmpty else { return nil }
        let mask = obs.instanceMask
        guard CVPixelBufferGetPixelFormatType(mask) == kCVPixelFormatType_OneComponent8 else { return nil }
        CVPixelBufferLockBaseAddress(mask, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(mask, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(mask) else { return nil }
        let w = CVPixelBufferGetWidth(mask), h = CVPixelBufferGetHeight(mask)
        let bytesPerRow = CVPixelBufferGetBytesPerRow(mask)
        let pixels = base.assumingMemoryBound(to: UInt8.self)
        var minX = w, minY = h, maxX = -1, maxY = -1
        for y in Swift.stride(from: 0, to: h, by: 2) {
            for x in Swift.stride(from: 0, to: w, by: 2) where pixels[y*bytesPerRow+x] != 0 {
                minX = min(minX,x); maxX = max(maxX,x)
                minY = min(minY,y); maxY = max(maxY,y)
            }
        }
        guard maxX > minX && maxY > minY else { return nil }
        return CGRect(x: CGFloat(minX)/CGFloat(w), y: CGFloat(minY)/CGFloat(h),
                      width: CGFloat(maxX-minX)/CGFloat(w), height: CGFloat(maxY-minY)/CGFloat(h))
    }

    /// One asynchronous request, one exact ARFrame, one project/slot token.
    func captureCurrentFrame() {
        if thermalRequiresPause {
            pauseForThermalProtection()
            return
        }
        guard !videoBusy, !savingPhoto, !captureSuspended, running, missionReady, let project=activeProject,
              let slot=currentSlotIndex, let frame=session?.currentFrame,
              let token=photoLifecycle.begin(projectID:project.id,slot:slot,generation:qualityGeneration) else { return }
        savingPhoto=true
        missionReady=false
        if preferHighResolution && highResolutionSupported, let cameraSession=session {
            pendingHighResolution=token.id
            cameraSession.captureHighResolutionFrame { [weak self] captured,error in
                DispatchQueue.main.async {
                    guard let self, self.photoLifecycle.active==token else { return }
                    self.pendingHighResolution=nil
                    guard error == nil, let captured else {
                        self.photoFailed(token,message:"Højopløsningsfoto kunne ikke tages. Prøv igen eller slå højopløsning fra.",stopAutomatic:true)
                        return
                    }
                    self.processPhoto(captured,project:project,token:token,source:"arkitHighResolution")
                }
            }
            DispatchQueue.main.asyncAfter(deadline:.now()+8) { [weak self] in
                guard let self, self.pendingHighResolution==token.id else { return }
                self.photoFailed(token,message:"Kameraet svarede ikke i tide. Prøv igen; ingen fotoposition blev overskrevet.",stopAutomatic:true)
            }
        } else { processPhoto(frame,project:project,token:token,source:"arkitStreamFrame") }
    }

    private func photoFailed(_ token:PhotoRequestToken,message:String,stopAutomatic:Bool) {
        guard photoLifecycle.finish(token) else { return }
        pendingHighResolution=nil
        savingPhoto=false
        missionReady=false
        if stopAutomatic { automaticPhotos=false }
        guidanceText=message
    }

    private func processPhoto(_ frame:ARFrame,project:ScanProject,token:PhotoRequestToken,source:String) {
        let thermal=ProcessInfo.processInfo.thermalState
        guard thermal != .serious && thermal != .critical,
              ARWorldTrackingConfiguration.configurableCaptureDeviceForPrimaryCamera?.isAdjustingFocus != true else {
            photoFailed(token,message:"Kameraet fokuserer, eller telefonen er varm. Vent et øjeblik og prøv igen.",stopAutomatic:false)
            return
        }
        guard photoLifecycle.active==token, token.generation==qualityGeneration,
              activeProject?.id==token.projectID, running, !captureSuspended,
              let target=targetPoint else {
            photoFailed(token,message:"Optagelsen blev afbrudt. Gemte fotos er bevaret.",stopAutomatic:false)
            return
        }
        let tNow=frame.camera.transform.columns.3, fNow=frame.camera.transform.columns.2
        let cameraNow=ScanPoint(x:Double(tNow.x),y:Double(tNow.y),z:Double(tNow.z))
        let forwardNow=ScanPoint(x:-Double(fNow.x),y:-Double(fNow.y),z:-Double(fNow.z))
        let trackingGood:Bool
        if case .normal=frame.camera.trackingState { trackingGood=true } else { trackingGood=false }
        // High-res frames arrive out-of-band; their timestamp may precede the most recent delegate callback.
        let fresh=previousTimestamp.map { $0.isFinite && frame.timestamp.isFinite && abs(frame.timestamp-$0)<0.45 } ?? false
        let held=stableSince.map { frame.timestamp-$0 > 0.65 } ?? false
        guard fresh, let confirmed=CaptureValidation.approve(camera:cameraNow,forward:forwardNow,target:target,
            trackingGood:trackingGood,heldSteady:held,expectedSlot:token.slot,covered:capturedSlots,retake:retakeSlotIndex),
            let selectedDepth=LiDARFrameQuality.selected(frame) else {
            photoFailed(token,message:"Kamera, vinkel eller dybde ændrede sig. Hold stille og prøv igen.",stopAutomatic:false)
            return
        }
        let center=selectedDepth.center
        let slotKey=confirmed.slot.index
        let replacement=retakeSlotIndex==slotKey && capturedSlots.contains(slotKey)
        let intrinsics=frame.camera.intrinsics
        let metadata:[String:Any]=[
            "project_id":project.id.uuidString,"coordinate_space_id":project.coordinateSpaceID.uuidString,
            "replaces_previous_capture":replacement,"timestamp":Date().timeIntervalSince1970,
            "arkit_frame_timestamp":frame.timestamp,"photo_source":source,
            "arkit_session_position_m":[tNow.x,tNow.y,tNow.z],"center_depth_m":center.meters,
            "depth_supported_samples":center.supportedSamples,"depth_patch_spread_m":center.spread,
            "lidar_depth_source":selectedDepth.origin.rawValue,
            "depth_confidence_policy":"medium/high confidence; central coherent patch; no generated depth",
            "mission_slot_index":slotKey,"mission_ring":slotKey/12,"mission_sector":slotKey%12,
            "locked_target_arkit_world_m":[target.x,target.y,target.z],
            "camera_intrinsics_columns":[[intrinsics[0,0],intrinsics[0,1],intrinsics[0,2]],[intrinsics[1,0],intrinsics[1,1],intrinsics[1,2]],[intrinsics[2,0],intrinsics[2,1],intrinsics[2,2]]],
            "raw_camera_width":CVPixelBufferGetWidth(frame.capturedImage),"raw_camera_height":CVPixelBufferGetHeight(frame.capturedImage),
            "exposure_seconds":frame.camera.exposureDuration,
            "warning":"Approximate ARKit geometry. Density is not measurement accuracy; no object segmentation."
        ]
        let roi=CloudVertex(x:Float(target.x),y:Float(target.y),z:Float(target.z))
        let depthSnapshot=depthPointsBySlot
        let resolution=cloud.resolution
        let orientation=CameraImageQuality.orientation(interfaceOrientation)
        fileQueue.async { [weak self] in
            guard let self else { return }
            let perSlotCloud=PointCollector(resolution:resolution,maxPoints:12_000)
            let newPoints=LiDARDepthSampler.sample(frame:frame,into:perSlotCloud,target:roi)
            guard newPoints > 0 else {
                DispatchQueue.main.async {
                    self.photoFailed(token,message:"Ingen støttede LiDAR-punkter i området. Centrér genstanden og prøv igen.",stopAutomatic:false)
                }
                return
            }
            let samples=perSlotCloud.snapshot()
            var pendingDepth=depthSnapshot
            pendingDepth[slotKey]=samples
            let pendingCloud=PointCollector(resolution:resolution)
            for position in pendingDepth.keys.sorted() {
                for point in pendingDepth[position] ?? [] { pendingCloud.add(point,target:roi) }
            }
            let points=pendingCloud.snapshot()
            let measured=CameraImageQuality.analyze(frame.capturedImage)
            guard let measured, measured.condition.allowsCapture else {
                DispatchQueue.main.async {
                    guard self.photoLifecycle.active==token else { return }
                    self.photoCondition=measured?.condition ?? .unavailable
                    self.photoFailed(token,message:measured?.condition.guidance ?? "Billedet kunne ikke kontrolleres.",stopAutomatic:false)
                }
                return
            }
            do {
                let encoded=try autoreleasepool { try CameraImageQuality.jpeg(frame.capturedImage,orientation:orientation,context:self.ciContext) }
                var info=metadata
                info["jpeg_width"]=encoded.width; info["jpeg_height"]=encoded.height
                info["jpeg_quality"]=0.95; info["jpeg_pixels_oriented"]=true
                info["source_orientation_exif"]=orientation.rawValue
                info["luma_mean"]=measured.mean; info["luma_edge_energy"]=measured.edgeEnergy
                info["photo_quality_condition"]=measured.condition.rawValue
                info["quality_warning"]="Central luma/detail heuristic, not calibrated focus or reconstruction-quality verification."
                info["point_voxel_spacing_m"]=self.cloud.resolution
                info["lidar_filter_version"]="confidence-buffer-neighbour-voxel-2"
                let saved=try self.projectStore.saveCapture(projectID:project.id,slot:slotKey,jpeg:encoded.data,
                    metadata:JSONSerialization.data(withJSONObject:info,options:[.prettyPrinted]),
                    thumbnail:Self.thumbnail(encoded.data),pointCloud:GeometryExport.ply(points:points))
                guard let capture=saved.currentCaptures.first(where:{$0.slot==slotKey}) else { throw ProjectStoreError.invalidManifest }
                let url=try self.projectStore.verifiedURL(capture.photo,projectID:project.id)
                let cloudURL=try self.projectStore.verifiedURL(capture.pointCloud,projectID:project.id)
                DispatchQueue.main.async {
                    guard self.photoLifecycle.finish(token) else { self.refreshLibrary();return }
                    self.pendingHighResolution=nil
                    self.didSaveCapture(project:saved,slot:slotKey,replacement:replacement,
                        samples:samples,points:points,newPoints:newPoints,photoURL:url,cloudURL:cloudURL)
                }
            } catch {
                DispatchQueue.main.async {
                    self.photoFailed(token,message:"Foto blev ikke registreret: \(error.localizedDescription). Automatisk foto er sat på pause.",stopAutomatic:true)
                }
            }
        }
    }

    private static func thumbnail(_ jpeg: Data) -> Data? {
        guard let source = CGImageSourceCreateWithData(jpeg as CFData, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: 480
              ] as CFDictionary) else { return nil }
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, "public.jpeg" as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image, nil)
        return CGImageDestinationFinalize(destination) ? data as Data : nil
    }

    private func didSaveCapture(project: ScanProject, slot: Int, replacement: Bool,
                                samples: [CloudVertex], points: [CloudVertex], newPoints: Int,
                                photoURL: URL, cloudURL: URL) {
            savingPhoto = false
            guard activeProject?.id == project.id else { refreshLibrary(); return }
            activeProject = project
            let slotKey = slot
            capturedSlots.insert(slotKey)
            retakeSlotIndex = nil
            retakeHint = replacement ? "Genfoto gemt. Originalen er bevaret i projektet." : "Vælg en dækket position for at tage billedet om."
            missionCoverage[slotKey] = true
            missionProgress = "\(capturedSlots.count)/36 vinkler"
            missionReady = false
            stableSince = nil
            if let route = MissionRoute.navigate(
                from: ScanSlot(ring:slotKey/12, sector:slotKey%12), covered:capturedSlots) {
                missionNext = "Næste: \(route.target.label)."
                missionNavigation = route.message
            } else {
                missionNext = "36/36 dækket. Gennemgå fotos, før du fortsætter."
                missionNavigation = "Alle 36 positioner dækket. Kontrollér skarphed og overlap."
                stopVideo(reason: "coverageComplete")
            }
            if !replacement { savedCount += 1 }
            // Collect only depth points corresponding to a successfully saved photo.
            // Replacing a slot also replaces its depth samples; old poor readings are not retained.
            depthPointsBySlot[slotKey] = samples
            cloud.clear()
            for point in points { cloud.add(point, target: nil) }
            lidarPointCount = cloud.count
            exportedCloudURL = cloudURL
            // A previous manual mesh export describes an older capture state.
            exportedMeshURL = nil
            exportedTriangleCount = 0
            exportMessage = "LiDAR: \(newPoints) 3D-punkter fra dette foto. Gem som PLY eller OBJ."
            lastPhotoURL = photoURL
            refreshLibrary()
    }
    /// Preserve existing export files even if a new ARKit session starts.
    /// The point cloud is session-relative, approximate and excludes textures.
    func exportPLY() {
        guard !savingPhoto, !videoBusy, !processingExport else {
            exportMessage = "Afslut den aktive optagelse eller eksport først."
            return
        }
        guard let project = activeProject, cloud.count > 0 else {
            exportMessage = "Ingen LiDAR-punkter endnu. Lås et mål, og tag fotos med stabil sporing."
            return
        }
        // Explicit phase boundary: stop the camera before serialization and file IO.
        stop()
        guard !thermalRequiresPause else {
            exportMessage = "Telefonen er varm. Kameraet er stoppet. Gemte optagelser er bevaret; prøv eksport igen efter afkøling."
            return
        }
        let points = cloud.snapshot()
        let projectID = project.id
        processingExport = true
        exportMessage = "Kamera og LiDAR er stoppet. Bearbejder gemte punkter …"
        fileQueue.async { [weak self] in
            guard let self else { return }
            let thermal = ProcessInfo.processInfo.thermalState
            guard thermal != .serious && thermal != .critical else {
                DispatchQueue.main.async {
                    self.processingExport = false
                    self.exportMessage = "Eksport sat på pause ved varme. Gemte optagelser er bevaret."
                }
                return
            }
            do {
                let data = GeometryExport.ply(points: points)
                let thermalBeforeSave = ProcessInfo.processInfo.thermalState
                guard thermalBeforeSave != .serious && thermalBeforeSave != .critical else {
                    DispatchQueue.main.async {
                        self.processingExport = false
                        self.exportMessage = "Eksport sat på pause ved varme. Gemte optagelser er bevaret."
                    }
                    return
                }
                let url = try self.projectStore.saveExport(projectID: projectID, data: data, ext: "ply")
                DispatchQueue.main.async {
                    self.processingExport = false
                    self.exportedCloudURL = url
                    self.exportMessage = "PLY eksporteret uden aktivt kamera: \(points.count) målte LiDAR-punkter."
                    self.refreshLibrary()
                }
            } catch {
                DispatchQueue.main.async {
                    self.processingExport = false
                    self.exportMessage = "PLY kunne ikke gemmes: \(error.localizedDescription)"
                }
            }
        }
    }

    /// ARKit mesh can include nearby surfaces, even when clipped around a selected target.
    /// Export can contain holes and is not automatically 3D-printable.
    func exportOBJ() {
        guard !processingExport, !videoBusy, !savingPhoto, let project = activeProject, let p = targetPoint else {
            exportMessage = "Lås først et mål med LiDAR, og afslut igangværende optagelse."
            return
        }
        if thermalRequiresPause {
            pauseForThermalProtection()
            exportMessage = "Vent til telefonen er kølet af. Gemte optagelser er bevaret."
            return
        }
        if meshSnapshot == nil {
            guard running, hasMeshSupport, let frame = session?.currentFrame else {
                exportMessage = "Ingen gemt mesh i denne session. Brug PLY eller scan igen."
                return
            }
            let roi = CloudVertex(x:Float(p.x),y:Float(p.y),z:Float(p.z))
            guard let snapshot = LiDARSceneMesh.snapshot(frame:frame,target:roi) else {
                pauseForThermalProtection()
                exportMessage = "Mesh-kopiering afbrudt ved varme. Gemte fotos og punkter er bevaret."
                return
            }
            guard !snapshot.triangles.isEmpty else {
                exportMessage = "Mesh er endnu ikke opbygget i det låste område. Scan flere sider og prøv igen."
                return
            }
            meshSnapshot = snapshot
        }
        guard let snapshot = meshSnapshot else { return }
        stop()
        let checkpoint = MeshCheckpoint(projectID: project.id, coordinateSpaceID: project.coordinateSpaceID,
            vertices: snapshot.vertices, triangles: snapshot.triangles)
        processOBJ(projectID: project.id, newCheckpoint: checkpoint)
    }

    /// Reopened projects may be processed without relocalizing or starting ARKit.
    func exportStoredOBJ(projectID: UUID) {
        guard !savingPhoto, !videoBusy, !processingExport else { return }
        stop()
        processOBJ(projectID: projectID, newCheckpoint: nil)
    }

    private func processOBJ(projectID: UUID, newCheckpoint: MeshCheckpoint?) {
        processingExport = true
        exportMessage = "Kamera og LiDAR er stoppet. Klargør gemt 3D-mesh …"
        fileQueue.async { [weak self] in
            guard let self else { return }
            func finish(_ message: String) {
                DispatchQueue.main.async {
                    self.processingExport = false
                    self.exportMessage = message
                    self.refreshLibrary()
                }
            }
            func coolEnough() -> Bool {
                let state = ProcessInfo.processInfo.thermalState
                return state != .serious && state != .critical
            }
            do {
                let project = try self.projectStore.load(projectID)
                let checkpoint: MeshCheckpoint
                if let newCheckpoint {
                    checkpoint = newCheckpoint
                    guard checkpoint.validatedTriangles(projectID: projectID, coordinateSpaceID: project.coordinateSpaceID) != nil else {
                        finish("Mesh-data er ugyldige. Gemte optagelser er bevaret.")
                        return
                    }
                    // Commit the captured geometry before any heavy OBJ processing.
                    try self.projectStore.saveMeshCheckpoint(projectID: projectID, data: JSONEncoder().encode(checkpoint))
                } else {
                    guard coolEnough() else { finish("Telefonen er varm. Prøv igen efter afkøling."); return }
                    checkpoint = try JSONDecoder().decode(MeshCheckpoint.self, from: self.projectStore.loadMeshCheckpoint(projectID: projectID))
                }
                guard coolEnough() else { finish("Mesh er gemt. Fortsæt fra Mine scanninger efter afkøling."); return }
                guard let triangles = checkpoint.validatedTriangles(projectID: projectID, coordinateSpaceID: project.coordinateSpaceID) else {
                    finish("Mesh-data eller koordinatsystem er ugyldigt. Originalerne er bevaret.")
                    return
                }
                let result = GeometryExport.validatedOBJ(vertices: checkpoint.vertices, triangles: triangles)
                guard result.triangleCount > 0 else { finish("Ingen gyldige trekanter. Originalerne er bevaret."); return }
                guard coolEnough() else { finish("OBJ sat på pause ved varme. Mesh er gemt til senere bearbejdning."); return }
                let url = try self.projectStore.saveExport(projectID:projectID,data:result.data,ext:"obj")
                DispatchQueue.main.async {
                    self.processingExport = false
                    if self.activeProject?.id == projectID {
                        self.exportedTriangleCount = result.triangleCount
                        self.exportedMeshURL = url
                    }
                    self.exportMessage = "OBJ gemt uden aktivt kamera: \(result.triangleCount) ARKit-trekanter. Mesh kan have huller."
                    self.refreshLibrary()
                }
            } catch {
                finish("OBJ eller mesh-checkpoint kunne ikke gemmes/læses: \(error.localizedDescription)")
            }
        }
    }

}
