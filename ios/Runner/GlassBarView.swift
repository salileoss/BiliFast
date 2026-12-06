import Flutter
import UIKit

/// 液态玻璃底栏 for Dart's GlassBarSurface: the system's own tab bar, so the glass, the lens over the selected place
/// and the touch are iOS's. Its `items` come from Dart: `label` (drawn under the picture), `name` (read out),
/// `icon` and `selectedIcon` (PNGs drawn at `scale`), `original` (the picture keeps its colours instead of taking
/// the bar's), `selects` (false: a button, whose tap is told while the selection stays where it was) and `badge`.
///
/// Each view has its own `bilifast/glass_bar/<id>` channel. The view sends `select` with `index` and `tap`, a count
/// of its taps; Dart sends `update` with `selected`, `badges`, `tint` and the last `tap` it has heard. A `selected`
/// from before the bar's last tap is ignored, so a late echo never moves the selection back. An `update` may carry
/// `items` again, for their pictures alone.
enum GlassBarView {
  static let viewType = "bilifast/glass_bar"

  static func register(with registrar: FlutterPluginRegistrar) {
    // Eager: a touch Flutter gives to something drawn over the bar (a sheet, a dialog) never reaches the bar too.
    registrar.register(GlassBarFactory(messenger: registrar.messenger()), withId: viewType,
                       gestureRecognizersBlockingPolicy: FlutterPlatformViewGestureRecognizersBlockingPolicyEager)
  }
}

final class GlassBarFactory: NSObject, FlutterPlatformViewFactory {
  private let messenger: FlutterBinaryMessenger

  init(messenger: FlutterBinaryMessenger) {
    self.messenger = messenger
    super.init()
  }

  func create(withFrame frame: CGRect, viewIdentifier viewId: Int64, arguments args: Any?) -> FlutterPlatformView {
    let params = args as? [String: Any] ?? [:]
    let channel = FlutterMethodChannel(name: "\(GlassBarView.viewType)/\(viewId)", binaryMessenger: messenger)
    let host: GlassBarHostView = MainActor.assumeIsolated {
      GlassBarHostView(frame: frame, params: params, channel: channel)
    }
    return GlassBarPlatformView(host: host)
  }

  func createArgsCodec() -> FlutterMessageCodec & NSObjectProtocol {
    FlutterStandardMessageCodec.sharedInstance()
  }
}

final class GlassBarPlatformView: NSObject, FlutterPlatformView {
  private let host: GlassBarHostView

  init(host: GlassBarHostView) {
    self.host = host
    super.init()
  }

  func view() -> UIView {
    host
  }

  /// iOS platform views get no dispose call: the engine releases this object, and the channel's handler goes with it.
  deinit {
    let host = self.host
    DispatchQueue.main.async {
      MainActor.assumeIsolated { host.tearDown() }
    }
  }
}

/// The capsule sits `inset` inside the view on every side: the lens and the bar itself grow past the capsule under a
/// finger, and Flutter clips a platform view to its bounds. A tab bar keeps its capsule `margin` inside its own
/// sides and bottom, so the bar is laid out that much larger than the capsule. It sets no interface style, so it
/// follows the window's (深色模式).
final class GlassBarHostView: UIView, UITabBarDelegate {
  private let bar = UITabBar()
  private let channel: FlutterMethodChannel
  private let inset: CGFloat
  private let margin: CGFloat
  private var selects: [Bool] = []
  /// Over each place that selects nothing: it takes the tap before the bar would move its selection there.
  private var buttons: [Int: UIControl] = [:]
  private var selected = 0
  private var taps = 0

  init(frame: CGRect, params: [String: Any], channel: FlutterMethodChannel) {
    self.channel = channel
    inset = max(CGFloat((params["inset"] as? NSNumber)?.doubleValue ?? 0), 0)
    margin = max(CGFloat((params["margin"] as? NSNumber)?.doubleValue ?? 0), 0)
    super.init(frame: frame)
    backgroundColor = .clear
    isOpaque = false
    clipsToBounds = false
    let entries = params["items"] as? [[String: Any]] ?? []
    selects = entries.map { ($0["selects"] as? NSNumber)?.boolValue ?? true }
    bar.items = entries.map(Self.item)
    bar.delegate = self
    addSubview(bar)
    for (index, entry) in entries.enumerated() where !selects[index] {
      let button = UIControl()
      button.tag = index
      button.isAccessibilityElement = true
      button.accessibilityTraits = .button
      button.accessibilityLabel = entry["name"] as? String
      button.addTarget(self, action: #selector(pressed(_:)), for: .touchUpInside)
      addSubview(button)
      buttons[index] = button
    }
    apply(params, tap: 0)
    channel.setMethodCallHandler { [weak self] call, result in
      guard call.method == "update" else {
        result(FlutterMethodNotImplemented)
        return
      }
      guard let values = call.arguments as? [String: Any] else {
        result(FlutterError(code: "bad_args", message: "update takes a map", details: nil))
        return
      }
      let tap = (values["tap"] as? NSNumber)?.intValue ?? 0
      MainActor.assumeIsolated { self?.apply(values, tap: tap) }
      result(nil)
    }
  }

  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  func tearDown() {
    channel.setMethodCallHandler(nil)
    bar.delegate = nil
  }

  private static func item(_ entry: [String: Any]) -> UITabBarItem {
    let scale = CGFloat((entry["scale"] as? NSNumber)?.doubleValue ?? 1)
    let original = (entry["original"] as? NSNumber)?.boolValue ?? false
    func picture(_ key: String) -> UIImage? {
      guard let data = (entry[key] as? FlutterStandardTypedData)?.data else { return nil }
      return UIImage(data: data, scale: scale)?.withRenderingMode(original ? .alwaysOriginal : .alwaysTemplate)
    }
    let item = UITabBarItem(title: entry["label"] as? String, image: picture("icon"),
                            selectedImage: picture("selectedIcon"))
    item.badgeValue = entry["badge"] as? String
    for state in [UIControl.State.normal, .selected] {
      item.setBadgeTextAttributes([.font: badgeFont], for: state)
    }
    item.accessibilityLabel = entry["name"] as? String
    return item
  }

  /// The system's count is about 22 pt across, as wide as the picture beside it; the official bar's is about 14.
  /// A badge takes its size from its text, so the font is all that changes: pictures and labels keep theirs.
  private static let badgeFont = UIFont.systemFont(ofSize: 10, weight: .medium)

  private func apply(_ values: [String: Any], tap: Int) {
    if let tint = (values["tint"] as? NSNumber)?.uint32Value {
      bar.tintColor = UIColor(red: CGFloat((tint >> 16) & 0xFF) / 255, green: CGFloat((tint >> 8) & 0xFF) / 255,
                              blue: CGFloat(tint & 0xFF) / 255, alpha: CGFloat((tint >> 24) & 0xFF) / 255)
    }
    let items = bar.items ?? []
    if let entries = values["items"] as? [[String: Any]] {
      for (item, entry) in zip(items, entries) {
        let drawn = Self.item(entry)
        item.image = drawn.image
        item.selectedImage = drawn.selectedImage
      }
    }
    if let badges = values["badges"] as? [Any] {
      for (item, badge) in zip(items, badges) {
        item.badgeValue = badge as? String
      }
    }
    if let index = (values["selected"] as? NSNumber)?.intValue, items.indices.contains(index), tap == taps {
      selected = index
      if bar.selectedItem !== items[index] { bar.selectedItem = items[index] }
    }
  }

  func tabBar(_ tabBar: UITabBar, didSelect item: UITabBarItem) {
    guard let index = tabBar.items?.firstIndex(of: item) else { return }
    taps += 1
    if selects.indices.contains(index), !selects[index] {
      // The lens was let go over a button. Put back only once the bar has settled there: set sooner, the
      // selection stays on the button.
      let back = selected
      let tap = taps
      DispatchQueue.main.asyncAfter(deadline: .now() + Self.settle) { [weak self] in
        guard let self, self.taps == tap, let items = self.bar.items, items.indices.contains(back) else { return }
        self.bar.selectedItem = items[back]
      }
    } else {
      selected = index
    }
    channel.invokeMethod("select", arguments: ["index": index, "tap": taps])
  }

  private static let settle: TimeInterval = 0.5

  @objc private func pressed(_ button: UIControl) {
    channel.invokeMethod("select", arguments: ["index": button.tag, "tap": taps])
  }

  override func layoutSubviews() {
    super.layoutSubviews()
    // The first layout can come at a zero size, smaller than the insets.
    let capsule = CGRect(x: bounds.minX + inset, y: bounds.minY + inset,
                         width: max(bounds.width - 2 * inset, 0), height: max(bounds.height - 2 * inset, 0))
    bar.frame = CGRect(x: capsule.minX - margin, y: capsule.minY,
                       width: capsule.width + 2 * margin, height: capsule.height + margin)
    let places = CGFloat(max(selects.count, 1))
    for (index, button) in buttons {
      button.frame = CGRect(x: capsule.minX + capsule.width * CGFloat(index) / places, y: capsule.minY,
                            width: capsule.width / places, height: capsule.height)
    }
  }
}
