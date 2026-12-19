@preconcurrency import AVFoundation
import CoreImage
import SwiftUI
import UIKit

@MainActor
final class IPhoneCameraSource: NSObject, ObservableObject {
  private let pipeline = CameraPipeline()
  var session: AVCaptureSession { pipeline.session }
  @Published private(set) var permissionDenied = false
  @Published private(set) var cameraUnavailable = false
  @Published private(set) var isReady = false
  private var continuation: CheckedContinuation<CapturedFruitImage, Error>?

  func start() async {
    let granted: Bool
    switch AVCaptureDevice.authorizationStatus(for: .video) {
    case .authorized: granted = true
    case .notDetermined: granted = await AVCaptureDevice.requestAccess(for: .video)
    default: granted = false
    }
    guard granted else {
      permissionDenied = true
      return
    }
    permissionDenied = false
    configure()
  }

  func stop() {
    if let continuation {
      self.continuation = nil
      continuation.resume(throwing: CaptureError.notReady)
    }
    let pipeline = pipeline
    pipeline.queue.async {
      if pipeline.session.isRunning { pipeline.session.stopRunning() }
    }
  }

  func capture() async throws -> CapturedFruitImage {
    guard isReady else { throw CaptureError.notReady }
    guard continuation == nil else { throw CaptureError.captureInProgress }
    return try await withCheckedThrowingContinuation { continuation in
      self.continuation = continuation
      let settings = AVCapturePhotoSettings(format: [AVVideoCodecKey: AVVideoCodecType.jpeg])
      settings.photoQualityPrioritization = .quality
      pipeline.output.capturePhoto(with: settings, delegate: self)
    }
  }

  /// Grabs the latest live viewfinder frame as a compact JPEG without shutter sound or preview hitch.
  func latestLiveFrameJPEG(maxDimension: CGFloat = 640, quality: CGFloat = 0.62) async -> Data? {
    guard isReady else { return nil }
    let pipeline = pipeline
    return await Task.detached(priority: .utility) {
      pipeline.renderLatestFrameJPEG(maxDimension: maxDimension, quality: quality)
    }.value
  }

  private func configure() {
    let pipeline = pipeline
    pipeline.queue.async { [weak self] in
      guard let self else { return }
      // Idempotent guard on the serial camera queue: concurrent start() calls from .task and
      // scenePhase must never re-add inputs/outputs or flip cameraUnavailable on a live session.
      if pipeline.isConfigured || !pipeline.session.inputs.isEmpty {
        pipeline.isConfigured = true
        if !pipeline.session.isRunning { pipeline.session.startRunning() }
        Task { @MainActor in
          self.cameraUnavailable = false
          self.isReady = true
        }
        return
      }

      pipeline.session.beginConfiguration()
      pipeline.session.sessionPreset = .photo
      let device = Self.discoverBackCamera()
      guard
        let device,
        let input = try? AVCaptureDeviceInput(device: device),
        pipeline.session.canAddInput(input),
        pipeline.session.canAddOutput(pipeline.output)
      else {
        pipeline.session.commitConfiguration()
        let hasExistingInput = !pipeline.session.inputs.isEmpty
        Task { @MainActor in
          if !hasExistingInput { self.cameraUnavailable = true }
        }
        return
      }

      pipeline.session.addInput(input)
      pipeline.session.addOutput(pipeline.output)
      pipeline.output.maxPhotoQualityPrioritization = .quality

      pipeline.videoOutput.alwaysDiscardsLateVideoFrames = true
      pipeline.videoOutput.videoSettings = [
        kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA
      ]
      pipeline.videoOutput.setSampleBufferDelegate(self, queue: pipeline.videoQueue)
      if pipeline.session.canAddOutput(pipeline.videoOutput) {
        pipeline.session.addOutput(pipeline.videoOutput)
        if let connection = pipeline.videoOutput.connection(with: .video),
           connection.isVideoRotationAngleSupported(90) {
          connection.videoRotationAngle = 90
        }
      }

      pipeline.isConfigured = true
      pipeline.session.commitConfiguration()
      pipeline.session.startRunning()
      Task { @MainActor in
        self.cameraUnavailable = false
        self.isReady = true
      }
    }
  }

  nonisolated private static func discoverBackCamera() -> AVCaptureDevice? {
    AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back)
      ?? AVCaptureDevice.default(.builtInTripleCamera, for: .video, position: .back)
      ?? AVCaptureDevice.default(.builtInDualWideCamera, for: .video, position: .back)
      ?? AVCaptureDevice.default(for: .video)
  }

  /// Pure state-machine helper verified by unit tests: a configured session must never report unavailable.
  nonisolated static func shouldMarkUnavailable(alreadyConfigured: Bool, existingInputCount: Int) -> Bool {
    !alreadyConfigured && existingInputCount == 0
  }
}

private final class CameraPipeline: @unchecked Sendable {
  let session = AVCaptureSession()
  let output = AVCapturePhotoOutput()

  init() {
    // Keep the camera from reconfiguring (and possibly silencing) the app audio session
    // that spoken verdicts use.
    session.automaticallyConfiguresApplicationAudioSession = false
  }
  let videoOutput = AVCaptureVideoDataOutput()
  let queue = DispatchQueue(label: "com.cora.freshvision.camera")
  let videoQueue = DispatchQueue(label: "com.cora.freshvision.camera.video", qos: .userInitiated)
  var isConfigured = false

  private let ciContext = CIContext(options: [.useSoftwareRenderer: false])
  private let frameLock = NSLock()
  private var latestBuffer: CVPixelBuffer?

  func storeFrame(_ buffer: CVPixelBuffer) {
    frameLock.lock()
    latestBuffer = buffer
    frameLock.unlock()
  }

  func renderLatestFrameJPEG(maxDimension: CGFloat, quality: CGFloat) -> Data? {
    frameLock.lock()
    let buffer = latestBuffer
    frameLock.unlock()
    guard let buffer else { return nil }
    let ciImage = CIImage(cvPixelBuffer: buffer)
    let extent = ciImage.extent
    guard extent.width > 0, extent.height > 0 else { return nil }
    let scale = min(1, maxDimension / max(extent.width, extent.height))
    let scaled = scale < 1
      ? ciImage.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
      : ciImage
    guard let cgImage = ciContext.createCGImage(scaled, from: scaled.extent) else { return nil }
    return UIImage(cgImage: cgImage).jpegData(compressionQuality: quality)
  }
}

extension IPhoneCameraSource: AVCaptureVideoDataOutputSampleBufferDelegate {
  nonisolated func captureOutput(
    _ output: AVCaptureOutput,
    didOutput sampleBuffer: CMSampleBuffer,
    from connection: AVCaptureConnection
  ) {
    guard let buffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
    pipeline.storeFrame(buffer)
  }
}

extension IPhoneCameraSource: AVCapturePhotoCaptureDelegate {
  nonisolated func photoOutput(
    _ output: AVCapturePhotoOutput, didFinishProcessingPhoto photo: AVCapturePhoto, error: Error?
  ) {
    Task { @MainActor in
      guard let continuation = self.continuation else { return }
      self.continuation = nil
      if let error {
        continuation.resume(throwing: error)
      } else if let data = photo.fileDataRepresentation() {
        continuation.resume(returning: .init(jpegData: data, source: .iPhone, capturedAt: Date()))
      } else {
        continuation.resume(throwing: CaptureError.noImageData)
      }
    }
  }
}

enum CaptureError: LocalizedError {
  case notReady, captureInProgress, noImageData, glassesNotConnected, storageUnavailable
  var errorDescription: String? {
    switch self {
    case .notReady: "The camera isn’t ready yet."
    case .captureInProgress: "One photo is already being taken."
    case .noImageData: "The photo didn’t save. Please try again."
    case .glassesNotConnected: "Connect your Meta glasses first."
    case .storageUnavailable: "This photo could not be stored safely. Free some space and try again."
    }
  }
}

struct CameraPreview: UIViewRepresentable {
  let session: AVCaptureSession
  func makeUIView(context: Context) -> PreviewView {
    let view = PreviewView()
    view.previewLayer.session = session
    view.previewLayer.videoGravity = .resizeAspectFill
    return view
  }
  func updateUIView(_ view: PreviewView, context: Context) { view.previewLayer.session = session }
}

final class PreviewView: UIView {
  override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
  var previewLayer: AVCaptureVideoPreviewLayer { layer as! AVCaptureVideoPreviewLayer }
}
