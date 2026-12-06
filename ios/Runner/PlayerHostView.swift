import AVFoundation
import AVKit
import CoreImage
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

  /// A switch's held frame (`holdFrame(from:)`): the old item's picture over the video, laid out as `videoView`, while
  /// the player layer is black until the new item's first frame (about 0.3 s on the phone).
  private let heldView = UIImageView()
  private var heldSince: CFTimeInterval?
  private var heldDeadline: CFTimeInterval = 0
  /// The layer has said it has no frame since the hold began, so the next one it has is the new item's.
  private var heldSawBlank = false
  private weak var heldFrom: AVPlayerItem?
  private var heldLink: CADisplayLink?
  private static let heldFrameLimit: CFTimeInterval = 2

  /// A hand-over's second player on its own layer: under the video while it waits at the second, over it from the
  /// swap until the video's layer shows the same player.
  private var nextView: VideoView?
  /// When `nextView` went over the video, which took its player at the same moment.
  private var nextRaisedAt: CFTimeInterval?
  /// A raised layer whose hand-over is over, left over the video until the video's layer shows the player too.
  private var cover: (view: VideoView, raisedAt: CFTimeInterval)?
  private var coverLink: CADisplayLink?
  /// Just after the video's layer takes a player its readiness can still be the old player's.
  private static let coverSettle: CFTimeInterval = 0.25
  /// The covering layer leaves by then whatever the video's layer says. Started from a second well past its keyframe,
  /// the 3× file gave no new frame for up to 1.4 s after the swap (phone), and the video's layer is black until one:
  /// the cover's standing frame beats that.
  private static let coverLimit: CFTimeInterval = 3
  /// A cover kept longer than this is logged, with whether the video's layer came ready or the limit took it.
  private static let coverLogAfter: CFTimeInterval = 1

  var playerLayer: AVPlayerLayer { videoView.playerLayer }

  /// The small window is up, starting or closing: it draws `playerLayer` alone, so a hand-over's covering layer
  /// would not be seen there.
  var pipBusy: Bool { starting || stopUnderWay || pip?.isPictureInPictureActive == true }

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
      nextView?.playerLayer.videoGravity = playerLayer.videoGravity
      cover?.view.playerLayer.videoGravity = playerLayer.videoGravity
      heldView.contentMode = Self.contentMode(for: fit)
      setNeedsLayout()
    }
  }

  var mirrored = false {
    didSet {
      guard mirrored != oldValue else { return }
      videoView.transform = mirrored ? CGAffineTransform(scaleX: -1, y: 1) : .identity
      nextView?.transform = videoView.transform
      cover?.view.transform = videoView.transform
      heldView.transform = videoView.transform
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
    heldView.isUserInteractionEnabled = false
    heldView.isHidden = true
    heldView.contentMode = Self.contentMode(for: fit)
    addSubview(heldView)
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
    for view in [nextView, cover?.view].compactMap({ $0 }) {
      view.bounds = videoView.bounds
      view.center = videoView.center
    }
    heldView.bounds = videoView.bounds
    heldView.center = videoView.center
  }

  func prepareNext(_ player: AVPlayer) {
    dropNext()
    let view = VideoView()
    view.backgroundColor = .black
    view.isUserInteractionEnabled = false
    view.playerLayer.videoGravity = playerLayer.videoGravity
    view.transform = videoView.transform
    view.bounds = videoView.bounds
    view.center = videoView.center
    view.playerLayer.player = player
    insertSubview(view, belowSubview: videoView)
    nextView = view
  }

  /// The swap: the second player's layer goes over the video and the video's layer takes that player under it, so
  /// the moment it has no frame of the player yet is never seen, and picture in picture (which draws the video's layer)
  /// has the new player from here on. `committed` runs once Core Animation has committed the raise: called inside a
  /// display tick, that can wait for the main thread to come free.
  func raiseNext(_ player: AVPlayer, committed: (() -> Void)? = nil) {
    guard let nextView else {
      self.player = player
      return
    }
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    if let committed {
      CATransaction.setCompletionBlock { MainActor.assumeIsolated { committed() } }
    }
    insertSubview(nextView, aboveSubview: videoView)
    // An earlier hand-over's cover would lie over the raised layer, showing a player that has just stopped.
    dropCover()
    self.player = player
    CATransaction.commit()
    nextRaisedAt = CACurrentMediaTime()
  }

  /// The video's layer shows the raised layer's player.
  var nextShown: Bool { nextRaisedAt.map { shown(since: $0) } ?? false }

  private func shown(since raised: CFTimeInterval) -> Bool {
    playerLayer.isReadyForDisplay && CACurrentMediaTime() - raised >= Self.coverSettle
  }

  /// The hand-over is over. A raised layer stays over the video until the video's layer shows its player, or for
  /// `coverLimit`: until then the video's layer is black, after an interruption just after the swap or while the new
  /// item has no frame past the one it was prerolled at.
  func releaseNext() {
    guard let view = nextView, let raised = nextRaisedAt else { return dropNext() }
    nextView = nil
    nextRaisedAt = nil
    if shown(since: raised) { return Self.remove(view) }
    dropCover()
    cover = (view: view, raisedAt: raised)
    let link = CADisplayLink(target: CoverTick(self), selector: #selector(CoverTick.tick(_:)))
    link.add(to: .main, forMode: .common)
    coverLink = link
    // No display tick in the background, where nothing is seen.
    let left = max(0, raised + Self.coverLimit - CACurrentMediaTime())
    DispatchQueue.main.asyncAfter(deadline: .now() + left) { [weak self, weak view] in
      MainActor.assumeIsolated {
        guard let self, let view, self.cover?.view === view else { return }
        self.logCover("limit")
        self.dropCover()
      }
    }
  }

  fileprivate func coverTick() {
    guard let cover else { return dropCover() }
    guard shown(since: cover.raisedAt) else { return }
    logCover("ready")
    dropCover()
  }

  private func logCover(_ by: String) {
    guard let raised = cover?.raisedAt else { return }
    let kept = CACurrentMediaTime() - raised
    guard kept > Self.coverLogAfter else { return }
    onLog?("cover kept", ["ms": Int((kept * 1000).rounded()), "by": by,
                          "coverReady": cover?.view.playerLayer.isReadyForDisplay ?? false])
  }

  private func dropCover() {
    coverLink?.invalidate()
    coverLink = nil
    guard let view = cover?.view else { return }
    cover = nil
    Self.remove(view)
  }

  func dropNext() {
    nextRaisedAt = nil
    guard let view = nextView else { return }
    nextView = nil
    Self.remove(view)
  }

  private static func remove(_ view: VideoView) {
    view.removeFromSuperview()
    // Letting a layer's player go is slow on the main thread (PlayerRegistry); not at the switch.
    DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
      MainActor.assumeIsolated { view.playerLayer.player = nil }
    }
  }

  /// For the playback trace, what covers the video: 0 nothing, 1 a hand-over's layer waiting under it, 2 that layer
  /// raised over it, 3 its cover left after the hand-over; 10 more while a held frame is over them all.
  var layerOnTop: Int {
    let layer = cover != nil ? 3 : nextView == nil ? 0 : nextRaisedAt == nil ? 1 : 2
    return heldSince == nil ? layer : layer + 10
  }

  /// Whether a hand-over's own layer (waiting, raised or left as the cover) has a frame; nil without one.
  var secondLayerReady: Bool? { (nextView ?? cover?.view)?.playerLayer.isReadyForDisplay }

  /// The held frame waits for a frame of the new item no one has taken from its output (`newItemHasFrame`).
  var holdsFrame: Bool { heldSince != nil }

  /// A frame is on screen: the video's own, or a hand-over's raised layer's.
  private var showsFrame: Bool {
    if playerLayer.isReadyForDisplay { return true }
    if nextRaisedAt != nil, nextView?.playerLayer.isReadyForDisplay == true { return true }
    return cover?.view.playerLayer.isReadyForDisplay == true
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

  /// Called before `item` is replaced. Nothing is held while nothing shows yet, off screen, or in picture in picture
  /// (the small window draws the player layer itself, not this view). `taken` is the frame on screen if the playback
  /// trace took it from the output first.
  func holdFrame(from item: AVPlayerItem, taken: CVPixelBuffer? = nil) {
    if heldSince != nil {
      // A switch before the last one drew: the held picture is still what is on screen.
      heldSawBlank = !playerLayer.isReadyForDisplay
      heldDeadline = CACurrentMediaTime() + Self.heldFrameLimit
      return
    }
    let pipUp = starting || pip?.isPictureInPictureActive == true
    guard showsFrame, window != nil, !bounds.isEmpty, !pipUp else { return }
    let scale = max(traitCollection.displayScale, 1)
    let pixels = CGSize(width: bounds.width * scale, height: bounds.height * scale)
    guard let picture = Self.heldPicture(of: item, covering: pixels, taken: taken) else { return }
    heldView.image = picture.image
    heldView.preferredImageDynamicRange = picture.hdr ? .high : .unspecified
    heldView.isHidden = false
    let now = CACurrentMediaTime()
    heldSince = now
    heldDeadline = now + Self.heldFrameLimit
    heldSawBlank = false
    heldFrom = item
    let link = CADisplayLink(target: HeldFrameTick(self), selector: #selector(HeldFrameTick.tick(_:)))
    link.add(to: .main, forMode: .common)
    heldLink = link
  }

  func releaseHeldFrame(_ reason: String) {
    guard let since = heldSince else { return }
    heldSince = nil
    heldLink?.invalidate()
    heldLink = nil
    heldFrom = nil
    heldView.isHidden = true
    heldView.image = nil
    onLog?("frame held", ["ms": Int(((CACurrentMediaTime() - since) * 1000).rounded()), "by": reason])
  }

  /// Each frame while a picture is held. The layer's readiness alone can still be the old item's just after the
  /// replace, so it counts once it has dropped, or once the new item's output has a frame.
  fileprivate func heldFrameTick() {
    guard heldSince != nil else { return }
    if !playerLayer.isReadyForDisplay {
      heldSawBlank = true
    } else if heldSawBlank || newItemHasFrame() {
      releaseHeldFrame("ready")
      return
    }
    if CACurrentMediaTime() >= heldDeadline { releaseHeldFrame("timeout") }
  }

  private func newItemHasFrame() -> Bool {
    guard let item = player?.currentItem, item !== heldFrom, let output = Self.videoOutput(of: item) else { return false }
    return output.hasNewPixelBuffer(forItemTime: item.currentTime())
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
    releaseHeldFrame("dispose")
    dropNext()
    dropCover()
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

  /// The held picture's counterpart of `gravity(for:)`, inside the same frame.
  static func contentMode(for fit: FitMode) -> UIView.ContentMode {
    switch fit {
    case .fit: .scaleAspectFit
    case .fill: .scaleAspectFill
    case .stretch, .ratio16x9, .ratio4x3: .scaleToFill
    }
  }

  static func videoFrame(for fit: FitMode, in bounds: CGRect) -> CGRect {
    switch fit {
    case .fit, .fill, .stretch: bounds
    case .ratio16x9: AVMakeRect(aspectRatio: CGSize(width: 16, height: 9), insideRect: bounds)
    case .ratio4x3: AVMakeRect(aspectRatio: CGSize(width: 4, height: 3), insideRect: bounds)
    }
  }

  /// FrameCapture and the held frame read frames from this output; it is cheap until a frame is copied.
  /// AVAssetImageGenerator can't read the local HLS.
  static func attachVideoOutput(to item: AVPlayerItem) {
    guard !item.outputs.contains(where: { $0 is AVPlayerItemVideoOutput }) else { return }
    item.add(AVPlayerItemVideoOutput(pixelBufferAttributes: nil))
  }

  static func videoOutput(of item: AVPlayerItem) -> AVPlayerItemVideoOutput? {
    item.outputs.lazy.compactMap { $0 as? AVPlayerItemVideoOutput }.first
  }

  private static let heldContext = CIContext(options: [.cacheIntermediates: false])

  /// `item`'s current frame at its presentation aspect (which carries any non-square pixels, as the layer draws it),
  /// scaled down to just cover `pixels`: a 4K or 8K frame copied whole would cost tens of megabytes for 0.3 s. A PQ or
  /// HLG frame stays HDR.
  static func heldPicture(of item: AVPlayerItem, covering pixels: CGSize,
                          taken: CVPixelBuffer? = nil) -> (image: UIImage, hdr: Bool)? {
    guard let output = videoOutput(of: item),
          let buffer = output.copyPixelBuffer(forItemTime: item.currentTime(), itemTimeForDisplay: nil) ?? taken else {
      return nil
    }
    let frame = CIImage(cvPixelBuffer: buffer)
    let source = frame.extent.size
    guard source.width > 0, source.height > 0 else { return nil }
    let presented = item.presentationSize
    let shown = presented.width > 0 && presented.height > 0 ? presented : source
    let scale = min(1, max(pixels.width / shown.width, pixels.height / shown.height))
    let size = CGSize(width: max(1, (shown.width * scale).rounded()), height: max(1, (shown.height * scale).rounded()))
    let scaled = frame.transformed(by: CGAffineTransform(scaleX: size.width / source.width,
                                                         y: size.height / source.height))
    let rect = CGRect(origin: .zero, size: size)
    let transfer = CVBufferCopyAttachment(buffer, kCVImageBufferTransferFunctionKey, nil) as? String
    let hdr = transfer == (kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ as String)
      || transfer == (kCVImageBufferTransferFunction_ITU_R_2100_HLG as String)
    if hdr, let space = CGColorSpace(name: CGColorSpace.itur_2100_PQ),
       let picture = heldContext.createCGImage(scaled, from: rect, format: .RGBAh, colorSpace: space) {
      return (UIImage(cgImage: picture), true)
    }
    guard let picture = heldContext.createCGImage(scaled, from: rect) else { return nil }
    return (UIImage(cgImage: picture), false)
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
      self.releaseHeldFrame("pip")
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

/// The covering layer's display link target. A link retains its target, so this holds the view weakly.
@MainActor
private final class CoverTick: NSObject {
  private weak var host: PlayerHostView?

  init(_ host: PlayerHostView) {
    self.host = host
  }

  @objc func tick(_ link: CADisplayLink) {
    guard let host else {
      link.invalidate()
      return
    }
    host.coverTick()
  }
}

/// The held frame's display link target. A link retains its target, so this holds the view weakly.
@MainActor
private final class HeldFrameTick: NSObject {
  private weak var host: PlayerHostView?

  init(_ host: PlayerHostView) {
    self.host = host
  }

  @objc func tick(_ link: CADisplayLink) {
    guard let host else {
      link.invalidate()
      return
    }
    host.heldFrameTick()
  }
}
