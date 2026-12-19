import PhotosUI
import SwiftData
import SwiftUI

struct RootView: View {
  @Environment(\.modelContext) private var context
  @Environment(\.scenePhase) private var scenePhase
  @StateObject private var phone = IPhoneCameraSource()
  @StateObject private var glasses = MetaGlassesSource()
  @StateObject private var controller = ScanController()
  @StateObject private var liveGrader = LiveGradingController()
  @State private var showHistory = false
  @State private var showGlasses = false
  @State private var selectedPhoto: PhotosPickerItem?

  private var canRunLiveGrading: Bool {
    guard scenePhase == .active, controller.phase == .camera, liveGrader.isEnabled else {
      return false
    }
    if controller.selectedSource == .iPhone {
      return phone.isReady && !phone.permissionDenied && !phone.cameraUnavailable
    }
    return glasses.previewImage != nil
  }

  var body: some View {
    ZStack {
      FVColor.ink.ignoresSafeArea()
      if controller.selectedSource == .metaGlasses, let image = glasses.previewImage {
        Image(uiImage: image).resizable().scaledToFill().ignoresSafeArea()
      } else {
        CameraPreview(session: phone.session).ignoresSafeArea()
      }
      CameraChrome(
        controller: controller,
        liveGrader: liveGrader,
        capture: { Task { await controller.scan(using: phone, glasses: glasses) } },
        toggleLive: { liveGrader.toggle(frameProvider: liveFrameProvider) },
        toggleVoice: {
          controller.speaker.isVoiceEnabled.toggle()
          if controller.speaker.isVoiceEnabled { controller.speaker.resetLiveMemory() }
        },
        history: { showHistory = true },
        glasses: { showGlasses = true },
        selectedPhoto: $selectedPhoto
      )
      if (phone.permissionDenied || phone.cameraUnavailable) && controller.selectedSource == .iPhone {
        CameraPermissionOverlay(
          selectedPhoto: $selectedPhoto,
          unavailable: phone.cameraUnavailable,
          history: { showHistory = true }
        )
      }
      if controller.phase == .capturing || controller.phase == .analyzing {
        WorkingOverlay(phase: controller.phase)
      }
      if controller.phase == .result, let scan = controller.activeScan {
        ResultView(scan: scan, controller: controller).zIndex(5)
      }
    }
    .animation(.spring(response: 0.42, dampingFraction: 0.86), value: controller.phase)
    .task {
      controller.attach(context)
      liveGrader.onGrade = { [weak speaker = controller.speaker] grade in
        speaker?.considerLive(grade)
      }
      await phone.start()
      syncLiveGrading()
    }
    .onChange(of: canRunLiveGrading) { _, _ in
      syncLiveGrading()
    }
    .onChange(of: scenePhase) { _, phase in
      if phase == .active {
        Task {
          await controller.syncPending()
          if controller.phase == .camera {
            if controller.selectedSource == .iPhone { await phone.start() }
            else { _ = await glasses.connectAndPreview() }
            syncLiveGrading()
          }
        }
      } else {
        liveGrader.stop()
        controller.speaker.stop()
        phone.stop()
        glasses.stop()
      }
    }
    .onChange(of: selectedPhoto) { _, item in
      guard let item else { return }
      Task {
        defer { selectedPhoto = nil }
        do {
          guard let data = try await item.loadTransferable(type: Data.self) else {
            throw CaptureError.noImageData
          }
          await controller.importPhoto(data)
        } catch { controller.shopperMessage = "That photo could not be opened. Choose another photo." }
      }
    }
    .onChange(of: controller.selectedSource) { _, source in
      Task {
        liveGrader.stop()
        if source == .iPhone {
          glasses.stop()
          await phone.start()
        } else {
          phone.stop()
        }
        syncLiveGrading()
      }
    }
    .onChange(of: controller.phase) { _, phase in
      if phase == .result {
        liveGrader.stop()
        phone.stop()
        glasses.stop()
      } else if phase == .capturing || phase == .analyzing {
        liveGrader.stop()
      } else if phase == .camera && scenePhase == .active {
        Task {
          if controller.selectedSource == .iPhone { await phone.start() }
          else { _ = await glasses.connectAndPreview() }
          syncLiveGrading()
        }
      }
    }
    .onChange(of: glasses.captureButtonRequest) { _, _ in
      guard controller.selectedSource == .metaGlasses, controller.phase == .camera else { return }
      Task { await controller.scan(using: phone, glasses: glasses) }
    }
    .onOpenURL { url in Task { await glasses.handle(url: url) } }
    .sheet(isPresented: $showHistory) { HistoryView(controller: controller) }
    .sheet(isPresented: $showGlasses) {
      GlassesSheet(glasses: glasses, controller: controller).presentationDetents([.medium, .large])
    }
    .task(id: scenePhase) {
      guard scenePhase == .active else { return }
      while !Task.isCancelled {
        try? await Task.sleep(for: .seconds(20))
        await controller.syncPending()
      }
    }
    .alert(
      "FreshVision",
      isPresented: Binding(
        get: { controller.shopperMessage != nil && controller.phase == .camera },
        set: { if !$0 { controller.shopperMessage = nil } })
    ) {
      Button("OK", role: .cancel) {}
    } message: {
      Text(controller.shopperMessage ?? "")
    }
  }

  private func syncLiveGrading() {
    if canRunLiveGrading {
      liveGrader.start(frameProvider: liveFrameProvider)
    } else {
      liveGrader.stop()
    }
  }

  @MainActor
  private func liveFrameProvider() async -> Data? {
    if controller.selectedSource == .iPhone {
      return await phone.latestLiveFrameJPEG(maxDimension: 640, quality: 0.62)
    }
    guard let image = glasses.previewImage else { return nil }
    return image.freshVisionLiveJPEG()
  }
}

private struct CameraChrome: View {
  @ObservedObject var controller: ScanController
  @ObservedObject var liveGrader: LiveGradingController
  @ObservedObject private var speaker: VerdictSpeaker
  let capture, toggleLive, toggleVoice, history, glasses: () -> Void
  @Binding var selectedPhoto: PhotosPickerItem?

  init(controller: ScanController, liveGrader: LiveGradingController,
       capture: @escaping () -> Void, toggleLive: @escaping () -> Void,
       toggleVoice: @escaping () -> Void, history: @escaping () -> Void,
       glasses: @escaping () -> Void, selectedPhoto: Binding<PhotosPickerItem?>) {
    self.controller = controller
    self.liveGrader = liveGrader
    self.speaker = controller.speaker
    self.capture = capture
    self.toggleLive = toggleLive
    self.toggleVoice = toggleVoice
    self.history = history
    self.glasses = glasses
    self._selectedPhoto = selectedPhoto
  }

  private var reticleColor: Color {
    guard liveGrader.isEnabled, let grade = liveGrader.latestGrade else {
      return FVColor.cream.opacity(0.86)
    }
    switch grade.level {
    case .worthBuying: return FVColor.lime.opacity(0.95)
    case .checkCloser: return FVColor.amber.opacity(0.95)
    case .skip: return FVColor.tomato.opacity(0.95)
    case .pointAtFruit: return FVColor.cream.opacity(0.75)
    }
  }

  var body: some View {
    VStack(spacing: 12) {
      HStack {
        VStack(alignment: .leading, spacing: 2) {
          Text("FRESHVISION").font(.system(size: 13, weight: .black, design: .rounded)).tracking(2.1)
          Text(
            controller.selectedSource == .metaGlasses
              ? "Seeing through your glasses"
              : (liveGrader.isEnabled ? "Live fruit grading" : "Tap shutter to grade")
          ).font(.system(size: 17, weight: .semibold, design: .rounded))
        }.foregroundStyle(FVColor.cream)
        Spacer()
        Button(action: toggleLive) {
          HStack(spacing: 6) {
            Circle()
              .fill(liveGrader.isEnabled ? FVColor.lime : FVColor.cream.opacity(0.45))
              .frame(width: 8, height: 8)
            Text(liveGrader.isEnabled ? "LIVE" : "PAUSED")
              .font(.system(size: 12, weight: .black, design: .rounded))
              .tracking(1.1)
          }
          .foregroundStyle(FVColor.cream)
          .padding(.horizontal, 12)
          .padding(.vertical, 9)
          .background(.ultraThinMaterial, in: Capsule())
        }
        .accessibilityLabel(liveGrader.isEnabled ? "Pause live grading" : "Resume live grading")

        Button(action: toggleVoice) {
          Image(systemName: speaker.isVoiceEnabled ? "speaker.wave.2.fill" : "speaker.slash.fill")
            .font(.system(size: 17, weight: .bold))
            .frame(width: 40, height: 40)
            .background(.ultraThinMaterial, in: Circle())
        }
        .foregroundStyle(speaker.isVoiceEnabled ? FVColor.lime : FVColor.cream.opacity(0.6))
        .accessibilityLabel(speaker.isVoiceEnabled ? "Turn voice off" : "Turn voice on")

        Button(action: glasses) {
          Image(systemName: "eyeglasses").font(.system(size: 19, weight: .bold)).frame(
            width: 44, height: 44
          ).background(.ultraThinMaterial, in: Circle())
        }
        .foregroundStyle(FVColor.cream)
        .accessibilityLabel("Meta glasses")
        .accessibilityHint("Connect glasses or choose the glasses camera")
      }.padding(.horizontal, 20).padding(.top, 10)

      Spacer(minLength: 8)

      RoundedRectangle(cornerRadius: 36)
        .stroke(reticleColor, lineWidth: 3)
        .frame(width: 280, height: 300)
        .animation(.easeInOut(duration: 0.25), value: reticleColor)
        .overlay(alignment: .top) {
          Text(liveGrader.isEnabled ? "POINT AT FRUIT" : "ONE FRUIT")
            .font(.system(size: 11, weight: .black, design: .rounded)).tracking(1.7)
            .foregroundStyle(FVColor.ink)
            .padding(.horizontal, 13).padding(.vertical, 7)
            .background(FVColor.cream, in: Capsule())
            .offset(y: -15)
        }

      Spacer(minLength: 8)

      LiveVerdictHUD(liveGrader: liveGrader)
        .padding(.horizontal, 18)

      HStack {
        Button(action: history) {
          Label("History", systemImage: "clock.arrow.circlepath").labelStyle(.iconOnly).font(
            .title2
          ).frame(width: 58, height: 48)
        }
        PhotosPicker(selection: $selectedPhoto, matching: .images) {
          Image(systemName: "photo.on.rectangle").font(.title2).frame(width: 44, height: 48)
        }.accessibilityLabel("Choose a fruit photo")
        Spacer()
        Button(action: capture) {
          ZStack {
            Circle().fill(FVColor.cream).frame(width: 82, height: 82)
            Circle().stroke(FVColor.ink, lineWidth: 4).frame(width: 68, height: 68)
            Circle().fill(FVColor.tomato).frame(width: 52, height: 52)
          }
        }.accessibilityLabel("Save detailed fruit scan")
        Spacer()
        VStack(spacing: 4) {
          Image(systemName: controller.selectedSource == .metaGlasses ? "eyeglasses" : "iphone")
          Text(controller.selectedSource == .metaGlasses ? "Glasses" : "iPhone").font(
            .caption2.bold())
        }.frame(width: 70, height: 48)
      }.foregroundStyle(FVColor.cream).padding(.horizontal, 22).padding(.bottom, 10)

      Text("Live view grades in real time. Tap shutter to save a detailed scan.")
        .font(.caption2).multilineTextAlignment(.center).foregroundStyle(FVColor.cream.opacity(0.75))
        .padding(.horizontal, 24).padding(.bottom, 6)
    }.background(
      LinearGradient(
        colors: [.black.opacity(0.70), .clear, .clear, .black.opacity(0.82)], startPoint: .top,
        endPoint: .bottom
      ).ignoresSafeArea())
  }
}

private struct LiveVerdictHUD: View {
  @ObservedObject var liveGrader: LiveGradingController

  private func accent(for level: LiveVerdictLevel) -> Color {
    switch level {
    case .worthBuying: FVColor.lime
    case .checkCloser: FVColor.amber
    case .skip: FVColor.tomato
    case .pointAtFruit: FVColor.cream.opacity(0.75)
    }
  }

  var body: some View {
    Group {
      if !liveGrader.isEnabled {
        HStack(spacing: 8) {
          Image(systemName: "pause.circle.fill").foregroundStyle(FVColor.cream.opacity(0.8))
          Text("Live grading paused — tap LIVE or shutter")
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(FVColor.cream)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 11)
        .background(FVColor.ink.opacity(0.82), in: Capsule())
      } else if let grade = liveGrader.latestGrade, grade.level != .pointAtFruit {
        let color = accent(for: grade.level)
        VStack(alignment: .leading, spacing: 6) {
          HStack(spacing: 8) {
            Text(grade.level.badgeTitle.uppercased())
              .font(.system(size: 12, weight: .black, design: .rounded))
              .tracking(1.0)
              .foregroundStyle(FVColor.ink)
              .padding(.horizontal, 10)
              .padding(.vertical, 4)
              .background(color, in: Capsule())

            if let fruit = grade.produceName {
              Text(fruit)
                .font(.system(size: 16, weight: .bold, design: .rounded))
                .foregroundStyle(FVColor.cream)
                .lineLimit(1)
            }
            Spacer()
            if liveGrader.isScanning {
              ProgressView()
                .controlSize(.small)
                .tint(color)
            } else if let shelf = grade.shelfLife {
              Text(shelf)
                .font(.caption.weight(.semibold))
                .foregroundStyle(FVColor.cream.opacity(0.78))
            }
          }
          Text(grade.reason)
            .font(.subheadline.weight(.medium))
            .foregroundStyle(FVColor.cream.opacity(0.94))
            .lineLimit(2)
            .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
          RoundedRectangle(cornerRadius: 20, style: .continuous)
            .fill(FVColor.ink.opacity(0.86))
            .overlay(
              RoundedRectangle(cornerRadius: 20, style: .continuous)
                .stroke(color.opacity(0.7), lineWidth: 1.5)
            )
        )
        .transition(.opacity.combined(with: .scale(scale: 0.97)))
      } else {
        HStack(spacing: 9) {
          if liveGrader.isScanning {
            ProgressView().controlSize(.small).tint(FVColor.lime)
          } else {
            Circle().fill(FVColor.lime).frame(width: 8, height: 8)
          }
          Text(liveGrader.statusNote ?? liveGrader.latestGrade?.reason ?? "Point at fruit to grade live")
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(FVColor.cream)
            .lineLimit(1)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 11)
        .background(FVColor.ink.opacity(0.82), in: Capsule())
      }
    }
    .animation(.easeInOut(duration: 0.22), value: liveGrader.latestGrade)
    .animation(.easeInOut(duration: 0.2), value: liveGrader.isEnabled)
  }
}

private struct WorkingOverlay: View {
  let phase: ScanController.Phase
  var body: some View {
    ZStack {
      Color.black.opacity(0.58).ignoresSafeArea()
      VStack(spacing: 20) {
        ProgressView().tint(FVColor.lime).scaleEffect(1.6)
        Text(phase == .capturing ? "Taking a closer look" : "Checking color, skin and shape").font(
          .title3.bold()
        ).foregroundStyle(FVColor.cream)
      }
    }.accessibilityElement(children: .combine).accessibilityAddTraits(.updatesFrequently)
  }
}

private struct CameraPermissionOverlay: View {
  @Binding var selectedPhoto: PhotosPickerItem?
  let unavailable: Bool
  let history: () -> Void
  var body: some View {
    ZStack {
      FVColor.ink.opacity(0.96).ignoresSafeArea()
      VStack(spacing: 18) {
        Image(systemName: "camera.fill").font(.system(size: 42, weight: .bold)).foregroundStyle(
          FVColor.lime)
        Text(unavailable ? "Choose a fruit photo" : "Turn on camera access").font(.system(size: 32, weight: .black, design: .rounded))
          .foregroundStyle(FVColor.cream)
        Text(
          unavailable ? "The camera is unavailable on this device. You can check a fruit photo from your library."
            : "Allow Camera in Settings, or choose a fruit photo from your library."
        ).font(.title3).multilineTextAlignment(.center).foregroundStyle(FVColor.cream.opacity(0.82))
        if !unavailable { Button("Open Settings") {
          guard let url = URL(string: UIApplication.openSettingsURLString) else { return }
          UIApplication.shared.open(url)
        }.buttonStyle(FVPrimaryButtonStyle(color: FVColor.lime)) }
        PhotosPicker(selection: $selectedPhoto, matching: .images) {
          Label("Choose a fruit photo", systemImage: "photo.on.rectangle")
        }.buttonStyle(FVPrimaryButtonStyle(color: FVColor.cream))
        Button("View history", action: history).foregroundStyle(FVColor.cream).font(.headline)
      }.padding(28)
    }
  }
}

extension UIImage {
  fileprivate func freshVisionLiveJPEG(maxDimension: CGFloat = 640, quality: CGFloat = 0.62) -> Data? {
    let longest = max(size.width, size.height)
    guard longest > 0 else { return nil }
    let scale = min(1, maxDimension / longest)
    let newSize = CGSize(width: size.width * scale, height: size.height * scale)
    return UIGraphicsImageRenderer(size: newSize).image { _ in
      draw(in: CGRect(origin: .zero, size: newSize))
    }.jpegData(compressionQuality: quality)
  }
}
