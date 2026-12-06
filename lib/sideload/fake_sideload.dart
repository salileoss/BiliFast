import 'sideload_links.dart';
import 'sideload_model.dart';
import 'sideload_store.dart';

/// `--fake-sideload` on the PC: an install whose signature lapses in five hours with a newer release out, so 设置's 签名
/// section, the launch's reminder question and 首页's banners can be pressed on Windows: the expiry banner first,
/// then, after its ✕, the release banner, whose tap opens the change list. Nothing reaches GitHub or iOS.
SideloadModel fakeSideloadModel({FakeReminderHost? reminders, DateTime Function()? now}) {
  final clock = now ?? DateTime.now;
  return SideloadModel(
    source: FixedSignature(SignatureInfo(expires: clock().add(const Duration(hours: 5)))),
    feed: FixedReleaseFeed(
      ReleaseInfo(
        version: '1.3.0',
        build: 99,
        page: Uri.parse(releasesPage),
        notes: const ['收藏夹、稍后再看可以连续播放：正序、倒序、随机，收藏夹 ⋮ 里新增播放全部', '点一下进度条就能跳转', '修复左右切换时容易误触的问题'],
      ),
    ),
    reminders: reminders ?? FakeReminderHost(),
    store: SideloadStore.memory(),
    // Its own build rather than this one's, so the release is newer whatever is built.
    version: '1.3.0',
    build: '7',
    now: clock,
  );
}

final class FixedSignature implements SignatureSource {
  const FixedSignature(this.info);

  final SignatureInfo? info;

  @override
  Future<SignatureInfo?> read() async => info;
}

final class FixedReleaseFeed implements ReleaseFeed {
  FixedReleaseFeed(this.release);

  final ReleaseInfo? release;
  var asked = 0;

  @override
  Future<ReleaseInfo?> latest() async {
    asked++;
    return release;
  }
}

/// Grants permission (unless [grants] is false) and records what it was asked. With [grants] false it also refuses
/// to schedule, as iOS does once the app's notifications are off.
final class FakeReminderHost implements ReminderHost {
  FakeReminderHost({this.grants = true});

  bool grants;
  var permissionAsks = 0;
  final schedules = <({DateTime at, String title, String body})>[];
  var cancels = 0;

  @override
  Future<bool> requestPermission() async {
    permissionAsks++;
    return grants;
  }

  @override
  Future<bool> schedule(DateTime at, String title, String body) async {
    if (!grants) return false;
    schedules.add((at: at, title: title, body: body));
    return true;
  }

  @override
  Future<void> cancel() async {
    cancels++;
  }
}
