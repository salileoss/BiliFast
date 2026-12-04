import AVFoundation
import AVKit
import UIKit

enum FitMode {
  case fit, fill, stretch, ratio16x9, ratio4x3
}

/// The video in one plain UIView that Flutter's platform view only attaches, so rotation and picture in picture
/// never move it into a system controller (build 1 crashed that way with AVPlayerViewController). It takes no
/// touches: danmaku and every gesture are Flutter's, drawn above it.
final class PlayerHostView: UIView, AVPictureInPictureControllerDelegate {
  /// The AVPlayerLayer lives on its own subview: the 16:9 and 4:3 modes letterbox its frame and mirroring flips it.
  final class VideoView: UIView {
    override class var layerClass: AnyClass { AVPlayerLayer.self }
    var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
  }

  let videoView = VideoView()
  private(set) var pip: AVPictureInPictureController?
  /// Picture in picture is about to start (true) or has stopped (false).
  var onPiPActive: ((Bool) -> Void)?
  /// The small window's restore button was tapped, or the app came back to the front while it plays. Returns whether a
  /// page that shows this view may be on its way; while off screen the restore then waits for the view to be back in a
  /// window.
  var onRestore: (() -> Bool)?
  var onLog: ((String, [String: Any]) -> Void)?
  private var pendingRestore: RestoreWaiter?
  /// From a stop Dart asked for (`stopPiP`) until picture in picture has stopped. AVKit asks for the restore on that
  /// stop too, and it must not reach Dart as the restore button: a covered page or a released kept page would come back.
  private var stopping = false
  /// Dart's answer to the one restore it hears of per window: the restore button and a return to the app can both ask,
  /// and a second ask would push a kept page twice.
  private var restoreAnswer: Bool?
  /// willStart until didStart: a stop asked for then may never land, so a return closes the window only once it has
  /// started.
  private var starting = false
  /// From a stop's first sign (willStop, AVKit's restore, a return's stop) until didStop.
  private var stopUnderWay = false
  /// Back from the background with the window up: it closes once the app is active and the window has started.
  private var closeWhenActive = false
  private var lifecycle: [NSObjectProtocol] = []

  var playerLayer: AVPlayerLayer { videoView.playerLayer }

  var player: AVPlayer? {
    get { playerLayer.player }
    set {
      guard newValue !== playerLayer.player else { return }
      playerLayer.player = newValue
      if newValue != nil { makePiPIfNeeded() }
    }
  }

  var autoPiP = true {
    didSet { pip?.canStartPictureInPictureAutomaticallyFromInline = autoPiP }
  }

  var fit: FitMode = .fit {
    didSet {
      guard fit != oldValue else { return }
      playerLayer.videoGravity = Self.gravity(for: fit)
      setNeedsLayout()
    }
  }

  var mirrored = false {
    didSet {
      guard mirrored != oldValue else { return }
      videoView.transform = mirrored ? CGAffineTransform(scaleX: -1, y: 1) : .identity
    }
  }

  override init(frame: CGRect) {
    super.init(frame: frame)
    backgroundColor = .black
    clipsToBounds = true
    isUserInteractionEnabled = false
    videoView.backgroundColor = .black
    videoView.isUserInteractionEnabled = false
    playerLayer.videoGravity = Self.gravity(for: fit)
    addSubview(videoView)
    // UIScene's notifications, as this is a scene app (UIApplication's are derived from them); object nil, as there is
    // one scene and a kept page's view has no window to name it. willEnterForeground is posted only on the way back
    // from the background, so pulling Control Center or Notification Center over the app closes nothing.
    let center = NotificationCenter.default
    lifecycle = [
      center.addObserver(forName: UIScene.willEnterForegroundNotification, object: nil, queue: .main) { [weak self] _ in
        MainActor.assumeIsolated { self?.cameBack() }
      },
      center.addObserver(forName: UIScene.didActivateNotification, object: nil, queue: .main) { [weak self] _ in
        MainActor.assumeIsolated { self?.becameActive() }
      },
    ]
  }

  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  override func layoutSubviews() {
    super.layoutSubviews()
    let frame = Self.videoFrame(for: fit, in: bounds)
    // bounds and center, not frame: frame is undefined while the mirror transform is set.
    videoView.bounds = CGRect(origin: .zero, size: frame.size)
    videoView.center = CGPoint(x: frame.midX, y: frame.midY)
  }

  func attach(to container: UIView) {
    frame = container.bounds
    autoresizingMask = [.flexibleWidth, .flexibleHeight]
    container.addSubview(self)
  }

  /// Leaves the container only if no newer platform view has taken this view since.
  func detach(from container: UIView) {
    if superview === container { removeFromSuperview() }
  }

  func startPiP() {
    guard let pip else {
      onLog?("picture in picture unavailable", ["supported": AVPictureInPictureController.isPictureInPictureSupported()])
      return
    }
    guard pip.isPictureInPicturePossible else {
      onLog?("picture in picture not possible yet", [:])
      return
    }
    pip.startPictureInPicture()
  }

  func stopPiP() {
    guard let pip, pip.isPictureInPictureActive else { return }
    stopping = true
    pip.stopPictureInPicture()
  }

  /// Back from the background with the small window up: it closes as its restore button would, once the app is
  /// active. Dart hears of the restore now, before a notification tap that brought the app back (iOS hands the tap
  /// over between this and the activation), so the tap's page opens over the restored one rather than under it.
  private func cameBack() {
    guard let pip, !stopUnderWay, starting || pip.isPictureInPictureActive else { return }
    // Not after a stop Dart asked for (one asked while starting may have been dropped): then it hears of no restore.
    if !stopping { _ = askRestore() }
    closeWhenActive = true
  }

  private func becameActive() {
    guard closeWhenActive, !starting else { return }
    closeWhenActive = false
    guard let pip, pip.isPictureInPictureActive, !stopUnderWay else { return }
    stopUnderWay = true
    onLog?("picture in picture closed on return", [:])
    // Without setting `stopping`, so AVKit's restore takes the restore button's path.
    pip.stopPictureInPicture()
  }

  private func askRestore() -> Bool {
    if let restoreAnswer { return restoreAnswer }
    let answer = onRestore?() ?? false
    restoreAnswer = answer
    return answer
  }

  private func clearWindowState() {
    stopping = false
    starting = false
    stopUnderWay = false
    restoreAnswer = nil
    closeWhenActive = false
  }

  /// The disposed player's first half: nothing of this view reaches Dart any more and it leaves the screen.
  func retire() {
    lifecycle.forEach { NotificationCenter.default.removeObserver($0) }
    lifecycle = []
    stopPiP()
    finishRestore(false)
    pip?.delegate = nil
    pip?.canStartPictureInPictureAutomaticallyFromInline = false
    onPiPActive = nil
    onRestore = nil
    onLog = nil
    PlayerTeardown.step("host out of window") { removeFromSuperview() }
  }

  /// The second half, once the page transition is over (PlayerRegistry).
  func finishTeardown() {
    PlayerTeardown.step("pip release") { pip = nil }
    PlayerTeardown.step("layer release") { playerLayer.player = nil }
  }

  override func didMoveToWindow() {
    super.didMoveToWindow()
    guard window != nil, pendingRestore != nil else { return }
    // A new platform view enters the window with its frame just set by the engine, before the layout pass that
    // sizes the video to it, and AVKit animates the small window into the video's frame.
    layoutIfNeeded()
    finishRestore(true)
  }

  /// The small window's restore button, a return to the app, or a stop Dart asked for. AVKit waits on the handler
  /// before it animates the window back, so it is always called, within 3 s.
  func restoreForPiPStop(_ completion: @escaping (Bool) -> Void) {
    finishRestore(false)
    stopUnderWay = true
    if stopping {
      completion(window != nil)
      return
    }
    // After a return Dart was already asked as the app came back; asking again would say no, since the page it pushed
    // has turned restorable off.
    let comingBack = askRestore()
    if window != nil {
      completion(true)
      return
    }
    guard comingBack else {
      completion(false)
      return
    }
    let waiter = RestoreWaiter(completion, log: onLog)
    pendingRestore = waiter
    // Holds the waiter, not the view: the handler is called even if the player is disposed meanwhile. Short of 3 s, so
    // the main actor hop after it still lands inside AVKit's limit.
    Task {
      try? await Task.sleep(for: .milliseconds(2500))
      waiter.finish(false)
    }
  }

  private func finishRestore(_ restored: Bool) {
    pendingRestore?.finish(restored)
    pendingRestore = nil
  }

  static func gravity(for fit: FitMode) -> AVLayerVideoGravity {
    switch fit {
    case .fit: .resizeAspect
    case .fill: .resizeAspectFill
    case .stretch, .ratio16x9, .ratio4x3: .resize
    }
  }

  static func videoFrame(for fit: FitMode, in bounds: CGRect) -> CGRect {
    switch fit {
    case .fit, .fill, .stretch: bounds
    case .ratio16x9: AVMakeRect(aspectRatio: CGSize(width: 16, height: 9), insideRect: bounds)
    case .ratio4x3: AVMakeRect(aspectRatio: CGSize(width: 4, height: 3), insideRect: bounds)
    }
  }

  /// FrameCapture reads frames from this output; it is cheap until a frame is copied. AVAssetImageGenerator
  /// can't read the local HLS.
  static func attachVideoOutput(to item: AVPlayerItem) {
    guard !item.outputs.contains(where: { $0 is AVPlayerItemVideoOutput }) else { return }
    item.add(AVPlayerItemVideoOutput(pixelBufferAttributes: nil))
  }

  private func makePiPIfNeeded() {
    guard pip == nil, AVPictureInPictureController.isPictureInPictureSupported() else { return }
    let controller: AVPictureInPictureController? = AVPictureInPictureController(playerLayer: playerLayer)
    controller?.canStartPictureInPictureAutomaticallyFromInline = autoPiP
    controller?.delegate = self
    pip = controller
  }

  nonisolated func pictureInPictureControllerWillStartPictureInPicture(_ controller: AVPictureInPictureController) {
    // A stop asked for while the window was still starting may never reach didStop.
    Task { @MainActor in
      self.clearWindowState()
      self.starting = true
      self.onPiPActive?(true)
    }
  }

  nonisolated func pictureInPictureControllerDidStartPictureInPicture(_ controller: AVPictureInPictureController) {
    Task { @MainActor in
      self.starting = false
      self.onLog?("picture in picture started", [:])
      // The app came back while the window was still starting.
      if UIApplication.shared.applicationState == .active { self.becameActive() }
    }
  }

  nonisolated func pictureInPictureControllerWillStopPictureInPicture(_ controller: AVPictureInPictureController) {
    Task { @MainActor in self.stopUnderWay = true }
  }

  nonisolated func pictureInPictureControllerDidStopPictureInPicture(_ controller: AVPictureInPictureController) {
    Task { @MainActor in
      self.clearWindowState()
      self.onLog?("picture in picture stopped", [:])
      self.onPiPActive?(false)
    }
  }

  nonisolated func pictureInPictureController(_ controller: AVPictureInPictureController,
                                              failedToStartPictureInPictureWithError error: Error) {
    let detail = String(describing: error)
    Task { @MainActor in
      self.clearWindowState()
      self.onLog?("picture in picture failed to start", ["error": detail])
      self.onPiPActive?(false)
    }
  }

  nonisolated func pictureInPictureController(_ controller: AVPictureInPictureController,
                                              restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completionHandler: @escaping (Bool) -> Void) {
    let completion = RestoreCompletion(call: completionHandler)
    Task { @MainActor in self.restoreForPiPStop(completion.call) }
  }
}

/// Calls AVKit's restore handler exactly once, from whichever of the window or the timeout comes first.
@MainActor
private final class RestoreWaiter {
  private var completion: ((Bool) -> Void)?
  private let log: ((String, [String: Any]) -> Void)?

  init(_ completion: @escaping (Bool) -> Void, log: ((String, [String: Any]) -> Void)?) {
    self.completion = completion
    self.log = log
  }

  func finish(_ restored: Bool) {
    guard let completion else { return }
    self.completion = nil
    log?("picture in picture restore", ["restored": restored])
    completion(restored)
  }
}

/// Carries AVKit's handler, a plain block, to the main actor where it is called.
private struct RestoreCompletion: @unchecked Sendable {
  let call: (Bool) -> Void
}
