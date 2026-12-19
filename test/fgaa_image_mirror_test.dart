import 'package:flutter_test/flutter_test.dart';
import 'package:chaldea/models/db.dart';
import 'package:chaldea/widgets/image/image_viewer.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('network images follow the Atlas mirror toggle without changing other hosts', () {
    final previous = db.settings.network.proxy.atlasAsset;
    addTearDown(() => db.settings.network.proxy.atlasAsset = previous);
    const original = 'https://static.atlasacademy.io/JP/Faces/f_10022000.png';
    const mirror = 'https://static.atlas.chaldea.center/JP/Faces/f_10022000.png';
    db.settings.network.proxy.atlasAsset = false;
    expect(CachedImage.corsProxyImage(original), original);
    db.settings.network.proxy.atlasAsset = true;
    expect(CachedImage.corsProxyImage(original), mirror);
    expect(CachedImage.corsProxyImage(mirror), mirror);
    const unrelated = 'https://example.com/image.png';
    expect(CachedImage.corsProxyImage(unrelated), unrelated);
    db.settings.network.proxy.atlasAsset = false;
    expect(CachedImage.corsProxyImage(original), original);
  });
}
