import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:recording_card/core/models/record.dart';
import 'package:recording_card/core/storage/storage.dart';
import 'package:recording_card/core/store/app_store.dart';
import 'package:recording_card/services/photos/photo_library_service.dart';

Map<String, dynamic> _history() => {
  'stack': [
    {'t': 'detail', 'id': 'kept'},
  ],
  'sums': [
    {
      'id': 'summary',
      'time': '10:05',
      'srcIds': ['kept'],
      'title': '上周的讨论',
      'ft': '下次碰面先确认交接时间。',
    },
  ],
  'photos': {
    'kept': [
      {
        'id': 'photo',
        't': '10:03',
        'p': '/old/Library/Application Support/photos/1.jpg',
      },
    ],
  },
  'spkAliases': {'speaker': '阿陈'},
  'deletedEvIds': ['removed'],
};

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('覆盖更新后同步显示偏好，不得以空状态覆盖历史、照片和删除标记', () async {
    final json = JsonStore(store: InMemoryStore());
    await json.write('route', _history());
    final store = AppStore(jsonStore: json, events: const []);
    addTearDown(store.dispose);

    // main 中先同步用户偏好，等鉴权恢复后才会进入 AppStore.init。
    store.setShowTrivialClusters(true);
    // 认证状态可能在恢复期间发生变化并重置导航。
    store.go(RootTab.timeline);
    await store.pendingPersist;
    expect(await json.read('route'), _history());
    await store.init();
    expect(store.showTrivialClusters, isTrue);
    expect(store.summaries.single.fullText, '下次碰面先确认交接时间。');
    expect(store.eventPhotos['kept']!.single.id, 'photo');
    expect(store.exportState()['spkAliases'], {'speaker': '阿陈'});
    expect(store.exportState()['deletedEvIds'], ['removed']);
    store.go(RootTab.timeline);
    await store.pendingPersist;
    final next = AppStore(jsonStore: json, events: const []);
    addTearDown(next.dispose);
    await next.init();
    expect(next.summaries.single.id, 'summary');
    expect(next.exportState()['deletedEvIds'], ['removed']);
  });

  test('更新后照片仍指向当前容器，保留排除标记和外部路径', () async {
    final root = await Directory.systemTemp.createTemp('rc-upgrade-');
    addTearDown(() => root.delete(recursive: true));
    final dir = await Directory(
      '${root.path}/new/Library/Application Support/photos',
    ).create(recursive: true);
    final file = await File('${dir.path}/1.jpg').writeAsBytes([1, 2, 3]);
    final json = JsonStore(store: InMemoryStore());
    final history = _history();
    final photos = history['photos']['kept'] as List;
    photos.first['ms'] = '1700000000000';
    history['photos'] = {
      'kept': [
        {...photos.first as Map, 'ex': true},
        {'id': 'other', 'p': '/other/image.jpg'},
      ],
    };
    await json.write('route', history);
    final store = AppStore(jsonStore: json, events: const [])
      ..photoLibrary = PhotoLibraryService(directoryOverride: () async => dir);
    addTearDown(store.dispose);
    await store.init();
    final kept = store.eventPhotos['kept']!;
    expect(kept.first.path, file.path);
    expect(await File(kept.first.path).readAsBytes(), [1, 2, 3]);
    expect(kept.first.excluded, isTrue);
    expect(kept.first.capturedAtMs, 1700000000000);
    expect(kept.last.path, '/other/image.jpg');
    store.go(RootTab.setting);
    await store.pendingPersist;
    expect((await json.read('route'))!['photos']['kept'][0]['p'], file.path);
  });

  test('删除操作返回后立即重启，删除标记仍然存在', () async {
    final json = JsonStore(store: InMemoryStore());
    await json.write('route', _history());
    final store = AppStore(jsonStore: json, events: const []);
    addTearDown(store.dispose);
    await store.init();
    await store.deleteEvents(['kept']);
    final saved = await json.read('route');
    expect(saved!['deletedEvIds'], containsAll(['removed', 'kept']));
  });

  test('半截历史文件在下一次导航前隔离保留，后续有效历史可以正常写回', () async {
    final prefs = InMemoryStore();
    final json = JsonStore(store: prefs);
    const raw = '{"sums":[{"id":"partial","ft":"可恢复的正文';
    await prefs.setString(json.keyFor('route'), raw);
    final store = AppStore(jsonStore: json, events: const []);
    addTearDown(store.dispose);
    await store.init();
    store.restoreState(_history());
    store.go(RootTab.timeline);
    await store.pendingPersist;
    expect(await prefs.getString(json.keyFor('route_unreadable')), raw);
    expect((await json.read('route'))!['sums'].single['id'], 'summary');
  });

  test('单个旧总结或路由字段异常不应阻止其余历史加载', () async {
    final json = JsonStore(store: InMemoryStore());
    final history = _history();
    history['sums'] = [
      {'id': 'broken'},
      ...history['sums'] as List,
    ];
    history['stack'] = [
      {'t': 'detail'},
      ...history['stack'] as List,
    ];
    await json.write('route', history);
    final store = AppStore(jsonStore: json, events: const <RecordEvent>[]);
    addTearDown(store.dispose);
    await store.init();
    expect(store.summaries.single.id, 'summary');
    expect(store.subStack, [const RouteEntry('detail', 'kept')]);
    expect(store.exportState()['deletedEvIds'], ['removed']);
    store.go(RootTab.setting);
    await store.pendingPersist;
    expect(
      (await json.read('route'))!['sums'],
      contains(equals({'id': 'broken'})),
    );
    await store.refreshSummariesOnly();
    expect(store.summaries.single.id, 'summary');
  });
}
