import AVFoundation
import CoreImage
import UIKit
import os

/// Every native player by id. A player outlives its Flutter view: picture in picture keeps playing while the view is
/// gone, and a restored page attaches the same host view again. Only `dispose` releases one.
@MainActor
final class PlayerRegistry {
  private let events: PlayerEventApi
  private var players: [Int64: NativePlayer] = [:]
  private var nextId: Int64 = 1
  private var variantsLogged = false

  init(events: PlayerEventApi) {
    self.events = events
  }

  func create() -> Int64 {
    let id = nextId
    nextId += 1
    let player = NativePlayer(id: id, events: events)
    players[id] = player
    player.log("native player created", ["live": players.count])
    if !variantsLogged {
      variantsLogged = true
      if PlaybackVariants.trace { player.log("trace variants", ["trace": true]) }
    }
    return id
  }

  func player(_ id: Int64) throws -> NativePlayer {
    guard let player = players[id] else {
      throw PlayerApiError(code: "no-player", message: "no native player \(id)", details: nil)
    }
    return player
  }

  /// A queue whose URL doesn't parse is still Dart's latest, so `cancelQueue` can't answer true for an older one.
  func refuseUnparsedQueue(_ id: Int64, queueId: Int64) throws {
    try player(id).queueUnparsed(id: queueId)
    throw PlayerApiError(code: "bad-url", message: "the queued URL does not parse", details: nil)
  }

  func hostView(_ id: Int64) -> PlayerHostView? {
    players[id]?.host
  }

  func captureFrame(_ id: Int64, reply: CaptureReply) {
    guard let player = players[id] else {
      reply.call(.success(false))
      return
    }
    player.captureFrame(reply)
  }

  func unload(_ id: Int64) throws {
    let player = try self.player(id)
    guard let unloaded = PlayerTeardown.step("unload", { player.unload() }) else { return }
    deferRelease { player.releaseUnloaded(unloaded) }
  }

  /// Gone for Dart at once; what AVFoundation takes long to let go of follows later (`deferRelease`).
  func dispose(_ id: Int64) {
    guard let player = players.removeValue(forKey: id) else { return }
    player.log("native player disposed", ["live": players.count])
    PlayerTeardown.step("retire") { player.retire() }
    var retired: NativePlayer? = player
    deferRelease {
      retired?.finishTeardown()
      PlayerTeardown.step("dealloc") { retired = nil }
    }
  }

  /// Releasing an item, a layer and a picture in picture controller took 0.04 to 0.30 s each on the phone, on the
  /// thread Flutter draws on, and a page pop disposes several at once: they wait out the page transition, then go
  /// one a frame.
  private static let releaseDelay: TimeInterval = 0.35
  private static let releaseGap: TimeInterval = 1.0 / 60
  private var releases: [(due: DispatchTime, run: @MainActor () -> Void)] = []
  private var releaseScheduled = false

  private func deferRelease(_ run: @escaping @MainActor () -> Void) {
    releases.append((due: .now() + Self.releaseDelay, run: run))
    scheduleRelease(notBefore: .now())
  }

  private func scheduleRelease(notBefore earliest: DispatchTime) {
    guard !releaseScheduled, let next = releases.first else { return }
    releaseScheduled = true
    DispatchQueue.main.asyncAfter(deadline: max(next.due, earliest)) { [weak self] in
      MainActor.assumeIsolated { self?.releaseNext() }
    }
  }

  private func releaseNext() {
    releaseScheduled = false
    guard !releases.isEmpty else { return }
    let run = releases.removeFirst().run
    run()
    scheduleRelease(notBefore: .now() + Self.releaseGap)
  }
}

/// Instruments' intervals for each step of letting a player go.
enum PlayerTeardown {
  static let log = OSLog(subsystem: Bundle.main.bundleIdentifier ?? "bilifast", category: "PlayerTeardown")

  static func step<T>(_ name: StaticString, _ body: () throws -> T) rethrows -> T {
    let id = OSSignpostID(log: log)
    os_signpost(.begin, log: log, name: name, signpostID: id)
    defer { os_signpost(.end, log: log, name: name, signpostID: id) }
    return try body()
  }
}

/// Carries a Pigeon reply, a plain closure, into a task on the main actor.
struct CaptureReply: @unchecked Sendable {
  let call: (Result<Bool, Error>) -> Void
}

/// One AVPlayer, reused by every part a page plays so the layer and picture in picture stay attached, and what it
/// reports to Dart. Every report is sent only when it changed.
///
/// `queue`'s hand-over runs a second player, prerolled at the second, started on the host time the first reaches it;
/// its own layer covers the video at that moment, the first stops, and the video's layer takes the second. A simulator
/// probe found no other way without a stall: AVQueuePlayer never loads its next item ahead (it stalled as a plain
/// replace does), and forwardPlaybackEndTime on a playing file item stops its picture almost at once.
@MainActor
final class NativePlayer {
  let id: Int64
  /// Replaced only by a hand-over.
  private(set) var player: AVPlayer
  let host: PlayerHostView
  private let events: PlayerEventApi
  private var timeObserver: Any?
  private var playerObservations: [NSKeyValueObservation] = []
  private var itemObservations: [NSKeyValueObservation] = []
  private var itemTokens: [NSObjectProtocol] = []
  private var item: AVPlayerItem?
  /// Bumped by every load, unload and dispose; callbacks of an older item do nothing.
  private var generation = 0
  /// Whether playback should run once the start seek lands; a pause during it wins.
  private var wantsPlay = false
  /// A stall [recoverStall] caught: reported as buffering, not paused, until it plays or the user acts.
  private var stallResuming = false
  /// The item's stall notice came while it still played: the stop after it is the stall's.
  private var stallNoticed = false
  private var ended = false
  private var failed = false
  /// The current item reached playing; a format failure after that is not a refusal at load.
  private var played = false
  /// Set by a load or a seek until playback starts; while set, a wait to minimize stalls ends as soon as
  /// `startAheadSeconds` are loaded (see `startIfBuffered`).
  private var starting = false
  /// Seeks AVPlayer has not finished: until they land, `.playing` is the old position's and must not end the start.
  private var pendingSeeks = 0
  private var status: NativePlayerStatus?
  private var reportedRate: Double?
  private var reportedDuration: Double?
  private var reportedSize: CGSize?
  private var reportedRanges: [NativeTimeRange]?
  private var lastControl: AVPlayer.TimeControlStatus = .paused
  /// Dart's setForwardBuffer, for the current item and every later load.
  private var forwardBuffer: TimeInterval = 30
  /// The lock screen's session while Dart has set it (NowPlaying).
  var nowPlaying: NowPlaying.Session?
  /// `queue`'s second player until its layer is the video's, or it has been dropped.
  private var pending: PendingHandOver?
  /// A `queue` asked for while a seek is in flight, run once every seek has landed.
  private var heldQueue: QueueRequest?
  /// Dart's last `queue` id, and the last one whose item became the player's: `cancelQueue` answers by them.
  private var latestQueueId: Int64?
  private var adoptedQueueId: Int64?
  /// The frames either side of a hand-over, until its gap is known and Dart has been told.
  private var measure: HandOverMeasure?
  private var handOverLink: CADisplayLink?
  /// Tells a stale hand-over deadline from the current one.
  private var handOverSerial = 0
  /// The current item's nominal frame rate, once loaded.
  private var frameRate: Double?
  private var frameRateAsked = false
  private var dropFloor = DropFloor()
  private var frameProbe: FrameProbe?
  private var frameProbeLink: CADisplayLink?
  /// The frame the probe took last, only with the trace: once taken, the output may not give it again, and a switch's
  /// held frame and the screenshot need it.
  private var probeTaken: (output: ObjectIdentifier, pts: Double, buffer: CVPixelBuffer)?
  /// The hand-over watch's answer on its latest tick, for the frame probe on an output the watch takes from. Only with
  /// the trace.
  private var lastWatched: (output: ObjectIdentifier, shownAt: CFTimeInterval, new: Bool)?
  private var backgroundToken: NSObjectProtocol?
  /// Only with BILIFAST_TRACE=1.
  private let trace: PlayerTrace?

  init(id: Int64, events: PlayerEventApi) {
    self.id = id
    self.events = events
    trace = PlaybackVariants.trace ? PlayerTrace(playerId: id, events: events) : nil
    player = AVPlayer()
    host = PlayerHostView()
    player.automaticallyWaitsToMinimizeStalling = true
    host.player = player
    host.onPiPActive = { [weak self] active in self?.pictureInPictureChanged(active) }
    host.onRestore = { [weak self] in self?.restoreRequested() ?? false }
    host.onLog = { [weak self] kind, fields in self?.log(kind, fields) }
    observePlayer()
    backgroundToken = NotificationCenter.default.addObserver(forName: UIApplication.didEnterBackgroundNotification,
                                                             object: nil, queue: .main) { [weak self] _ in
      MainActor.assumeIsolated { self?.enteredBackground() }
    }
    trace?.owner = self
    _ = trace?.serial(of: player)
  }

  func load(url: URL, headers: [String: String], startSeconds: Double, autoplay: Bool, holdFrame: Bool) {
    trace?.event("load", .ms(startSeconds), .flag(autoplay))
    // Taken while the old item is still the player's and before a hand-over is cut, whose layer may be what shows it.
    if holdFrame, let item, player.currentItem === item {
      trace?.call(player, "layer", .text("hold"))
      host.holdFrame(from: item, taken: trace?.lastFrame(of: item) ?? takenFrame(of: item))
    } else {
      host.releaseHeldFrame("load")
    }
    probeTaken = nil
    interruptHandOver()
    stopFrameProbe()
    waitOutStalls()
    generation += 1
    let current = generation
    detachItem()
    resetItemCounts()
    ended = false
    failed = false
    played = false
    starting = true
    pendingSeeks = 0
    wantsPlay = autoplay
    stallResuming = false
    stallNoticed = false
    reportedDuration = nil
    reportedSize = nil
    reportedRanges = nil
    let item = makeItem(url: url, headers: headers)
    nowPlaying?.attach(item)
    self.item = item
    observe(item, generation: current)
    trace?.call(player, "replace", .text(Self.mediaKind(of: item).rawValue))
    player.replaceCurrentItem(with: item)
    if !autoplay {
      // The replace keeps the rate: a load asked to stay paused played on, and its next queue was refused as paused.
      trace?.call(player, "pause")
      player.pause()
    }
    updateStatus()
    log("load", ["at": startSeconds, "play": autoplay, "background": NowPlaying.policyName(player)])
    if startSeconds > 0 {
      let start = CMTime(seconds: startSeconds, preferredTimescale: 600)
      // A reload mid-playback keeps the rate, so the new item can wait at 0 while this seek is in flight.
      pendingSeeks += 1
      trace?.call(player, "seek", .time(start), .ms(0), .ms(0))
      player.seek(to: start, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] finished in
        onMainActor {
          self?.trace?.landed("loadLanded", self?.player, finished: finished)
          self?.startSeekFinished(current)
        }
      }
    } else if autoplay {
      trace?.call(player, "play")
      player.play()
    }
  }

  private func makeItem(url: URL, headers: [String: String]) -> AVPlayerItem {
    var options: [String: Any] = [:]
    if !headers.isEmpty {
      // In direct mode the media playlists point at the CDN, which refuses requests without the Referer and
      // User-Agent. AVURLAssetHTTPHeaderFieldsKey is not in the public headers; AVFoundation honours it.
      options["AVURLAssetHTTPHeaderFieldsKey"] = headers
      if let agent = headers["User-Agent"] { options[AVURLAssetHTTPUserAgentKey] = agent }
    }
    let item = AVPlayerItem(asset: AVURLAsset(url: url, options: options))
    item.preferredForwardBufferDuration = forwardBuffer
    PlayerHostView.attachVideoOutput(to: item)
    return item
  }

  /// Wall time before the queued second at which the display link starts watching for it.
  static let handOverLead: TimeInterval = 0.3
  /// Unstarted this long after the lead (no display tick in the background, or a stall), the queue is dropped.
  static let handOverStartWait: TimeInterval = 0.15
  /// A second this close to the end of either item is refused: the old item would end there by itself.
  static let handOverEndMargin = 1.0
  /// After the second, how long the new item's first frame is waited for before the gap goes unmeasured.
  static let handOverWait: TimeInterval = 0.7
  /// The new player is started on the display tick whose frame is due within this of the second. Asked earlier, above
  /// 1× it ran early: its timebase is set at once to T − r·(H − now) and plays on from the prerolled second.
  static let handOverStartAhead: CFTimeInterval = 0.04
  /// Less than this before the second, a start is late: AVPlayer would begin past the prerolled second.
  static let handOverStartMin: CFTimeInterval = 0.01
  /// The tick whose frame is due this close to the second swaps the layers and stops the old player. Without that tick
  /// (gone to the background just then) a timer swaps as early: a few milliseconds' hole beats both players sounding.
  static let handOverSwapSlack: CFTimeInterval = 0.004
  /// A prerolled playlist standing this close to the second starts from where it stands (`startNext`): half a 60 fps
  /// frame.
  static let handOverStoodSlack = 0.008

  func queue(url: URL, headers: [String: String], atSeconds: Double, rate: Double, id queueId: Int64) {
    run(QueueRequest(url: url, headers: headers, seconds: atSeconds, rate: Float(rate), id: queueId))
  }

  func queueUnparsed(id queueId: Int64) {
    interruptHandOver()
    latestQueueId = queueId
    log("queue dropped", ["why": "badUrl", "id": queueId])
  }

  private func run(_ request: QueueRequest) {
    trace?.event("queue", .ms(request.seconds), .rate(request.rate))
    interruptHandOver()
    latestQueueId = request.id
    let atSeconds = request.seconds
    // The page seeks just before it queues: until the seek lands the playhead is the old one, so every check waits.
    if pendingSeeks > 0, item != nil {
      heldQueue = request
      log("queue held", ["at": atSeconds, "id": request.id])
      return
    }
    guard let from = item, player.currentItem === from, from.status == .readyToPlay, !failed, !ended else {
      return refuseQueue("idle", request)
    }
    guard wantsPlay, player.rate > 0 else { return refuseQueue("paused", request) }
    // The small window draws the video's layer, which takes the new player only after the swap.
    if host.pipBusy { return refuseQueue("pip", request) }
    // Inactive is often the way to the background, where the display link that starts the second player doesn't tick.
    if UIApplication.shared.applicationState != .active { return refuseQueue("background", request) }
    // AirPlay plays the player's item on the receiver: a second player would start on the phone.
    if player.isExternalPlaybackActive { return refuseQueue("external", request) }
    let now = from.currentTime().seconds
    let lead = Self.handOverLead * Double(player.rate)
    guard now.isFinite, atSeconds - now > lead else { return refuseQueue("late", request) }
    let duration = from.duration.seconds
    if duration.isFinite, atSeconds > duration - Self.handOverEndMargin { return refuseQueue("end", request) }

    let item = makeItem(url: request.url, headers: request.headers)
    let next = makeNextPlayer()
    let queued = PendingHandOver(item: item, from: from, next: next, request: request, armAt: atSeconds - lead)
    trace?.call(next, "replace", .text(Self.mediaKind(of: item).rawValue))
    next.replaceCurrentItem(with: item)
    trace?.call(next, "layer", .text("prepare"))
    host.prepareNext(next)
    pending = queued
    observeQueued(queued)
    queued.boundaryOwner = player
    let due = CMTime(seconds: queued.armAt, preferredTimescale: 600)
    queued.boundary = player.addBoundaryTimeObserver(forTimes: [NSValue(time: due)], queue: .main) { [weak self] in
      MainActor.assumeIsolated { self?.queuedDue() }
    }
    log("queue", ["at": atSeconds, "from": now, "rate": Double(player.rate), "by": "players", "id": request.id])
  }

  /// True when Dart's last queued item is already the player's, even if its HandedOver is still to be sent: the swap
  /// can come just before the cancel reaches it.
  func cancelQueue() -> Bool {
    interruptHandOver()
    return latestQueueId != nil && adoptedQueueId == latestQueueId
  }

  /// The page closed. The layer stays attached for the next load. Returns the generation `releaseUnloaded` empties
  /// the player for, once the page has gone (PlayerRegistry), or nil when it holds no item.
  func unload() -> Int? {
    interruptHandOver()
    stopFrameProbe()
    // An emptied player under a live picture in picture would leave a black window to close by hand.
    host.stopPiP()
    host.releaseHeldFrame("unload")
    probeTaken = nil
    generation += 1
    pendingSeeks = 0
    wantsPlay = false
    stallResuming = false
    stallNoticed = false
    // Detached first, so the pause doesn't report a status for the item being dropped.
    detachItem()
    trace?.call(player, "pause")
    player.pause()
    updateStatus()
    return player.currentItem == nil ? nil : generation
  }

  /// Without an item AVPlayer stops filling its forward buffer. A load since the unload has its own item to keep.
  func releaseUnloaded(_ unloaded: Int) {
    guard unloaded == generation, !retired, player.currentItem != nil else { return }
    trace?.call(player, "replace", .text("none"))
    PlayerTeardown.step("unload item release") { player.replaceCurrentItem(with: nil) }
  }

  func play() {
    wantsPlay = true
    ended = false
    guard item != nil else { return }
    if player.timeControlStatus != .playing { waitOutStalls() }
    trace?.call(player, "play")
    player.play()
    updateStatus()
  }

  func pause() {
    if let pending, !pending.tookOver {
      dropQueue("paused")
    } else if let held = heldQueue {
      heldQueue = nil
      refuseQueue("paused", held)
    } else {
      interruptHandOver()
    }
    stopFrameProbe()
    wantsPlay = false
    stallResuming = false
    stallNoticed = false
    trace?.call(player, "pause")
    player.pause()
    waitOutStalls()
    updateStatus()
  }

  func seek(seconds: Double, precise: Bool) {
    trace?.event("seek", .ms(seconds), .flag(precise))
    // A queue not yet taken over is held over the seek and checked again where it lands: past its second, it's late.
    let held: QueueRequest? = pending.flatMap { $0.tookOver ? nil : $0.request } ?? heldQueue
    interruptHandOver()
    guard item != nil else { return }
    if let held {
      heldQueue = held
      log("queue held", ["at": held.seconds, "id": held.id])
    }
    ended = false
    starting = true
    stallResuming = false
    stallNoticed = false
    pendingSeeks += 1
    let current = generation
    let target = CMTime(seconds: max(0, seconds), preferredTimescale: 600)
    // Bilibili's DASH has one keyframe per 5 s segment. Landing on the one that starts the target's segment
    // decodes at once from the segment the engine already fetched for the hint or the seek.
    let before = precise ? CMTime.zero : Self.keyframeTolerance
    waitOutStalls()
    trace?.call(player, "seek", .time(target), .time(before), .ms(0))
    player.seek(to: target, toleranceBefore: before, toleranceAfter: .zero) { [weak self] finished in
      onMainActor {
        self?.trace?.landed("landed", self?.player, finished: finished)
        self?.seekLanded(current)
      }
    }
    updateStatus()
  }

  func setRate(_ rate: Double) {
    trace?.event("rate", .rate(rate), .rate(player.rate))
    let value = Float(rate)
    trace?.call(player, "defaultRate", .rate(value))
    player.defaultRate = value
    if player.timeControlStatus == .playing {
      // The same rate again (after a hand-over that carried it) is no request at all.
      if player.rate != value {
        let from = Double(player.rate)
        let by = changeRatePlaying(to: value)
        let kind = item.map { Self.mediaKind(of: $0).rawValue } ?? "none"
        probeFrames("rate", rate: rate, fields: ["by": by, "from": from, "kind": kind])
      }
    } else if player.rate > 0 {
      trace?.call(player, "rate", .rate(value))
      player.rate = value
    }
    reportRate(rate)
  }

  /// Setting `rate` is a new play request: waiting to minimize stalls, AVPlayer holds the picture while it judges the
  /// buffer at the new rate, a hitch on every hold to 2× and every release. playImmediately(atRate:) skips the judging
  /// but still anchors the current second at a host time a little ahead, and the clock stands until then: about 33 ms
  /// on every change (frame probe, phone). Anchored at the host time of the call, it runs on from where it is: on the
  /// 3× file only, smooth there every time. On a 4K playlist the anchored clock stood about 1.25 s (phone).
  private func changeRatePlaying(to value: Float) -> String {
    guard let item, player.currentItem === item, Self.mediaKind(of: item) == .file,
          anchorsRate(of: item, to: value) else {
      trace?.call(player, "playImmediately", .rate(value))
      player.playImmediately(atRate: value)
      return "immediate"
    }
    // setRate(_:time:atHostTime:) raises on a player that waits to minimize stalls. Off from here to the next pause,
    // seek or load, as after a hand-over (waitOutStalls); a stall meanwhile is recoverStall's.
    if player.automaticallyWaitsToMinimizeStalling {
      trace?.call(player, "waits", .flag(false))
      player.automaticallyWaitsToMinimizeStalling = false
    }
    // An invalid item time keeps the current one. A valid one is the time to start from, taken with zero tolerance
    // like a precise seek, which would decode again from the keyframe before it. The host time is now, not ahead as a
    // hand-over's: AVPlayer starts the new rate at once from wherever that anchor puts it, behind or past the playhead.
    let now = CMClockGetTime(CMClockGetHostTimeClock())
    trace?.call(player, "setRate", .rate(value), .null, .host(now.seconds))
    player.setRate(value, time: .invalid, atHostTime: now)
    return "anchor"
  }

  /// Not across a rate the item plays only the keyframes of (an HLS item above 2×): that change of mode is no clock
  /// to carry on. Nor under AirPlay, where the host time is the phone's and the picture the receiver's.
  private func anchorsRate(of item: AVPlayerItem, to value: Float) -> Bool {
    let low = min(value, player.rate)
    let high = max(value, player.rate)
    guard low > 0, player.status == .readyToPlay, item.status == .readyToPlay, !player.isExternalPlaybackActive else {
      return false
    }
    return (high <= 2 || item.canPlayFastForward) && (low >= 1 || item.canPlaySlowForward)
  }

  /// The engine's two kinds of address: its playlists end in .m3u8, its 3× file in .mp4.
  private enum MediaKind: String {
    case playlist, file, other
  }

  private static func mediaKind(of item: AVPlayerItem) -> MediaKind {
    guard let url = (item.asset as? AVURLAsset)?.url else { return .other }
    switch url.pathExtension.lowercased() {
    case "m3u8": return .playlist
    case "mp4": return .file
    default: return .other
    }
  }

  func setMuted(_ muted: Bool) {
    player.isMuted = muted
    pending?.next.isMuted = muted
  }

  func setFit(_ fit: NativeFit) {
    switch fit {
    case .fit: host.fit = .fit
    case .fill: host.fit = .fill
    case .stretch: host.fit = .stretch
    case .ratio16x9: host.fit = .ratio16x9
    case .ratio4x3: host.fit = .ratio4x3
    }
  }

  func setMirrored(_ mirrored: Bool) {
    host.mirrored = mirrored
  }

  func setForwardBuffer(_ seconds: Double) {
    // 0 means "automatic" to AVFoundation, not "none".
    forwardBuffer = max(seconds, 0.1)
    item?.preferredForwardBufferDuration = forwardBuffer
    pending?.item.preferredForwardBufferDuration = forwardBuffer
  }

  func startPiP() {
    // Between an unload and its deferred release the old item can still make picture in picture possible; the window
    // it opened would go black when the release lands.
    guard item != nil else { return }
    host.startPiP()
  }

  func stopPiP() {
    host.stopPiP()
  }

  func setAutoPiP(_ enabled: Bool) {
    host.autoPiP = enabled
  }

  func captureFrame(_ reply: CaptureReply) {
    guard let item, let image = FrameCapture.capture(from: item) ?? Self.image(of: takenFrame(of: item)) else {
      log("no frame to capture", [:])
      reply.call(.success(false))
      return
    }
    Task {
      let result = await FrameCapture.saveToPhotos(image)
      switch result {
      case .saved:
        reply.call(.success(true))
      case .refused(let status):
        self.log("photos access refused", ["status": status])
        reply.call(.success(false))
      case .failed(let error):
        self.log("saving the screenshot failed", ["error": error])
        reply.call(.success(false))
      }
    }
  }

  /// Disposed, the player says nothing more to Dart and stops at once; `finishTeardown` lets go of the rest later.
  func retire() {
    PlayerTeardown.step("now playing off") { NowPlaying.set(self, info: nil) }
    retired = true
    interruptHandOver()
    stopFrameProbe()
    probeTaken = nil
    if let backgroundToken { NotificationCenter.default.removeObserver(backgroundToken) }
    backgroundToken = nil
    generation += 1
    pendingSeeks = 0
    wantsPlay = false
    stallResuming = false
    stallNoticed = false
    PlayerTeardown.step("observers off") {
      unobservePlayer()
      detachItem()
    }
    trace?.call(player, "pause")
    PlayerTeardown.step("pause") { player.pause() }
    host.retire()
    trace?.retire()
  }

  func finishTeardown() {
    PlayerTeardown.step("item release") { player.replaceCurrentItem(with: nil) }
    host.finishTeardown()
  }

  /// Nil once retired: main-queue blocks KVO posted before then, and the interruption's weak owner, can still run
  /// while the player waits for its release.
  private var live: PlayerEventApi? { retired ? nil : events }
  private var retired = false

  func log(_ kind: String, _ fields: [String: Any]) {
    live?.onLog(playerId: id, kind: kind, fields: fields.mapValues { Optional($0) }, completion: ignoreReply)
  }

  func sendHandedOver(id queueId: Int64, seconds: Double, gapMs: Double) {
    live?.onHandedOver(playerId: id, queueId: queueId, seconds: seconds, gapMs: gapMs, completion: ignoreReply)
  }

  func sendQueueDropped(id queueId: Int64, _ why: String) {
    live?.onQueueDropped(playerId: id, queueId: queueId, why: why, completion: ignoreReply)
  }

  func sendRemoteCommand(_ command: NativeRemoteCommand, seconds: Double?) {
    live?.onRemoteCommand(playerId: id, command: command, seconds: seconds, completion: ignoreReply)
  }

  func sendInterruption(began: Bool, shouldResume: Bool) {
    live?.onInterruption(playerId: id, began: began, shouldResume: shouldResume, completion: ignoreReply)
  }

  private func observePlayer() {
    timeObserver = player.addPeriodicTimeObserver(forInterval: CMTime(seconds: 0.1, preferredTimescale: 600),
                                                  queue: .main) { [weak self] time in
      MainActor.assumeIsolated { self?.tick(time) }
    }
    playerObservations = [
      player.observe(\.timeControlStatus, options: [.new]) { [weak self] _, _ in
        onMainActor {
          self?.recoverStall(notified: false)
          self?.controlChanged()
          self?.updateStatus()
          self?.startIfBuffered()
          self?.nowPlaying?.refreshPlayback()
        }
      },
      player.observe(\.rate, options: [.new]) { [weak self] _, _ in
        onMainActor {
          // Before the status: the rate falls to 0 before timeControlStatus is observed, and a stall's stop must not
          // reach Dart as a pause first.
          self?.recoverStall(notified: false)
          self?.rateChanged()
          self?.nowPlaying?.refreshPlayback()
        }
      },
      // At the start of an item the wait often begins as `.evaluatingBufferingRate` and changes reason while
      // `timeControlStatus` stays the same.
      player.observe(\.reasonForWaitingToPlay, options: [.new]) { [weak self] _, _ in
        onMainActor { self?.startIfBuffered() }
      },
    ]
  }

  private func unobservePlayer() {
    if let timeObserver { player.removeTimeObserver(timeObserver) }
    timeObserver = nil
    playerObservations.forEach { $0.invalidate() }
    playerObservations = []
  }

  /// `initial` for an item already under way (a hand-over's), whose status may have settled before it is observed.
  private func observe(_ item: AVPlayerItem, generation current: Int, initial: Bool = false) {
    itemObservations = [
      item.observe(\.status, options: initial ? [.initial, .new] : [.new]) { [weak self] item, _ in
        guard item.status == .failed else {
          onMainActor { self?.itemChanged(current) }
          return
        }
        let failure = NativePlayer.failure(item.error, log: NativePlayer.logEntries(item))
        onMainActor { self?.itemFailed(failure, generation: current) }
      },
      item.observe(\.duration, options: [.new]) { [weak self] _, _ in
        onMainActor { self?.reportDuration(current) }
      },
      item.observe(\.loadedTimeRanges, options: [.new]) { [weak self] _, _ in
        onMainActor {
          self?.reportBuffered(current)
          self?.startIfBuffered()
        }
      },
      item.observe(\.presentationSize, options: [.new]) { [weak self] _, _ in
        onMainActor { self?.reportSize(current) }
      },
    ]
    let center = NotificationCenter.default
    itemTokens = [
      center.addObserver(forName: AVPlayerItem.didPlayToEndTimeNotification, object: item, queue: .main) { [weak self] _ in
        MainActor.assumeIsolated { self?.playedToEnd(current) }
      },
      center.addObserver(forName: AVPlayerItem.failedToPlayToEndTimeNotification, object: item, queue: .main) { [weak self] note in
        let error = note.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? Error
        let failure = NativePlayer.failure(error, log: NativePlayer.logEntries(item))
        MainActor.assumeIsolated { self?.itemFailed(failure, generation: current) }
      },
      center.addObserver(forName: AVPlayerItem.playbackStalledNotification, object: item, queue: .main) { [weak self] _ in
        MainActor.assumeIsolated {
          guard current == self?.generation else { return }
          self?.recoverStall(notified: true)
        }
      },
      center.addObserver(forName: AVPlayerItem.newAccessLogEntryNotification, object: item, queue: .main) { [weak self] _ in
        MainActor.assumeIsolated { self?.accessLogged(current) }
      },
      center.addObserver(forName: AVPlayerItem.newErrorLogEntryNotification, object: item, queue: .main) { [weak self] _ in
        MainActor.assumeIsolated { self?.errorLogged(current) }
      },
    ]
  }

  private func detachItem() {
    itemObservations.forEach { $0.invalidate() }
    itemObservations = []
    itemTokens.forEach { NotificationCenter.default.removeObserver($0) }
    itemTokens = []
    item = nil
  }

  private func seekLanded(_ current: Int) {
    guard current == generation else { return }
    nowPlaying?.seekLanded()
    pendingSeeks = max(0, pendingSeeks - 1)
    if pendingSeeks == 0 { probeFrames("seek") }
    startIfBuffered()
    runHeldQueue()
  }

  private func startSeekFinished(_ current: Int) {
    guard current == generation else { return }
    pendingSeeks = max(0, pendingSeeks - 1)
    defer { runHeldQueue() }
    guard wantsPlay else { return }
    trace?.call(player, "play")
    player.play()
    updateStatus()
    startIfBuffered()
  }

  private func runHeldQueue() {
    guard pendingSeeks == 0, let held = heldQueue else { return }
    heldQueue = nil
    run(held)
  }

  /// What a start or seek needs loaded before it plays. AVPlayer's own rule waits for more after a slow first
  /// segment: phone logs had it holding up to 7.7 s with the first segments of both tracks already in, while the
  /// engine keeps fetching ahead much faster than playback.
  static let startAheadSeconds = 3.0
  static let keyframeTolerance = CMTime(seconds: 6, preferredTimescale: 600)

  private func startIfBuffered() {
    guard starting, let item, player.currentItem === item, item.status == .readyToPlay else { return }
    if player.timeControlStatus == .playing {
      if pendingSeeks == 0 { starting = false }
      return
    }
    // Until the seek lands, currentTime is the old position, already loaded: judged there, the start ended at once
    // and AVPlayer's own rule decided at the new one, waiting up to 17 s on a cold CDN (phone).
    guard pendingSeeks == 0 else { return }
    let reason = player.reasonForWaitingToPlay
    guard wantsPlay, player.timeControlStatus == .waitingToPlayAtSpecifiedRate,
          reason == .toMinimizeStalls || reason == .evaluatingBufferingRate else { return }
    let now = item.currentTime().seconds
    let duration = item.duration.seconds
    guard now.isFinite else { return }
    let loadedEnd = item.loadedTimeRanges.map(\.timeRangeValue)
      .first { $0.start.seconds <= now + 0.1 && $0.end.seconds > now }?.end.seconds ?? now
    let rate = player.defaultRate > 0 ? player.defaultRate : 1
    // The seconds are the video's: at 3× three of them last one, and a seek there stalled three times in 4 s (phone).
    // AVPlayer loads little past the forward buffer, so asking for more would leave the start to its own rule.
    let ahead = min(Self.startAheadSeconds * max(1, Double(rate)), max(Self.startAheadSeconds, forwardBuffer - 1))
    let needed = duration.isFinite ? min(now + ahead, duration - 0.1) : now + ahead
    guard loadedEnd >= needed else { return }
    starting = false
    log("start without waiting", ["at": now, "ahead": loadedEnd - now, "rate": Double(rate),
                                  "reason": reason?.rawValue ?? ""])
    trace?.call(player, "playImmediately", .rate(rate))
    player.playImmediately(atRate: rate)
  }

  /// The phone log's proof of what stopped a video away from the screen: Dart (`wantsPlay` false), a stall, or iOS.
  private func controlChanged() {
    let control = player.timeControlStatus
    let leftPlaying = lastControl == .playing && control != .playing
    lastControl = control
    let state = UIApplication.shared.applicationState
    guard leftPlaying, state != .active else { return }
    var fields: [String: Any] = [
      "to": control == .paused ? "paused" : "waiting",
      "app": state == .background ? "background" : "inactive",
      "wantsPlay": wantsPlay,
      "pip": host.pip?.isPictureInPictureActive ?? false,
      "policy": NowPlaying.policyName(player),
    ]
    if let reason = player.reasonForWaitingToPlay { fields["reason"] = reason.rawValue }
    log("stopped playing off screen", fields)
  }

  private func tick(_ time: CMTime) {
    guard item != nil, player.currentItem === item else { return }
    let seconds = time.seconds.isFinite ? time.seconds : 0
    // A boundary observer can miss a time crossed just after it is added; unarmed, the old item would play on past
    // the second with Dart still waiting.
    if let queued = pending, !queued.armed, seconds >= queued.armAt { queuedDue() }
    countDropFloor()
    // The rate the playhead moves at while playing; paused, the rate playback resumes at.
    let rate = player.rate > 0 ? player.rate : player.defaultRate
    live?.onPosition(playerId: id, seconds: seconds, rate: Double(rate), completion: ignoreReply)
  }

  private func itemChanged(_ current: Int) {
    guard current == generation else { return }
    // Above 2× the HLS items can't fast-forward (keyframes only) and the plain file can: the log says which is loaded.
    if let item, item.status == .readyToPlay {
      log("item ready", ["canPlayFastForward": item.canPlayFastForward])
      loadFrameRate(of: item)
    }
    updateStatus()
    reportDuration(current)
    // A live stream's duration stays indefinite, so no duration change brings the lock screen its live mark.
    nowPlaying?.refreshPlayback()
  }

  private func playedToEnd(_ current: Int) {
    guard current == generation else { return }
    ended = true
    updateStatus()
  }

  private func rateChanged() {
    let rate = Double(player.rate)
    if rate > 0 { reportRate(rate) }
    updateStatus()
  }

  private func updateStatus() {
    let next: NativePlayerStatus
    if let item, player.currentItem === item {
      if failed {
        next = .idle
      } else if item.status != .readyToPlay {
        next = .loading
      } else if ended {
        next = .ended
      } else {
        switch player.timeControlStatus {
        case .playing: next = .playing
        case .waitingToPlayAtSpecifiedRate:
          // Waiting again, a later stop is iOS's (an interruption, the background, PiP), not the stall's.
          stallResuming = false
          next = .buffering
        case .paused: next = stallResuming || stalledStop(item) ? .buffering : .paused
        @unknown default: next = .paused
        }
      }
    } else {
      next = .idle
    }
    if next == .playing {
      played = true
      stallResuming = false
    }
    guard next != status else { return }
    status = next
    live?.onStatus(playerId: id, status: next, completion: ignoreReply)
  }

  private func reportRate(_ rate: Double) {
    guard rate != reportedRate else { return }
    reportedRate = rate
    live?.onRate(playerId: id, rate: rate, completion: ignoreReply)
  }

  private func reportDuration(_ current: Int) {
    guard current == generation, let item else { return }
    let seconds = item.duration.seconds
    guard seconds.isFinite, seconds > 0, seconds != reportedDuration else { return }
    reportedDuration = seconds
    nowPlaying?.refreshPlayback()
    live?.onDuration(playerId: id, seconds: seconds, completion: ignoreReply)
  }

  private func reportBuffered(_ current: Int) {
    guard current == generation, let item else { return }
    let ranges = item.loadedTimeRanges.map(\.timeRangeValue).compactMap { range -> NativeTimeRange? in
      let start = range.start.seconds
      let end = range.end.seconds
      guard start.isFinite, end.isFinite else { return nil }
      return NativeTimeRange(start: start, end: end)
    }
    guard ranges != reportedRanges else { return }
    reportedRanges = ranges
    live?.onBuffered(playerId: id, ranges: ranges, completion: ignoreReply)
  }

  private func reportSize(_ current: Int) {
    guard current == generation, let item else { return }
    let size = item.presentationSize
    guard size.width > 0, size.height > 0, size != reportedSize else { return }
    reportedSize = size
    live?.onSize(playerId: id, width: Int64(size.width.rounded()), height: Int64(size.height.rounded()),
                 completion: ignoreReply)
  }

  private func itemFailed(_ failure: ItemFailure, generation current: Int) {
    guard current == generation, !failed else { return }
    if let pending, !pending.tookOver { dropQueue("failed") }
    failed = true
    var fields: [String: Any] = ["kind": failure.kind.rawValue, "played": played, "error": failure.description,
                                 "chain": failure.chain]
    if let domain = failure.domain { fields["domain"] = domain }
    if let code = failure.code { fields["code"] = code }
    log("item failed", fields)
    let message = failure.kind == .network ? "网络连接失败，请检查网络后重试" : "播放失败，请稍后重试"
    live?.onFailure(playerId: id, message: message, domain: failure.domain, code: failure.code.map { Int64($0) },
                    formatRejected: failure.kind == .format, completion: ignoreReply)
    updateStatus()
  }

  private func accessLogged(_ current: Int) {
    guard current == generation, let events = item?.accessLog()?.events, let event = events.last else { return }
    if events.count != dropFloor.events {
      dropFloor.events = events.count
      dropFloor.event = 0
    }
    var fields: [String: Any] = ["stalls": event.numberOfStalls, "bytes": event.numberOfBytesTransferred,
                                 "droppedFrames": event.numberOfDroppedVideoFrames]
    if frameRate != nil { fields["expectedDrops"] = dropFloor.event.rounded() }
    // Negative or NaN while AVFoundation doesn't know them.
    if event.indicatedBitrate.isFinite, event.indicatedBitrate >= 0 { fields["indicatedBitrate"] = event.indicatedBitrate.rounded() }
    if event.observedBitrate.isFinite, event.observedBitrate >= 0 { fields["observedBitrate"] = event.observedBitrate.rounded() }
    if event.transferDuration.isFinite { fields["transferMs"] = (event.transferDuration * 1000).rounded() }
    log("access log", fields)
  }

  private func errorLogged(_ current: Int) {
    guard current == generation, let event = item?.errorLog()?.events.last else { return }
    log("error log", ["status": event.errorStatusCode, "domain": event.errorDomain,
                      "comment": event.errorComment ?? "", "uri": NativePlayer.withoutQuery(event.uri)])
  }

  private func pictureInPictureChanged(_ active: Bool) {
    // The small window draws only the video's layer: a hand-over not swapped yet is dropped, a swapped one gives the
    // video's layer the new player now.
    if active, let queued = pending {
      if queued.tookOver { finishSecondPlayer(queued) } else { dropQueue("pip") }
    }
    live?.onPictureInPicture(playerId: id, active: active, completion: ignoreReply)
  }

  /// Set while Dart keeps this player's closed page for the small window (PipKeeper).
  var restorable = false

  /// Without a kept page an off-screen restore ends at once instead of AVKit waiting 3 s; with one, the restore waits
  /// for the page Dart pushes back. A view still on screen completes the restore by itself (PlayerHostView).
  private func restoreRequested() -> Bool {
    live?.onPictureInPictureRestore(playerId: id, completion: ignoreReply)
    return restorable
  }

  /// No display tick in the background: a hand-over not swapped yet could only start late or run out its deadline, a
  /// swapped one finishes at once, and a frame probe would count the time away as stopped.
  private func enteredBackground() {
    stopFrameProbe()
    if let queued = pending {
      if queued.tookOver { finishSecondPlayer(queued) } else { dropQueue("background") }
    } else if let held = heldQueue {
      heldQueue = nil
      refuseQueue("background", held)
    }
  }

  private func refuseQueue(_ why: String, _ request: QueueRequest) {
    log("queue dropped", ["why": why, "at": request.seconds, "id": request.id])
    sendQueueDropped(id: request.id, why)
  }

  private func makeNextPlayer() -> AVPlayer {
    let next = AVPlayer()
    // setRate(_:time:atHostTime:) raises on a player that waits to minimize stalls; back on from its first pause, seek
    // or load after it has taken over (waitOutStalls).
    trace?.call(next, "waits", .flag(false))
    next.automaticallyWaitsToMinimizeStalling = false
    next.isMuted = player.isMuted
    next.defaultRate = player.defaultRate
    next.audiovisualBackgroundPlaybackPolicy = player.audiovisualBackgroundPlaybackPolicy
    return next
  }

  private func observeQueued(_ queued: PendingHandOver) {
    queued.observations = [
      queued.item.observe(\.status, options: [.initial, .new]) { [weak self, weak queued] item, _ in
        let failure = item.status == .failed ? NativePlayer.failure(item.error, log: NativePlayer.logEntries(item)) : nil
        onMainActor { self?.queuedStatusChanged(queued, failure: failure) }
      },
      // preroll(atRate:) raises on a player that isn't ready, so the seek before it waits for the player too.
      queued.next.observe(\.status, options: [.new]) { [weak self, weak queued] _, _ in
        onMainActor { self?.queuedStatusChanged(queued, failure: nil) }
      },
    ]
  }

  /// Once the second player and its item are both ready: the precise seek to the second, then the preroll.
  private func queuedStatusChanged(_ queued: PendingHandOver?, failure: ItemFailure?) {
    guard let queued, queued === pending, !queued.scheduled else { return }
    if let failure {
      log("queued item failed", ["kind": failure.kind.rawValue, "error": failure.description, "chain": failure.chain])
      dropQueue("failed")
      return
    }
    let item = queued.item
    let next = queued.next
    if next.status == .failed {
      let failure = NativePlayer.failure(next.error, log: [])
      log("queued player failed", ["error": failure.description, "chain": failure.chain])
      dropQueue("failed")
      return
    }
    guard item.status == .readyToPlay, next.status == .readyToPlay, !queued.seekAsked else { return }
    let duration = item.duration.seconds
    if duration.isFinite, queued.seconds > duration - Self.handOverEndMargin {
      dropQueue("end")
      return
    }
    let now = queued.from.currentTime().seconds
    log("queued item ready", ["ahead": queued.seconds - now, "at": item.currentTime().seconds,
                              "canPlayFastForward": item.canPlayFastForward])
    loadVideoFacts(queued)
    queued.seekAsked = true
    trace?.call(next, "seek", .time(queued.at), .ms(0), .ms(0))
    next.seek(to: queued.at, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self, weak queued] finished in
      onMainActor {
        self?.trace?.landed("nextLanded", queued?.next, finished: finished)
        self?.queuedSeekLanded(queued, finished: finished)
      }
    }
  }

  private func queuedSeekLanded(_ queued: PendingHandOver?, finished: Bool) {
    guard let queued, queued === pending, !queued.scheduled else { return }
    // Unlanded, it is never prerolled and its start tick drops it.
    guard finished else { return }
    queued.seekLanded = true
    let next = queued.next
    guard next.status == .readyToPlay, next.rate == 0 else { return }
    let target = queued.request.rate > 0 ? queued.request.rate : (player.rate > 0 ? player.rate : player.defaultRate)
    trace?.call(next, "preroll", .rate(target))
    next.preroll(atRate: target) { [weak self, weak queued] finished in
      onMainActor {
        self?.trace?.call(queued?.next, "prerollDone", .flag(finished))
        self?.queuedPrerolled(queued, finished: finished)
      }
    }
  }

  private func queuedPrerolled(_ queued: PendingHandOver?, finished: Bool) {
    guard let queued, queued === pending, !queued.scheduled else { return }
    queued.prerolled = finished
    log("queued item prerolled", ["finished": finished, "ahead": queued.seconds - queued.from.currentTime().seconds,
                                  "prerollMs": Self.tenth((CACurrentMediaTime() - queued.queuedAt) * 1000),
                                  "id": queued.request.id])
  }

  /// The queued item's frame rate, and both items' transfer functions for the hand-over line: a jump from PQ or HLG to
  /// BT.709 there is a jump from HDR to SDR on screen.
  private func loadVideoFacts(_ queued: PendingHandOver) {
    let item = queued.item
    let from = queued.from
    Task { [weak self, weak queued] in
      let fps = await Self.nominalFrameRate(of: item)
      let transfer = await Self.transferFunction(of: item)
      let oldTransfer = await Self.transferFunction(of: from)
      queued?.fps = fps
      queued?.transfer = transfer
      queued?.oldTransfer = oldTransfer
      guard let self else { return }
      if self.measure?.newItem === item {
        self.measure?.transfer = transfer
        self.measure?.oldTransfer = oldTransfer
      }
      if self.item === item, self.frameRate == nil { self.frameRate = fps }
    }
  }

  /// The lead before the queued second: the display link watches for the tick to start the new player on.
  private func queuedDue() {
    guard let queued = pending, !queued.armed else { return }
    trace?.event("due", .ms(queued.seconds))
    if host.pipBusy {
      dropQueue("pip")
      return
    }
    queued.armed = true
    measure = HandOverMeasure(queued)
    // An earlier hand-over's deadline must not end this one's measure.
    handOverSerial += 1
    startLink()
    // The link doesn't tick in the background: unstarted by just after the second, the old item plays on alone.
    DispatchQueue.main.asyncAfter(deadline: .now() + Self.handOverLead + Self.handOverStartWait) {
      [weak self, weak queued] in
      MainActor.assumeIsolated {
        guard let self, let queued, queued === self.pending, !queued.scheduled else { return }
        self.notReady(queued, by: "deadline")
      }
    }
  }

  private func notReady(_ queued: PendingHandOver, by: String) {
    log("queue not ready", ["status": queued.item.status.rawValue, "seekLanded": queued.seekLanded,
                            "prerolled": queued.prerolled, "loaded": Self.loaded(queued.item, at: queued.seconds),
                            "by": by])
    dropQueue("notReady")
  }

  /// Each display frame from the lead: the start on the tick just before the second, the swap on the tick at it, then
  /// the wait for the video's layer to show the new player under the covering one.
  private func stepHandOver(_ queued: PendingHandOver, shownAt: CFTimeInterval) {
    guard queued.armed else { return }
    if !queued.scheduled {
      // Stalled, the old item's clock stands and there is no host time to aim at yet.
      guard let due = Self.hostTime(of: queued.from, reaching: queued.seconds),
            shownAt >= due - Self.handOverStartAhead else { return }
      startNext(queued, at: due)
      guard queued === pending, queued.scheduled else { return }
    }
    if !queued.tookOver {
      guard shownAt >= queued.startHost - Self.handOverSwapSlack else { return }
      swap(queued)
    } else if host.nextShown {
      finishSecondPlayer(queued)
    }
  }

  /// The new player is told to start at the second on the host time the old item reaches it. The old plays on
  /// untouched until the swap: a stop scheduled on it with setRate(0, time:atHostTime:) stopped it at once.
  private func startNext(_ queued: PendingHandOver, at due: CFTimeInterval) {
    trace?.event("start", .host(due), .rate(queued.request.rate))
    guard queued.prerolled else { return notReady(queued, by: "tick") }
    if host.pipBusy { return dropQueue("pip") }
    if player.isExternalPlaybackActive { return dropQueue("external") }
    guard player.rate > 0 else { return dropQueue("paused") }
    let rate = queued.request.rate > 0 ? queued.request.rate : player.rate
    guard due - CACurrentMediaTime() >= Self.handOverStartMin else { return dropQueue("late") }
    queued.scheduled = true
    queued.startHost = due
    trace?.call(queued.next, "defaultRate", .rate(rate))
    queued.next.defaultRate = rate
    stopObservingQueued(queued)
    measure?.noteStart(rate: rate, due: due)
    // A valid item time is a seek to it with zero tolerance, even to where the item already stands. With one, a
    // playlist's first frames came 40–90 ms late though primed and its clock exact (phone), a file's within a tick.
    // The precise seek and the preroll already stand a playlist at the second, so it starts from where it is.
    let stood = queued.item.currentTime().seconds
    let fromCurrent = Self.mediaKind(of: queued.item) == .playlist
      && abs(stood - queued.seconds) < Self.handOverStoodSlack
    measure?.startTime = fromCurrent ? "current" : "second"
    let startTime = fromCurrent ? CMTime.invalid : queued.at
    trace?.call(queued.next, "setRate", .rate(rate), .time(startTime), .host(due))
    queued.next.setRate(rate, time: startTime, atHostTime: CMTime(seconds: due, preferredTimescale: 1_000_000_000))
    measure?.setMs = Self.startMs(of: queued.item, at: CACurrentMediaTime(), seconds: queued.seconds)
    measure?.newFrom = due
    measure?.deadline = due + Self.handOverWait
    handOverSerial += 1
    let serial = handOverSerial
    // The link stops in the background and under picture in picture's own window: the deadline ends the wait anyway.
    DispatchQueue.main.asyncAfter(deadline: .now() + max(0, due - CACurrentMediaTime()) + Self.handOverWait) {
      [weak self] in
      MainActor.assumeIsolated { self?.handOverDeadline(serial) }
    }
    DispatchQueue.main.asyncAfter(deadline: .now() + max(0, due - CACurrentMediaTime() - Self.handOverSwapSlack)) {
      [weak self, weak queued] in
      MainActor.assumeIsolated {
        guard let self, let queued, queued === self.pending, !queued.tookOver else { return }
        self.swap(queued)
      }
    }
  }

  /// At the second: the new player's layer covers the video and the old player stops, so their sounds never overlap,
  /// and from here on the new player is this player's.
  private func swap(_ queued: PendingHandOver) {
    // Its status observers went when its start was set, so a failure since then is seen only here; the old player,
    // not paused yet, plays on.
    if queued.item.status == .failed || queued.next.status == .failed {
      let failure = queued.item.status == .failed
        ? NativePlayer.failure(queued.item.error, log: NativePlayer.logEntries(queued.item)) : nil
      log("queued item failed", ["kind": failure?.kind.rawValue ?? "player", "error": failure?.description ?? "",
                                 "chain": failure?.chain ?? "", "at": "swap"])
      dropQueue("failed")
      if wantsPlay, player.rate == 0 {
        trace?.call(player, "play")
        player.play()
      }
      return
    }
    let old = player
    // Unobserved first: the old player's pause is no pause for Dart.
    unobservePlayer()
    trace?.call(old, "pause")
    old.pause()
    let next = queued.next
    trace?.call(next, "layer", .text("raise"))
    var committed: (() -> Void)?
    if let trace { committed = { [weak trace] in trace?.call(next, "raiseDone") } }
    host.raiseNext(next, committed: committed)
    queued.tookOver = true
    queued.oldPlayer = old
    next.audiovisualBackgroundPlaybackPolicy = old.audiovisualBackgroundPlaybackPolicy
    player = next
    observePlayer()
    lastControl = next.timeControlStatus
    nowPlaying?.handOver(to: next)
    adoptedQueueId = queued.request.id
    if let played = Self.playedTotals(queued.from) {
      measure?.oldDropped = played.dropped
      measure?.oldStalls = played.stalls
    }
    if frameRate != nil { measure?.oldExpectedDrops = dropFloor.total.rounded() }
    adopt(queued.item)
    if let fps = queued.fps { frameRate = fps }
    measure?.adopted = true
    reportHandOver()
    probeFrames("swap")
  }

  /// Every report from here on is `new`'s, as after a load, without the load's reset: it is already playing.
  private func adopt(_ new: AVPlayerItem) {
    generation += 1
    let current = generation
    detachItem()
    resetItemCounts()
    probeTaken = nil
    item = new
    ended = false
    failed = false
    starting = false
    pendingSeeks = 0
    // The old item's stall notice says nothing of the new one's stops (`stalledStop`).
    stallNoticed = false
    observe(new, generation: current, initial: true)
    updateStatus()
    reportDuration(current)
    reportSize(current)
    reportBuffered(current)
    nowPlaying?.refreshPlayback()
  }

  /// A hand-over not swapped yet is undone, even one whose start is scheduled: the second player stops and goes, and
  /// the old one, never touched, plays on.
  private func dropQueue(_ why: String?) {
    guard let queued = pending, !queued.tookOver else { return }
    pending = nil
    stopObservingQueued(queued)
    if measure?.adopted == false { measure = nil }
    trace?.call(queued.next, "pause")
    queued.next.pause()
    trace?.call(queued.next, "layer", .text("drop"))
    host.dropNext()
    Self.retireLater(queued.next, trace: trace)
    Self.releaseLater(queued.item)
    stopLinkIfIdle()
    guard let why else { return }
    log("queue dropped", ["why": why, "at": queued.seconds, "id": queued.request.id])
    sendQueueDropped(id: queued.request.id, why)
  }

  /// A load, unload, seek, pause, dispose or new queue: a hand-over not swapped yet (or held over a seek) is dropped
  /// without a word, a swapped one finishes at once, and one still measuring is told now.
  private func interruptHandOver() {
    heldQueue = nil
    if let queued = pending, queued.tookOver { finishSecondPlayer(queued) }
    dropQueue(nil)
    if measure?.adopted == true {
      measureFinished("cut")
    } else {
      measure = nil
    }
    stopLinkIfIdle()
  }

  private func stopObservingQueued(_ queued: PendingHandOver) {
    queued.observations.forEach { $0.invalidate() }
    queued.observations = []
    if let boundary = queued.boundary { queued.boundaryOwner?.removeTimeObserver(boundary) }
    queued.boundary = nil
    queued.boundaryOwner = nil
  }

  /// The hand-over is over: the old player goes. The covering layer leaves once the video's layer shows the new player,
  /// at once if it already does.
  private func finishSecondPlayer(_ queued: PendingHandOver) {
    guard pending === queued, queued.tookOver else { return }
    pending = nil
    trace?.call(player, "layer", .text("release"))
    host.releaseNext()
    if let old = queued.oldPlayer {
      trace?.call(old, "pause")
      old.pause()
      Self.retireLater(old, trace: trace)
    }
    queued.oldPlayer = nil
    stopLinkIfIdle()
  }

  /// A hand-over's player starts without waiting on stalls; turned back on while it plays, AVPlayer judged the buffer
  /// afresh and stalled about 0.3 s after every switch up to 3× (phone). So it waits again from its next pause, seek
  /// or load.
  private func waitOutStalls() {
    guard !player.automaticallyWaitsToMinimizeStalling else { return }
    trace?.call(player, "waits", .flag(true))
    player.automaticallyWaitsToMinimizeStalling = true
  }

  /// Not waiting on stalls, a player whose buffer runs dry stops at rate 0 (paused) instead of waiting, which Dart
  /// would take for the user's pause. Caught by the item's stall notice, or a stop with the buffer empty (an audio
  /// interruption stops it with data in hand): from here it waits on stalls and plays on once it has enough, reported
  /// as buffering meanwhile.
  private func recoverStall(notified: Bool) {
    guard !player.automaticallyWaitsToMinimizeStalling, wantsPlay, pendingSeeks == 0, !ended, !failed,
          let item, player.currentItem === item, item.status == .readyToPlay else { return }
    if notified, player.timeControlStatus != .paused {
      stallNoticed = true
      return
    }
    guard !Self.nearEnd(item), player.timeControlStatus == .paused,
          notified || stallNoticed || item.isPlaybackBufferEmpty else { return }
    let now = item.currentTime().seconds
    let by = notified ? "notice" : stallNoticed ? "notice before" : "empty"
    stallNoticed = false
    waitOutStalls()
    stallResuming = true
    // Resumes by startIfBuffered's rule, not AVPlayer's own longer wait.
    starting = true
    log("stall caught", ["at": now, "by": by])
    trace?.call(player, "play")
    player.play()
    updateStatus()
  }

  /// A stop with a stall's marks of a player that doesn't wait on stalls, while Dart wants play: reported as buffering
  /// whether or not `recoverStall` has run yet. Reported paused, Dart took it for the user's pause, cut the hand-over
  /// under way and loaded the step paused (phone trace).
  private func stalledStop(_ item: AVPlayerItem) -> Bool {
    guard !player.automaticallyWaitsToMinimizeStalling, wantsPlay, pendingSeeks == 0, !Self.nearEnd(item) else {
      return false
    }
    return stallNoticed || item.isPlaybackBufferEmpty
  }

  /// The end of the item stops it with the buffer empty too; didPlayToEndTime says so after.
  private static func nearEnd(_ item: AVPlayerItem) -> Bool {
    let now = item.currentTime().seconds
    let duration = item.duration.seconds
    return duration.isFinite && now >= duration - 0.5
  }

  private func startLink() {
    guard handOverLink == nil else { return }
    let link = CADisplayLink(target: HandOverTick(self), selector: #selector(HandOverTick.tick(_:)))
    link.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
    link.add(to: .main, forMode: .common)
    handOverLink = link
  }

  private func handOverDeadline(_ serial: Int) {
    guard serial == handOverSerial else { return }
    if let measure, measure.measured == nil { measureFinished("timeout") }
    if let queued = pending, queued.tookOver { finishSecondPlayer(queued) }
    stopLinkIfIdle()
  }

  /// Each display frame from the lead: the hand-over's steps, and when the last frame of the old item and the first of
  /// the new one go on screen (the host time the frame each tick copies from an output is shown at), and the host
  /// times their timelines meet the second at.
  fileprivate func handOverTick(_ link: CADisplayLink) {
    let shownAt = link.targetTimestamp
    if let queued = pending { stepHandOver(queued, shownAt: shownAt) }
    if var watched = measure, watched.measured == nil {
      if watched.movingAt == nil, watched.calledAt != nil, Self.moving(watched.newItem) {
        watched.movingAt = CACurrentMediaTime()
      }
      let newDue = shownAt >= watched.newFrom - (link.targetTimestamp - link.timestamp) / 2
      if !newDue {
        // From the second on, the old layer is covered: its frames are no longer what is seen.
        if let clock = Self.hostTime(of: watched.oldItem, reaching: watched.seconds) { watched.oldClock = clock }
        if let output = watched.oldOutput, watchFrame(output, shownAt: shownAt) != nil {
          if let last = watched.lastOld { watched.oldFrameMs = (shownAt - last) * 1000 }
          watched.lastOld = shownAt
        }
        // On a tick after the start was set: whether the call threw the decoded frame at the second away.
        if watched.primedAfter == nil, let called = watched.calledAt, link.timestamp > called,
           let output = watched.newOutput {
          watched.primedAfter = output.hasNewPixelBuffer(forItemTime: watched.at)
        }
      } else if watched.firstNew == nil, Self.moving(watched.newItem), let output = watched.newOutput,
                let shown = watchFrame(output, shownAt: shownAt) {
        watched.firstNew = shownAt
        watched.driftMs = (shown.seconds - watched.seconds) * 1000
        watched.newClock = Self.hostTime(of: watched.newItem, reaching: watched.seconds)
      }
      measure = watched
      // Only once the second has passed, so startMs reads a clock that has had its chance to start late.
      if watched.firstNew != nil, CACurrentMediaTime() >= watched.newFrom {
        measureFinished("frames")
      } else if CACurrentMediaTime() > watched.deadline {
        measureFinished("timeout")
      }
    }
    if let trace {
      sampleFrameProbe(shownAt: shownAt)
      traceTick(trace, shownAt: shownAt)
    }
    stopLinkIfIdle()
  }

  /// `takeFrame` for the hand-over's own watch. The trace samples on the same tick and reads this answer rather than
  /// take the output's frame first.
  private func watchFrame(_ output: AVPlayerItemVideoOutput, shownAt: CFTimeInterval) -> CMTime? {
    let taken = Self.takeFrame(output, shownAt: shownAt)
    if let trace {
      lastWatched = (output: ObjectIdentifier(output), shownAt: shownAt, new: taken != nil)
      trace.watched(output, shownAt: shownAt, shown: taken?.time, buffer: taken?.buffer)
    }
    return taken?.time
  }

  private func measureFinished(_ by: String) {
    guard var watched = measure, watched.measured == nil else { return }
    watched.measured = by
    if let first = watched.firstNew, let last = watched.lastOld { watched.gapMs = (first - last) * 1000 }
    if watched.newFrom.isFinite {
      watched.startMs = Self.startMs(of: watched.newItem, at: watched.newFrom, seconds: watched.seconds)
    }
    measure = watched
    reportHandOver()
  }

  /// Once the new item is the player's and its gap is known: one line and Dart's HandedOver.
  private func reportHandOver() {
    guard let watched = measure, watched.adopted, let measured = watched.measured else { return }
    measure = nil
    var fields: [String: Any] = ["gapMs": Self.tenth(watched.gapMs), "by": "players",
                                 "measured": measured, "at": watched.seconds, "id": watched.queueId,
                                 "canPlayFastForward": watched.newItem.canPlayFastForward]
    if let frame = watched.oldFrameMs { fields["frameMs"] = Self.tenth(frame) }
    if let old = watched.oldClock, let new = watched.newClock { fields["clockMs"] = Self.tenth((new - old) * 1000) }
    if let drift = watched.driftMs { fields["driftMs"] = Self.tenth(drift) }
    if let start = watched.startMs { fields["startMs"] = Self.tenth(start) }
    if let dropped = watched.oldDropped { fields["oldDroppedFrames"] = dropped }
    if let expected = watched.oldExpectedDrops { fields["oldExpectedDrops"] = expected }
    if let stalls = watched.oldStalls { fields["oldStalls"] = stalls }
    if let transfer = watched.transfer { fields["transfer"] = transfer }
    if let transfer = watched.oldTransfer { fields["oldTransfer"] = transfer }
    if let rate = watched.rate { fields["rate"] = rate }
    if let seek = watched.seekMs { fields["seekMs"] = Self.tenth(seek) }
    if let primed = watched.primed { fields["primed"] = primed }
    if let after = watched.primedAfter { fields["primedAfter"] = after }
    if let loaded = watched.loadedMs { fields["loadedMs"] = loaded.rounded() }
    if let ahead = watched.aheadMs { fields["aheadMs"] = Self.tenth(ahead) }
    if let set = watched.setMs { fields["setMs"] = Self.tenth(set) }
    fields["kind"] = watched.kind
    if let time = watched.startTime { fields["startTime"] = time }
    if let moving = watched.movingAt, watched.newFrom.isFinite {
      fields["movingMs"] = Self.tenth((moving - watched.newFrom) * 1000)
    }
    // Frames decoded for the new clock but late for it are dropped; none dropped and none shown were never decoded.
    if let dropped = Self.playedTotals(watched.newItem)?.dropped { fields["newDroppedFrames"] = dropped }
    log("hand over", fields)
    let now = watched.newItem.currentTime().seconds
    sendHandedOver(id: watched.queueId, seconds: now.isFinite ? now : watched.seconds, gapMs: watched.gapMs)
  }

  private func stopLinkIfIdle() {
    let measuring = measure.map { $0.measured == nil } ?? false
    let handing = pending?.armed ?? false
    guard !measuring, !handing else { return }
    handOverLink?.invalidate()
    handOverLink = nil
  }

  static let frameProbeWindow: CFTimeInterval = 1.5

  private func probeFrames(_ why: String, rate: Double? = nil, fields: [String: Any] = [:]) {
    guard wantsPlay, let item, !retired else { return }
    let playing = rate ?? Double(player.rate > 0 ? player.rate : player.defaultRate)
    // An item with no access log yet has dropped nothing.
    frameProbe = FrameProbe(why: why, rate: playing, fps: frameRate, generation: generation, fields: fields,
                            dropped: Self.playedTotals(item)?.dropped ?? 0)
    guard frameProbeLink == nil else { return }
    let link = CADisplayLink(target: FrameProbeTick(self), selector: #selector(FrameProbeTick.tick(_:)))
    link.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
    link.add(to: .main, forMode: .common)
    frameProbeLink = link
  }

  private func stopFrameProbe() {
    frameProbe = nil
    frameProbeLink?.invalidate()
    frameProbeLink = nil
  }

  fileprivate func frameProbeTick(_ link: CADisplayLink) {
    guard let started = frameProbe, started.generation == generation, let item, player.currentItem === item else {
      return stopFrameProbe()
    }
    let shown = link.targetTimestamp
    // With the trace, while the hand-over's link runs, its tick samples instead, after its watch has taken the frames
    // it needs.
    if trace == nil || handOverLink == nil { sampleFrameProbe(shownAt: shown) }
    guard let probe = frameProbe, shown - probe.start >= Self.frameProbeWindow else { return }
    stopFrameProbe()
    // A stop that lasts to the end of the window is a gap too.
    let maxFrameMs = max(probe.maxFrameMs, (shown - probe.lastNew) * 1000)
    var fields = probe.fields
    fields["why"] = probe.why
    fields["rate"] = probe.rate
    fields["maxFrameMs"] = Self.tenth(maxFrameMs)
    fields["repeats"] = probe.repeats
    fields["stoppedMs"] = Self.tenth(probe.stoppedMs)
    // The clock above ran on through a 2.4 s stop of the picture (phone trace); the output's frames did not.
    if probe.outSampled {
      fields["outMaxGapMs"] = Self.tenth(max(probe.outMaxGapMs, (shown - probe.outLastNew) * 1000))
      fields["outFrames"] = probe.outFrames
    }
    // A clock anchored to run on reads smooth even if the picture stops under it: frames late for it are dropped.
    if let dropped = Self.playedTotals(item)?.dropped { fields["droppedFrames"] = dropped - probe.dropped }
    if let fps = probe.fps {
      fields["fps"] = fps
      fields["expectedDrops"] = (max(0, fps * probe.rate - screenRefresh) * (shown - probe.start)).rounded()
    }
    log("frames", fields)
  }

  /// One sample a display frame, from whichever link gets there first and before the trace's, which then reads the
  /// probe's answer instead of taking the frame itself. Only the trace takes the output's frames: the last one kept for
  /// the held frame is up to 12 MB at 4K.
  fileprivate func sampleFrameProbe(shownAt: CFTimeInterval) {
    guard var probe = frameProbe, probe.generation == generation, let item, player.currentItem === item else { return }
    if let last = probe.lastShown, shownAt <= last + 0.0005 { return }
    let output = trace == nil ? nil : PlayerHostView.videoOutput(of: item)
    probe.step(shown: shownAt, media: Self.mediaTime(of: item, atHost: shownAt),
               newFrame: output.map { probeFrame($0, of: item, shownAt: shownAt) })
    frameProbe = probe
  }

  /// Whether the output gave a frame for `shownAt` that hadn't been shown. It is taken, as the hand-over's watch takes
  /// its own, unless the watch or a held frame still has to find it untaken: then the watch's answer on this tick.
  private func probeFrame(_ output: AVPlayerItemVideoOutput, of item: AVPlayerItem, shownAt: CFTimeInterval) -> Bool {
    let key = ObjectIdentifier(output)
    if frameWatched(item) {
      guard let watched = lastWatched, watched.output == key, watched.shownAt == shownAt else { return false }
      return watched.new
    }
    let taken = Self.takeFrame(output, shownAt: shownAt)
    trace?.watched(output, shownAt: shownAt, shown: taken?.time, buffer: taken?.buffer)
    guard let taken else { return false }
    probeTaken = (output: key, pts: taken.time.seconds, buffer: taken.buffer)
    return true
  }

  /// The probe's last frame of `item` while it is still the one on screen.
  private func takenFrame(of item: AVPlayerItem) -> CVPixelBuffer? {
    guard let taken = probeTaken, let output = PlayerHostView.videoOutput(of: item),
          ObjectIdentifier(output) == taken.output else { return nil }
    let now = item.currentTime().seconds
    return now.isFinite && abs(now - taken.pts) < 0.1 ? taken.buffer : nil
  }

  /// The screenshot of a frame the probe took, which the output then gives no more.
  private static func image(of buffer: CVPixelBuffer?) -> UIImage? {
    guard let buffer else { return nil }
    let image = CIImage(cvPixelBuffer: buffer)
    return CIContext().createCGImage(image, from: image.extent).map { UIImage(cgImage: $0) }
  }

  private func resetItemCounts() {
    frameRate = nil
    frameRateAsked = false
    dropFloor = DropFloor()
  }

  private func loadFrameRate(of item: AVPlayerItem) {
    guard !frameRateAsked else { return }
    frameRateAsked = true
    Task { [weak self] in
      guard let fps = await Self.nominalFrameRate(of: item), let self, self.item === item else { return }
      self.frameRate = fps
    }
  }

  /// At frame rate f and rate r a screen of R Hz can show at most R of the f·r frames due each second: about
  /// f·r − R drops a second are the screen's, not a stutter.
  private func countDropFloor() {
    let now = CACurrentMediaTime()
    let playing = player.timeControlStatus == .playing
    defer { dropFloor.lastTick = playing ? now : nil }
    guard playing, let last = dropFloor.lastTick, let fps = frameRate else { return }
    let perSecond = max(0, fps * Double(player.rate) - screenRefresh)
    // Capped: the time observer is quiet while paused, and the first tick after a pause would count the pause.
    let drops = perSecond * min(now - last, 0.25)
    dropFloor.total += drops
    dropFloor.event += drops
  }

  private var screenRefresh: Double {
    let screen = host.window?.windowScene?.screen
      ?? UIApplication.shared.connectedScenes.lazy.compactMap { ($0 as? UIWindowScene)?.screen }.first
    return Double(screen?.maximumFramesPerSecond ?? 60)
  }

  private static func videoTrack(of item: AVPlayerItem) -> AVAssetTrack? {
    item.tracks.lazy.compactMap(\.assetTrack).first { $0.mediaType == .video }
  }

  private static func nominalFrameRate(of item: AVPlayerItem) async -> Double? {
    guard let track = videoTrack(of: item), let fps = try? await track.load(.nominalFrameRate), fps > 0 else {
      return nil
    }
    return Double(fps)
  }

  private static func transferFunction(of item: AVPlayerItem) async -> String? {
    guard let track = videoTrack(of: item), let formats = try? await track.load(.formatDescriptions) else { return nil }
    return formats.lazy.compactMap {
      CMFormatDescriptionGetExtension($0, extensionKey: kCMFormatDescriptionExtension_TransferFunction) as? String
    }.first
  }

  /// Over every access log event of `item`; AVFoundation reports a count it doesn't know as negative.
  private static func playedTotals(_ item: AVPlayerItem) -> (dropped: Int, stalls: Int)? {
    guard let events = item.accessLog()?.events, !events.isEmpty else { return nil }
    return (dropped: events.map(\.numberOfDroppedVideoFrames).filter { $0 >= 0 }.reduce(0, +),
            stalls: events.map(\.numberOfStalls).filter { $0 >= 0 }.reduce(0, +))
  }

  private static func mediaTime(of item: AVPlayerItem, atHost host: CFTimeInterval) -> Double? {
    guard let timebase = item.timebase else { return nil }
    let time = CMSyncConvertTime(CMTime(seconds: host, preferredTimescale: 1_000_000_000),
                                 from: CMClockGetHostTimeClock(), to: timebase).seconds
    return time.isFinite ? time : nil
  }

  /// The pixel buffer due on screen at `shownAt` if the output hasn't handed it out yet, by its presentation time.
  private static func takeFrame(_ output: AVPlayerItemVideoOutput,
                                shownAt: CFTimeInterval) -> (time: CMTime, buffer: CVPixelBuffer)? {
    let time = output.itemTime(forHostTime: shownAt)
    guard time.isValid, output.hasNewPixelBuffer(forItemTime: time) else { return nil }
    var shown = CMTime.invalid
    guard let buffer = output.copyPixelBuffer(forItemTime: time, itemTimeForDisplay: &shown) else { return nil }
    return (time: shown.isValid ? shown : time, buffer: buffer)
  }

  /// A queued item has no running timebase until it is played.
  private static func moving(_ item: AVPlayerItem) -> Bool {
    guard let timebase = item.timebase else { return false }
    return CMTimebaseGetRate(timebase) > 0
  }

  /// The host time `item`'s timeline is at `seconds`, while it runs: the two items' differ by the hole in the sound.
  private static func hostTime(of item: AVPlayerItem, reaching seconds: Double) -> CFTimeInterval? {
    guard let timebase = item.timebase else { return nil }
    let rate = CMTimebaseGetRate(timebase)
    let now = CMTimebaseGetTime(timebase).seconds
    guard rate > 0, now.isFinite else { return nil }
    return CACurrentMediaTime() + (seconds - now) / rate
  }

  /// How far past `seconds` the new item's timeline stood at `host`, the host time it was to start there: early or
  /// late starts show here.
  private static func startMs(of item: AVPlayerItem, at host: CFTimeInterval, seconds: Double) -> Double? {
    guard let timebase = item.timebase else { return nil }
    let start = CMTime(seconds: host, preferredTimescale: 1_000_000_000)
    let media = CMSyncConvertTime(start, from: CMClockGetHostTimeClock(), to: timebase).seconds
    return media.isFinite ? (media - seconds) * 1000 : nil
  }

  private static func loaded(_ item: AVPlayerItem, at seconds: Double) -> Bool {
    item.loadedTimeRanges.map(\.timeRangeValue).contains { $0.start.seconds <= seconds + 0.05 && $0.end.seconds > seconds + 0.05 }
  }

  private static func tenth(_ value: Double) -> Double {
    (value * 10).rounded() / 10
  }

  /// Letting go of an item or player costs the main thread tens of milliseconds (PlayerRegistry); not at the switch.
  private static func releaseLater(_ object: AnyObject) {
    let kept = Kept(object: object)
    DispatchQueue.main.asyncAfter(deadline: .now() + 2) { withExtendedLifetime(kept) {} }
  }

  private static func retireLater(_ player: AVPlayer, trace: PlayerTrace?) {
    let kept = Kept(object: player)
    DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak trace] in
      MainActor.assumeIsolated {
        guard let old = kept.object as? AVPlayer else { return }
        trace?.call(old, "replace", .text("none"))
        old.replaceCurrentItem(with: nil)
      }
    }
  }

  private struct HandOverMeasure {
    let queueId: Int64
    let seconds: Double
    let at: CMTime
    let oldItem: AVPlayerItem
    let oldOutput: AVPlayerItemVideoOutput?
    let newItem: AVPlayerItem
    let newOutput: AVPlayerItemVideoOutput?
    /// The host time the new player starts at, once scheduled: a frame of the new item before it isn't on screen.
    var newFrom = CFTimeInterval.infinity
    var deadline = CFTimeInterval.infinity
    var lastOld: CFTimeInterval?
    var oldFrameMs: Double?
    var oldClock: CFTimeInterval?
    var firstNew: CFTimeInterval?
    var newClock: CFTimeInterval?
    var driftMs: Double?
    var startMs: Double?
    var gapMs = -1.0
    var measured: String?
    var adopted = false
    var oldDropped: Int?
    var oldStalls: Int?
    var oldExpectedDrops: Double?
    var transfer: String?
    var oldTransfer: String?
    /// Why a new item's first frame lands late (the playlists' up to 76 ms, the file's 8): read as its start is set,
    /// where it stood against the second, whether its frame there was decoded yet, how much was loaded past it and
    /// how far ahead the start was; then where its clock stood just after the call, and whether the frame was still
    /// there a tick later.
    var rate: Double?
    var calledAt: CFTimeInterval?
    var seekMs: Double?
    var primed: Bool?
    var primedAfter: Bool?
    var loadedMs: Double?
    var aheadMs: Double?
    var setMs: Double?
    /// Whether the start passed the second as its item time or the item's current one, and the first tick that saw
    /// the new item's clock run: a clock set late shows there even when its anchor, read afterwards, is exact.
    var startTime: String?
    var movingAt: CFTimeInterval?
    let kind: String

    @MainActor
    init(_ queued: PendingHandOver) {
      queueId = queued.request.id
      seconds = queued.seconds
      at = queued.at
      oldItem = queued.from
      oldOutput = PlayerHostView.videoOutput(of: queued.from)
      newItem = queued.item
      newOutput = PlayerHostView.videoOutput(of: queued.item)
      kind = NativePlayer.mediaKind(of: queued.item).rawValue
      transfer = queued.transfer
      oldTransfer = queued.oldTransfer
    }

    /// hasNewPixelBuffer only looks: the frame stays for the first-frame watch to take.
    @MainActor
    mutating func noteStart(rate: Float, due: CFTimeInterval) {
      self.rate = Double(rate)
      let stood = newItem.currentTime().seconds
      if stood.isFinite { seekMs = (stood - seconds) * 1000 }
      primed = newOutput?.hasNewPixelBuffer(forItemTime: at)
      let loaded = newItem.loadedTimeRanges.map(\.timeRangeValue)
        .first { $0.start.seconds <= seconds + 0.001 && $0.end.seconds > seconds }
      loadedMs = loaded.map { ($0.end.seconds - seconds) * 1000 } ?? 0
      let now = CACurrentMediaTime()
      aheadMs = (due - now) * 1000
      calledAt = now
    }
  }

  /// What the screen can't show, accumulated in wall time while the item plays: the whole item's, and the span of its
  /// latest access log event.
  private struct DropFloor {
    var total = 0.0
    var event = 0.0
    var events = 0
    var lastTick: CFTimeInterval?
  }

  /// One window after a rate change, a swap or a seek, judged on each display tick from the item's clock (a frame is
  /// the one the clock stands in) and, with the trace, from the new frames its video output gives.
  private struct FrameProbe {
    let why: String
    let rate: Double
    let fps: Double?
    let generation: Int
    /// Logged as they are, with the window's own.
    let fields: [String: Any]
    /// The item's dropped frames when the window opened.
    let dropped: Int
    let start: CFTimeInterval
    var lastShown: CFTimeInterval?
    var lastMedia: Double?
    var lastNew: CFTimeInterval
    var maxFrameMs = 0.0
    var repeats = 0
    var stoppedMs = 0.0
    var outSampled = false
    var outLastNew: CFTimeInterval
    var outMaxGapMs = 0.0
    var outFrames = 0

    init(why: String, rate: Double, fps: Double?, generation: Int, fields: [String: Any], dropped: Int) {
      self.why = why
      self.rate = rate
      self.fps = fps
      self.generation = generation
      self.fields = fields
      self.dropped = dropped
      start = CACurrentMediaTime()
      lastNew = start
      outLastNew = start
    }

    /// Without a known frame rate every advance of the clock counts as a new frame.
    private func frame(_ media: Double) -> Double {
      fps.map { (media * $0).rounded(.down) } ?? media
    }

    mutating func step(shown: CFTimeInterval, media: Double?, newFrame: Bool?) {
      defer {
        lastShown = shown
        if let media { lastMedia = media }
      }
      if let newFrame {
        outSampled = true
        if newFrame {
          outFrames += 1
          outMaxGapMs = max(outMaxGapMs, (shown - outLastNew) * 1000)
          outLastNew = shown
        }
      }
      guard let previous = lastShown else { return }
      let interval = shown - previous
      guard let media, let before = lastMedia else {
        stoppedMs += interval * 1000
        repeats += 1
        return
      }
      if media <= before + 0.0001 { stoppedMs += interval * 1000 }
      if frame(media) > frame(before) {
        maxFrameMs = max(maxFrameMs, (shown - lastNew) * 1000)
        lastNew = shown
      } else if frame(before + rate * interval) > frame(before) {
        repeats += 1
      }
    }
  }

  enum FailureKind: String {
    case format, network, unknown
  }

  struct ItemFailure {
    let kind: FailureKind
    /// The error that decided the kind: the URL error, the error log entry or the AVFoundation format error.
    let domain: String?
    let code: Int?
    let description: String
    let chain: String
  }

  struct ErrorLogEntry {
    let domain: String
    let status: Int
    let comment: String
  }

  nonisolated static func failure(_ error: Error?, log: [ErrorLogEntry]) -> ItemFailure {
    let chain = errorChain(error)
    let kind = classify(error, log: log)
    var decisive: (domain: String, code: Int)?
    switch kind {
    case .network:
      if let url = chain.first(where: { $0.domain == NSURLErrorDomain }) {
        decisive = (domain: url.domain, code: url.code)
      } else if let entry = log.last(where: isNetwork) {
        decisive = (domain: entry.domain, code: entry.status)
      }
    case .format:
      decisive = chain.first(where: isFormat).map { (domain: $0.domain, code: $0.code) }
    case .unknown:
      decisive = chain.first.map { (domain: $0.domain, code: $0.code) }
    }
    return ItemFailure(kind: kind, domain: decisive?.domain, code: decisive?.code,
                       description: chain.first?.localizedDescription ?? "no error",
                       chain: chain.map { "\($0.domain) \($0.code)" }.joined(separator: " < "))
  }

  /// Format means AVFoundation could not parse or decode the media. Any sign of a network or HTTP
  /// failure wins: an expired URL's 403 body also fails to parse.
  nonisolated static func classify(_ error: Error?, log: [ErrorLogEntry]) -> FailureKind {
    let chain = errorChain(error)
    if log.contains(where: isNetwork) || chain.contains(where: { $0.domain == NSURLErrorDomain }) { return .network }
    return chain.contains(where: isFormat) ? .format : .unknown
  }

  nonisolated private static func errorChain(_ error: Error?) -> [NSError] {
    var chain: [NSError] = []
    var next = error.map { $0 as NSError }
    while let current = next, chain.count < 8 {
      chain.append(current)
      next = current.userInfo[NSUnderlyingErrorKey] as? NSError
    }
    return chain
  }

  nonisolated private static func isNetwork(_ entry: ErrorLogEntry) -> Bool {
    entry.domain == NSURLErrorDomain || (400..<600).contains(entry.status) || entry.comment.hasPrefix("HTTP ")
  }

  nonisolated private static func isFormat(_ error: NSError) -> Bool {
    let formatCodes: Set<AVError.Code> = [.decodeFailed, .decoderNotFound, .fileFormatNotRecognized, .failedToParse]
    return error.domain == AVFoundationErrorDomain && AVError.Code(rawValue: error.code).map { formatCodes.contains($0) } == true
  }

  /// Only entries from around the failure: an earlier 403 the player recovered from says nothing about it.
  nonisolated static func logEntries(_ item: AVPlayerItem, now: Date = Date()) -> [ErrorLogEntry] {
    let events = item.errorLog()?.events ?? []
    let recent: [AVPlayerItemErrorLogEvent]
    if events.allSatisfy({ $0.date == nil }) {
      recent = Array(events.suffix(1))
    } else {
      recent = events.filter { event in event.date.map { now.timeIntervalSince($0) <= 10 } ?? false }
    }
    return recent.map { ErrorLogEntry(domain: $0.errorDomain, status: $0.errorStatusCode, comment: $0.errorComment ?? "") }
  }

  /// Direct mode's segment URIs carry the CDN signature in the query.
  nonisolated static func withoutQuery(_ uri: String?) -> String {
    guard let uri, var components = URLComponents(string: uri) else { return "" }
    components.query = nil
    components.fragment = nil
    return components.string ?? ""
  }
}

/// What Dart's `queue` asked for.
private struct QueueRequest {
  let url: URL
  let headers: [String: String]
  let seconds: Double
  /// What the new item plays at from the start, so no rate change follows the swap; 0 keeps the old item's.
  let rate: Float
  let id: Int64
}

/// `NativePlayer.queue`'s second player, from the call until its layer is the video's or it has been dropped.
@MainActor
private final class PendingHandOver {
  let item: AVPlayerItem
  /// The item playing when it was queued; it plays on untouched until the swap.
  let from: AVPlayerItem
  /// The second player, `item` its current one, on its own layer under the video.
  let next: AVPlayer
  let request: QueueRequest
  var seconds: Double { request.seconds }
  let at: CMTime
  /// The old item's second at which the display link starts watching.
  let armAt: Double
  var observations: [NSKeyValueObservation] = []
  var boundary: Any?
  weak var boundaryOwner: AVPlayer?
  var seekAsked = false
  var seekLanded = false
  var prerolled = false
  var armed = false
  /// `next` is told to start at `at` on `startHost`; until the swap it can still be stopped.
  var scheduled = false
  var startHost: CFTimeInterval = 0
  /// Swapped: `next` is the player's own and the old one has stopped; there is nothing left to drop.
  var tookOver = false
  /// The player handed from, until it has gone.
  var oldPlayer: AVPlayer?
  let queuedAt = CACurrentMediaTime()
  var fps: Double?
  var transfer: String?
  var oldTransfer: String?

  init(item: AVPlayerItem, from: AVPlayerItem, next: AVPlayer, request: QueueRequest, armAt: Double) {
    self.item = item
    self.from = from
    self.next = next
    self.request = request
    self.armAt = armAt
    at = CMTime(seconds: request.seconds, preferredTimescale: 600)
  }
}

/// The hand-over's display link target. A link retains its target, so this holds the player weakly.
@MainActor
private final class HandOverTick: NSObject {
  private weak var player: NativePlayer?

  init(_ player: NativePlayer) {
    self.player = player
  }

  @objc func tick(_ link: CADisplayLink) {
    guard let player else {
      link.invalidate()
      return
    }
    player.handOverTick(link)
  }
}

/// The frame probe's display link target, held weakly as `HandOverTick` holds its player.
@MainActor
private final class FrameProbeTick: NSObject {
  private weak var player: NativePlayer?

  init(_ player: NativePlayer) {
    self.player = player
  }

  @objc func tick(_ link: CADisplayLink) {
    guard let player else {
      link.invalidate()
      return
    }
    player.frameProbeTick(link)
  }
}

/// What an automated run sets in the app's environment (`XCUIApplication.launchEnvironment`), read once: the playback
/// trace. Unset, everything is as shipped.
private enum PlaybackVariants {
  static let trace = ProcessInfo.processInfo.environment["BILIFAST_TRACE"] == "1"
}

/// BILIFAST_TRACE=1's record of what AVFoundation does around each rate change, queue, hand-over, seek and load: from
/// the event to 3 s after the last one (6 s at most), both players' state on every display tick, every call into them
/// and their items' notices, sent as one `trace` line when the window ends. The main thread only reads and appends;
/// the line is written on another.
@MainActor
private final class PlayerTrace {
  static let span: CFTimeInterval = 3
  static let longestSpan: CFTimeInterval = 6
  /// Across players, so no two lines share an id.
  private static var opened = 0

  weak var owner: NativePlayer?
  private let playerId: Int64
  private let events: PlayerEventApi
  private var open: TraceWindow?
  private var link: CADisplayLink?
  private var players: [TracedPlayer] = []
  private var lastSerial = 0
  private var frames: [ObjectIdentifier: TracedFrames] = [:]
  private var tokens: [NSObjectProtocol] = []
  private var retired = false

  init(playerId: Int64, events: PlayerEventApi) {
    self.playerId = playerId
    self.events = events
    observeItems()
  }

  /// A row's `p`: players are numbered as the trace first meets them, which is as they are made.
  func serial(of player: AVPlayer) -> Int {
    if let known = players.first(where: { $0.player === player }) { return known.serial }
    players.removeAll { $0.player == nil }
    lastSerial += 1
    players.append(TracedPlayer(player: player, serial: lastSerial))
    return lastSerial
  }

  /// Opens a window or extends the open one, and takes both players' state before the event acts on them.
  func event(_ why: String, _ a: TraceValue = .null, _ b: TraceValue = .null) {
    guard !retired, let owner else { return }
    let now = CACurrentMediaTime()
    if let end = open?.end, now >= end { close("time") }
    if let start = open?.start, let end = open?.end {
      open?.end = min(max(end, now + Self.span), start + Self.longestSpan)
    } else {
      begin(why, at: now, owner)
    }
    scheduleClose()
    let rows = owner.traceSnapshot(self, at: now, ticking: false)
    open?.events.append(TraceEvent(t: now, why: why, a: a, b: b, main: rows.main, next: rows.next))
  }

  func call(_ on: AVPlayer?, _ name: String, _ args: TraceValue...) {
    let p = on.map { serial(of: $0) } ?? 0
    guard open != nil else { return }
    open?.calls.append(TraceEntry(t: CACurrentMediaTime(), p: p, name: name, args: args))
  }

  /// A seek's completion is both: an event, as it can land after the window has ended, and the call's end.
  func landed(_ why: String, _ on: AVPlayer?, finished: Bool) {
    event(why, .flag(finished), .count(on.map { serial(of: $0) }))
    call(on, "seekDone", .flag(finished))
  }

  /// One sample a display frame, from whichever link gets there first.
  func wantsTick(at shownAt: CFTimeInterval) -> Bool {
    guard let last = open?.lastShown, shownAt > last + 0.0005 else { return false }
    open?.lastShown = shownAt
    return true
  }

  func record(_ main: TraceRow, _ next: TraceRow?) {
    open?.main.append(main)
    if let next { open?.next.append(next) }
  }

  func noteKind(_ serial: Int, _ kind: () -> String) {
    guard open != nil, open?.kinds[serial] == nil else { return }
    open?.kinds[serial] = kind()
  }

  /// 1: a frame no one had taken was due and is taken now; 0: none was. Where the hand-over's watch or a held frame
  /// still has to find the frame untaken: the hand-over's own answer on this tick, or else only a look, 2 when one is
  /// ready and 3 when not.
  func frame(_ output: AVPlayerItemVideoOutput, shownAt: CFTimeInterval, take: Bool) -> Int {
    let key = ObjectIdentifier(output)
    var state = frames[key] ?? TracedFrames(output: output)
    defer { frames[key] = state }
    if let watched = state.watched, watched.shownAt == shownAt {
      if let shown = watched.shown { state.pts = shown }
      if let buffer = watched.buffer { state.buffer = buffer }
      return watched.shown == nil ? 0 : 1
    }
    let time = output.itemTime(forHostTime: shownAt)
    let ready = time.isValid && output.hasNewPixelBuffer(forItemTime: time)
    guard take else { return ready ? 2 : 3 }
    var shown = CMTime.invalid
    guard ready, let buffer = output.copyPixelBuffer(forItemTime: time, itemTimeForDisplay: &shown) else { return 0 }
    state.buffer = buffer
    state.pts = (shown.isValid ? shown : time).seconds
    return 1
  }

  func watched(_ output: AVPlayerItemVideoOutput, shownAt: CFTimeInterval, shown: CMTime?, buffer: CVPixelBuffer?) {
    guard open != nil else { return }
    frames[ObjectIdentifier(output), default: TracedFrames(output: output)].watched =
      (shownAt: shownAt, shown: shown?.seconds, buffer: buffer)
  }

  /// A tick of the trace's link more than two frame intervals after its last: the main thread held those between.
  func noteTick(_ link: CADisplayLink) {
    guard open != nil else { return }
    let last = open?.lastLinkTick
    open?.lastLinkTick = link.timestamp
    let interval = link.targetTimestamp - link.timestamp
    guard let last, interval > 0 else { return }
    let gap = link.timestamp - last
    if gap > 2 * interval + 0.0005 { note(link.timestamp, 0, "late", .ms(gap)) }
  }

  func lastPtsMs(of output: AVPlayerItemVideoOutput) -> Double? {
    frames[ObjectIdentifier(output)]?.pts.map { $0 * 1000 }
  }

  /// The frame the trace took last from `item`'s output, while it is still the one on screen: once taken, the output
  /// may not give it again, and a switch's held frame needs it.
  func lastFrame(of item: AVPlayerItem) -> CVPixelBuffer? {
    guard let output = PlayerHostView.videoOutput(of: item), let state = frames[ObjectIdentifier(output)],
          let pts = state.pts else { return nil }
    let now = item.currentTime().seconds
    return now.isFinite && abs(now - pts) < 0.1 ? state.buffer : nil
  }

  func closeIfDue() {
    guard let end = open?.end, CACurrentMediaTime() >= end else { return }
    close("time")
  }

  func close(_ how: String) {
    guard var window = open else { return }
    open = nil
    link?.invalidate()
    link = nil
    window.closedBy = how
    window.closedAt = CACurrentMediaTime()
    // Kept past the window only for the item playing, whose last frame a held frame may need.
    let playing = owner?.player.currentItem.flatMap { PlayerHostView.videoOutput(of: $0) }
    frames = frames.filter { $0.value.output === playing }
    let finished = window
    DispatchQueue.global(qos: .utility).async {
      let line = finished.json()
      DispatchQueue.main.async {
        MainActor.assumeIsolated { self.send(line) }
      }
    }
  }

  func retire() {
    close("dispose")
    retired = true
    tokens.forEach { NotificationCenter.default.removeObserver($0) }
    tokens = []
    frames = [:]
  }

  static func code(_ reason: AVPlayer.WaitingReason?) -> Int {
    guard let reason else { return 0 }
    if reason == .toMinimizeStalls { return 1 }
    if reason == .evaluatingBufferingRate { return 2 }
    if reason == .noItemToPlay { return 3 }
    return 4
  }

  private func begin(_ why: String, at now: CFTimeInterval, _ owner: NativePlayer) {
    Self.opened += 1
    var window = TraceWindow(id: Self.opened, playerId: playerId, why: why, start: now, end: now + Self.span,
                             thermal: ProcessInfo.processInfo.thermalState.rawValue, screenHz: owner.traceScreenHz)
    window.main.reserveCapacity(Int(Self.longestSpan * 120) + 8)
    open = window
    let link = CADisplayLink(target: TraceTick(owner), selector: #selector(TraceTick.tick(_:)))
    // The hand-over's and the frame probe's range, so that the trace's ticks fall on theirs.
    link.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
    link.add(to: .main, forMode: .common)
    self.link = link
  }

  /// The display link doesn't tick in the background.
  private func scheduleClose() {
    guard let id = open?.id, let end = open?.end else { return }
    DispatchQueue.main.asyncAfter(deadline: .now() + max(0, end - CACurrentMediaTime()) + 0.05) { [weak self] in
      MainActor.assumeIsolated {
        guard let self, self.open?.id == id else { return }
        self.closeIfDue()
      }
    }
  }

  /// Through the events API itself: a line ended by the player's dispose comes after `live` has gone.
  private func send(_ line: String) {
    events.onLog(playerId: playerId, kind: "trace", fields: ["w": line], completion: { _ in })
  }

  /// Every item's, on the posting thread for the time it was posted at; only this player's are kept.
  private func observeItems() {
    let names = [AVPlayerItem.playbackStalledNotification, AVPlayerItem.timeJumpedNotification,
                 AVPlayerItem.newAccessLogEntryNotification, AVPlayerItem.newErrorLogEntryNotification,
                 AVPlayerItem.failedToPlayToEndTimeNotification]
    tokens = names.map { name in
      NotificationCenter.default.addObserver(forName: name, object: nil, queue: nil) { [weak self] note in
        let at = CACurrentMediaTime()
        guard let item = note.object as? AVPlayerItem else { return }
        let error = note.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? NSError
        let failure = error.map { (domain: $0.domain, code: $0.code) }
        onMainActor { self?.noted(name, item: item, at: at, failure: failure) }
      }
    }
  }

  private func noted(_ name: Notification.Name, item: AVPlayerItem, at: CFTimeInterval,
                     failure: (domain: String, code: Int)?) {
    guard open != nil, let player = owner?.tracePlayer(playing: item) else { return }
    let p = serial(of: player)
    switch name {
    case AVPlayerItem.playbackStalledNotification:
      note(at, p, "stalled")
    case AVPlayerItem.timeJumpedNotification:
      note(at, p, "jumped", .ms(item.currentTime().seconds))
    case AVPlayerItem.newAccessLogEntryNotification:
      let event = item.accessLog()?.events.last
      note(at, p, "accessLog", .count(event?.numberOfDroppedVideoFrames), .count(event?.numberOfStalls))
    case AVPlayerItem.newErrorLogEntryNotification:
      let event = item.errorLog()?.events.last
      note(at, p, "errorLog", .count(event?.errorStatusCode), event.map { TraceValue.text($0.errorDomain) } ?? .null)
    default:
      note(at, p, "failedToEnd", failure.map { TraceValue.text($0.domain) } ?? .null, .count(failure?.code))
    }
  }

  private func note(_ at: CFTimeInterval, _ p: Int, _ name: String, _ args: TraceValue...) {
    open?.notes.append(TraceEntry(t: at, p: p, name: name, args: args))
  }
}

/// The trace's reads of the player's own state.
extension NativePlayer {
  fileprivate var traceScreenHz: Double { screenRefresh }

  fileprivate func traceLinkTick(_ link: CADisplayLink) {
    guard let trace else { return link.invalidate() }
    trace.noteTick(link)
    // While the hand-over's link runs, its tick samples instead, after it has read the frames it watches.
    if handOverLink == nil {
      sampleFrameProbe(shownAt: link.targetTimestamp)
      traceTick(trace, shownAt: link.targetTimestamp)
    }
    trace.closeIfDue()
  }

  private func traceTick(_ trace: PlayerTrace, shownAt: CFTimeInterval) {
    guard trace.wantsTick(at: shownAt) else { return }
    let rows = traceSnapshot(trace, at: shownAt, ticking: true)
    trace.record(rows.main, rows.next)
  }

  /// This player's row and, while a hand-over has one, the other player's: the queued one until the swap, the old one
  /// after it.
  fileprivate func traceSnapshot(_ trace: PlayerTrace, at shownAt: CFTimeInterval,
                                 ticking: Bool) -> (main: TraceRow, next: TraceRow?) {
    let top = host.layerOnTop
    let main = traceRow(trace, player, shownAt: shownAt, ticking: ticking, ready: host.playerLayer.isReadyForDisplay,
                        top: top)
    guard let other = pending.flatMap({ $0.tookOver ? $0.oldPlayer : $0.next }) else { return (main, nil) }
    return (main, traceRow(trace, other, shownAt: shownAt, ticking: ticking, ready: host.secondLayerReady, top: top))
  }

  fileprivate func tracePlayer(playing item: AVPlayerItem) -> AVPlayer? {
    [player, pending?.next, pending?.oldPlayer].lazy.compactMap { $0 }.first { $0.currentItem === item }
  }

  /// The item's time and the frame are those due on screen at `shownAt`.
  private func traceRow(_ trace: PlayerTrace, _ watched: AVPlayer, shownAt: CFTimeInterval, ticking: Bool,
                        ready: Bool?, top: Int) -> TraceRow {
    let serial = trace.serial(of: watched)
    var row = TraceRow(t: shownAt, p: serial, rate: Double(watched.rate), status: watched.timeControlStatus.rawValue,
                       reason: PlayerTrace.code(watched.reasonForWaitingToPlay), ready: ready, top: top)
    guard let item = watched.currentItem else { return row }
    trace.noteKind(serial) { NativePlayer.mediaKind(of: item).rawValue }
    var at = item.currentTime().seconds
    if let timebase = item.timebase {
      row.timebaseRate = CMTimebaseGetRate(timebase)
      if let media = Self.mediaTime(of: item, atHost: shownAt) { at = media }
    }
    if at.isFinite {
      row.itemMs = at * 1000
      let loadedEnd = item.loadedTimeRanges.map(\.timeRangeValue)
        .first { $0.start.seconds <= at + 0.1 && $0.end.seconds > at }?.end.seconds ?? at
      row.aheadMs = (loadedEnd - at) * 1000
    }
    row.keepUp = item.isPlaybackLikelyToKeepUp
    row.empty = item.isPlaybackBufferEmpty
    if let output = PlayerHostView.videoOutput(of: item) {
      row.frame = trace.frame(output, shownAt: shownAt, take: ticking && !frameWatched(item))
      row.ptsMs = trace.lastPtsMs(of: output)
    }
    return row
  }

  /// Outputs whose next frame the hand-over's watch (`primed`, the first new frame) or a held frame still have to find
  /// untaken: the trace only looks at them.
  private func frameWatched(_ item: AVPlayerItem) -> Bool {
    if let pending, !pending.tookOver, pending.item === item { return true }
    if let measure, measure.measured == nil, measure.oldItem === item || measure.newItem === item { return true }
    return host.holdsFrame && host.player?.currentItem === item
  }
}

private struct TracedPlayer {
  weak var player: AVPlayer?
  let serial: Int
}

/// What the trace knows of one video output: the frame it took last, kept for a held frame, and the hand-over's own
/// answer on its latest tick.
private struct TracedFrames {
  let output: AVPlayerItemVideoOutput
  var buffer: CVPixelBuffer?
  var pts: Double?
  var watched: (shownAt: CFTimeInterval, shown: Double?, buffer: CVPixelBuffer?)?
}

private enum TraceValue {
  case number(Double, Int)
  case text(String)
  /// Written as ms from the window's start.
  case host(CFTimeInterval)
  case null

  static func ms(_ seconds: Double) -> TraceValue { .number(seconds * 1000, 1) }
  static func time(_ time: CMTime) -> TraceValue { time.isNumeric ? .ms(time.seconds) : .null }
  static func rate(_ rate: Double) -> TraceValue { .number(rate, 2) }
  static func rate(_ rate: Float) -> TraceValue { .number(Double(rate), 2) }
  static func flag(_ on: Bool) -> TraceValue { .number(on ? 1 : 0, 0) }
  static func count(_ value: Int?) -> TraceValue { value.map { TraceValue.number(Double($0), 0) } ?? .null }
}

/// One player at one tick, or at an event. `t` is a host time until the line is written.
private struct TraceRow {
  let t: CFTimeInterval
  let p: Int
  let rate: Double
  let status: Int
  let reason: Int
  let ready: Bool?
  let top: Int
  var itemMs: Double?
  var timebaseRate: Double?
  var frame: Int?
  var ptsMs: Double?
  var aheadMs: Double?
  var keepUp: Bool?
  var empty: Bool?
}

private struct TraceEntry {
  let t: CFTimeInterval
  let p: Int
  let name: String
  let args: [TraceValue]
}

private struct TraceEvent {
  let t: CFTimeInterval
  let why: String
  let a: TraceValue
  let b: TraceValue
  let main: TraceRow
  let next: TraceRow?
}

private struct TraceWindow {
  static let columns = #"["t","p","it","tb","r","st","wr","nf","pts","ah","ku","be","rd","top"]"#

  let id: Int
  let playerId: Int64
  let why: String
  let start: CFTimeInterval
  var end: CFTimeInterval
  let thermal: Int
  let screenHz: Double
  var lastShown = -CFTimeInterval.infinity
  var lastLinkTick: CFTimeInterval?
  var events: [TraceEvent] = []
  var calls: [TraceEntry] = []
  var notes: [TraceEntry] = []
  var main: [TraceRow] = []
  var next: [TraceRow] = []
  /// Each player's item kind as first seen in the window; a load's replace call carries the new one.
  var kinds: [Int: String] = [:]
  var closedBy = ""
  var closedAt: CFTimeInterval = 0

  func json() -> String {
    var out = ""
    out.reserveCapacity(32_768)
    out += "{\"v\":1,\"id\":\(id),\"pl\":\(playerId),\"why\":"
    TraceJSON.text(why, &out)
    out += ",\"host\":"
    TraceJSON.number(start * 1000, 1, &out)
    out += ",\"ms\":"
    TraceJSON.number(ms(closedAt), 1, &out)
    out += ",\"end\":"
    TraceJSON.text(closedBy, &out)
    out += ",\"var\":{\"trace\":\(PlaybackVariants.trace)},\"th\":\(thermal),\"hz\":"
    TraceJSON.number(screenHz, 0, &out)
    out += ",\"cols\":" + Self.columns + ",\"pk\":{"
    for (index, serial) in kinds.keys.sorted().enumerated() {
      out += index == 0 ? "\"\(serial)\":" : ",\"\(serial)\":"
      TraceJSON.text(kinds[serial] ?? "", &out)
    }
    out += "},\"ev\":["
    for (index, event) in events.enumerated() {
      out += index == 0 ? "[" : ",["
      TraceJSON.number(ms(event.t), 1, &out)
      out += ","
      TraceJSON.text(event.why, &out)
      out += ","
      write(event.a, &out)
      out += ","
      write(event.b, &out)
      out += ","
      write(event.main, &out)
      out += ","
      if let next = event.next { write(next, &out) } else { out += "null" }
      out += "]"
    }
    out += "],\"calls\":"
    write(calls, &out)
    out += ",\"notes\":"
    write(notes, &out)
    out += ",\"tk\":{\"m\":"
    write(main, &out)
    out += ",\"n\":"
    write(next, &out)
    out += "}}"
    return out
  }

  private func ms(_ host: CFTimeInterval) -> Double {
    (host - start) * 1000
  }

  private func write(_ value: TraceValue, _ out: inout String) {
    switch value {
    case let .number(number, places): TraceJSON.number(number, places, &out)
    case let .text(text): TraceJSON.text(text, &out)
    case let .host(host): TraceJSON.number(ms(host), 1, &out)
    case .null: out += "null"
    }
  }

  private func write(_ entries: [TraceEntry], _ out: inout String) {
    out += "["
    for (index, entry) in entries.enumerated() {
      out += index == 0 ? "[" : ",["
      TraceJSON.number(ms(entry.t), 1, &out)
      out += ",\(entry.p),"
      TraceJSON.text(entry.name, &out)
      for arg in entry.args {
        out += ","
        write(arg, &out)
      }
      out += "]"
    }
    out += "]"
  }

  private func write(_ rows: [TraceRow], _ out: inout String) {
    out += "["
    for (index, row) in rows.enumerated() {
      if index > 0 { out += "," }
      write(row, &out)
    }
    out += "]"
  }

  /// In the order of `columns`. A frame or a layer that isn't there is "-".
  private func write(_ row: TraceRow, _ out: inout String) {
    out += "["
    TraceJSON.number(ms(row.t), 1, &out)
    out += ",\(row.p),"
    TraceJSON.number(row.itemMs, 0, &out)
    out += ","
    TraceJSON.number(row.timebaseRate, 2, &out)
    out += ","
    TraceJSON.number(row.rate, 2, &out)
    out += ",\(row.status),\(row.reason),"
    out += row.frame.map { String($0) } ?? "\"-\""
    out += ","
    TraceJSON.number(row.ptsMs, 0, &out)
    out += ","
    TraceJSON.number(row.aheadMs, 0, &out)
    out += ","
    TraceJSON.flag(row.keepUp, &out)
    out += ","
    TraceJSON.flag(row.empty, &out)
    out += ","
    out += row.ready.map { $0 ? "1" : "0" } ?? "\"-\""
    out += ",\(row.top)]"
  }
}

private enum TraceJSON {
  /// Rounded to `places` (0 to 2) decimals without trailing zeros; null when not finite.
  static func number(_ value: Double?, _ places: Int, _ out: inout String) {
    guard let value, value.isFinite, abs(value) < 1e12 else {
      out += "null"
      return
    }
    let divisor: UInt = places >= 2 ? 100 : places == 1 ? 10 : 1
    let units = Int((value * Double(divisor)).rounded())
    if units < 0 { out += "-" }
    let magnitude = units.magnitude
    out += String(magnitude / divisor)
    let fraction = magnitude % divisor
    guard fraction > 0 else { return }
    if divisor == 10 {
      out += ".\(fraction)"
    } else if fraction % 10 == 0 {
      out += ".\(fraction / 10)"
    } else {
      out += fraction < 10 ? ".0\(fraction)" : ".\(fraction)"
    }
  }

  static func text(_ value: String, _ out: inout String) {
    out += "\""
    for scalar in value.unicodeScalars {
      switch scalar {
      case "\"": out += "\\\""
      case "\\": out += "\\\\"
      default:
        if scalar.value < 0x20 {
          out += String(format: "\\u%04x", scalar.value)
        } else {
          out.unicodeScalars.append(scalar)
        }
      }
    }
    out += "\""
  }

  static func flag(_ value: Bool?, _ out: inout String) {
    out += value.map { $0 ? "1" : "0" } ?? "null"
  }
}

/// The trace's display link target, held weakly as `HandOverTick` holds its player.
@MainActor
private final class TraceTick: NSObject {
  private weak var player: NativePlayer?

  init(_ player: NativePlayer) {
    self.player = player
  }

  @objc func tick(_ link: CADisplayLink) {
    guard let player else {
      link.invalidate()
      return
    }
    player.traceLinkTick(link)
  }
}

/// Keeps an item or player alive into a later main-queue block.
private struct Kept: @unchecked Sendable {
  let object: AnyObject
}

/// AVFoundation reports KVO changes on whichever thread made them; most already arrive on the main thread,
/// where they are handled at once so the events keep their order.
func onMainActor(_ body: @escaping @MainActor () -> Void) {
  if Thread.isMainThread {
    MainActor.assumeIsolated(body)
  } else {
    DispatchQueue.main.async { MainActor.assumeIsolated(body) }
  }
}

private func ignoreReply(_ result: Result<Void, PlayerApiError>) {}
