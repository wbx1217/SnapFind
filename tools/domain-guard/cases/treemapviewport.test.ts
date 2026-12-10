import {
  buildBreadcrumbs, clampView, easeInOutCubic, easeOutCubic, findDeepestDirTile, hitTestTile,
  lerpRect, lerpView, normalizeWheelSteps, parentPathOf, screenToBase, shouldDrillByCoverage,
  shouldDrillThrough, shouldStepBack, tileMatchesQuery, viewFromRect, zoomAt
} from '../.build/domain/TreemapViewport.ts';
import type { TreemapTileView, ViewTransform } from '../.build/domain/TreemapViewport.ts';
import { describe, it, expect } from '../harness.ts';

function tile(patch: Partial<TreemapTileView>): TreemapTileView {
  return {
    id: '', name: '', path: '', parentPath: '', isDir: false, isOthers: false,
    othersCount: 0, kind: 1, bytes: '0', files: 0, depth: 0, subdivided: false,
    x: 0, y: 0, w: 0, h: 0, hasHeader: false, hx: 0, hy: 0, hw: 0, hh: 0,
    ...patch
  };
}

describe('TreemapViewport / 相机', () => {
  it('clampView 把 scale 夹进 [1, maxScale]', () => {
    expect(clampView({ scale: 0.4, ox: 0, oy: 0 }, 800, 600, 8).scale).assertEqual(1);
    expect(clampView({ scale: 12, ox: 0, oy: 0 }, 800, 600, 8).scale).assertEqual(8);
  });

  it('clampView 把 origin 夹到可见矩形不越界', () => {
    const v: ViewTransform = clampView({ scale: 2, ox: 999, oy: -50 }, 800, 600, 8);
    expect(v.ox).assertEqual(400); // 800 - 800/2
    expect(v.oy).assertEqual(0);
  });

  it('screenToBase 遵循 screen=(base-origin)*scale', () => {
    const base = screenToBase({ scale: 2, ox: 100, oy: 75 }, 200, 150);
    expect(base.x).assertEqual(200);
    expect(base.y).assertEqual(150);
  });

  it('zoomAt 保持光标下的 base 点不动', () => {
    const v: ViewTransform = { scale: 1, ox: 0, oy: 0 };
    const next: ViewTransform = zoomAt(v, 200, 150, 2, 800, 600, 8);
    expect(next.scale).assertEqual(2);
    expect(next.ox).assertEqual(100);
    expect(next.oy).assertEqual(75);
    const base = screenToBase(next, 200, 150);
    expect(base.x).assertEqual(200);
    expect(base.y).assertEqual(150);
  });

  it('zoomAt 缩到 1 倍后 origin 归零', () => {
    const next: ViewTransform = zoomAt({ scale: 1, ox: 100, oy: 75 }, 200, 150, 0.5, 800, 600, 8);
    expect(next.scale).assertEqual(1);
    expect(next.ox).assertEqual(0);
    expect(next.oy).assertEqual(0);
  });
});

describe('TreemapViewport / 命中测试', () => {
  const parent: TreemapTileView = tile({
    id: '/a', name: 'a', path: '/a', isDir: true, depth: 0,
    subdivided: true, x: 0, y: 0, w: 400, h: 400,
    hasHeader: true, hx: 0, hy: 0, hw: 400, hh: 20
  });
  const child: TreemapTileView = tile({
    id: '/a/file.txt', name: 'file.txt', path: '/a/file.txt', parentPath: '/a',
    depth: 1, x: 10, y: 30, w: 100, h: 100
  });

  it('hitTestTile 命中叶子', () => {
    const hit = hitTestTile([parent, child], 50, 80);
    expect(hit === null ? '' : hit.id).assertEqual('/a/file.txt');
  });

  it('hitTestTile 命中父目录标题带', () => {
    const hit = hitTestTile([parent, child], 200, 10);
    expect(hit === null ? '' : hit.id).assertEqual('/a');
  });

  it('hitTestTile 不把细分父目录的 padding 当成父目录', () => {
    expect(hitTestTile([parent, child], 5, 25) === null).assertTrue();
  });

  it('findDeepestDirTile 在叶子上返回其所在的最深目录（按完整矩形，不限标题带）', () => {
    const hit = findDeepestDirTile([parent, child], 50, 80);
    expect(hit === null ? '' : hit.id).assertEqual('/a');
  });

  it('findDeepestDirTile 在目录标题带上返回该目录', () => {
    const hit = findDeepestDirTile([parent, child], 200, 10);
    expect(hit === null ? '' : hit.id).assertEqual('/a');
  });

  it('findDeepestDirTile 倒序命中深度优先输出中的最深层目录', () => {
    const nested: TreemapTileView = tile({
      id: '/a/sub', name: 'sub', path: '/a/sub', isDir: true, depth: 1,
      subdivided: true, x: 10, y: 30, w: 200, h: 200,
      hasHeader: true, hx: 10, hy: 30, hw: 200, hh: 20
    });
    const deepLeaf: TreemapTileView = tile({
      id: '/a/sub/x.txt', name: 'x.txt', path: '/a/sub/x.txt', parentPath: '/a/sub',
      depth: 2, x: 20, y: 60, w: 50, h: 50
    });
    const tiles: TreemapTileView[] = [parent, nested, deepLeaf, child];
    const deep = findDeepestDirTile(tiles, 30, 70);
    expect(deep === null ? '' : deep.id).assertEqual('/a/sub');
    const shallow = findDeepestDirTile(tiles, 350, 350);
    expect(shallow === null ? '' : shallow.id).assertEqual('/a');
    expect(findDeepestDirTile(tiles, 500, 500) === null).assertTrue();
  });

  it('findDeepestDirTile 忽略 Others 与叶子瓦片', () => {
    const others: TreemapTileView = tile({
      id: '/a::others', name: '其余', path: '/a', isDir: false, isOthers: true,
      x: 500, y: 500, w: 80, h: 80
    });
    expect(findDeepestDirTile([parent, child, others], 520, 520) === null).assertTrue();
  });
});

describe('TreemapViewport / 面包屑与过滤', () => {
  it('buildBreadcrumbs 首项固定为全部目录', () => {
    const crumbs = buildBreadcrumbs('', []);
    expect(crumbs.length).assertEqual(1);
    expect(crumbs[0].path).assertEqual('');
    expect(crumbs[0].name).assertEqual('全部目录');
  });

  it('buildBreadcrumbs 按已索引根压缩前缀', () => {
    const crumbs = buildBreadcrumbs('/u/Documents/2026/报告', ['/u/Documents']);
    expect(crumbs.map((c): string => c.path)).assertArray([
      '', '/u/Documents', '/u/Documents/2026', '/u/Documents/2026/报告'
    ]);
    expect(crumbs[1].name).assertEqual('Documents');
  });

  it('buildBreadcrumbs 无匹配根时逐段展开', () => {
    const crumbs = buildBreadcrumbs('/u/Download/a', ['/u/Documents']);
    expect(crumbs.map((c): string => c.path)).assertArray(['', '/u', '/u/Download', '/u/Download/a']);
  });

  it('buildBreadcrumbs 根路径自身只产生一个目录项', () => {
    const crumbs = buildBreadcrumbs('/u/Documents/', ['/u/Documents']);
    expect(crumbs.map((c): string => c.path)).assertArray(['', '/u/Documents']);
  });

  it('tileMatchesQuery 同时遵守关键词与分类掩码', () => {
    const photo: TreemapTileView = tile({ name: 'Photo.PNG', kind: 1 << 1 });
    expect(tileMatchesQuery(photo, 'photo', 0xFFFFFFFF)).assertTrue();
    expect(tileMatchesQuery(photo, 'PHOTO', 1 << 1)).assertTrue();
    expect(tileMatchesQuery(photo, '', 1 << 1)).assertTrue();
    expect(tileMatchesQuery(photo, 'video', 0xFFFFFFFF)).assertFalse();
    expect(tileMatchesQuery(photo, 'photo', 1 << 5)).assertFalse();
  });
});

describe('TreemapViewport / M4 动效与滚轮', () => {
  it('缓动函数端点与中点正确', () => {
    expect(easeOutCubic(0)).assertEqual(0);
    expect(easeOutCubic(1)).assertEqual(1);
    expect(easeOutCubic(0.5)).assertEqual(0.875);
    expect(easeInOutCubic(0)).assertEqual(0);
    expect(easeInOutCubic(0.5)).assertEqual(0.5);
    expect(easeInOutCubic(1)).assertEqual(1);
  });

  it('lerpView 与 lerpRect 在 t=0/1 取端点，0.5 取中点', () => {
    const a: ViewTransform = { scale: 1, ox: 0, oy: 0 };
    const b: ViewTransform = { scale: 3, ox: 200, oy: 100 };
    const atStart = lerpView(a, b, 0);
    const atEnd = lerpView(a, b, 1);
    expect(atStart.scale).assertEqual(1);
    expect(atStart.ox).assertEqual(0);
    expect(atEnd.scale).assertEqual(3);
    expect(atEnd.ox).assertEqual(200);
    const mid = lerpView(a, b, 0.5);
    expect(mid.scale).assertEqual(2);
    expect(mid.ox).assertEqual(100);
    const rect = lerpRect({ x: 0, y: 0, w: 100, h: 50 }, { x: 200, y: 100, w: 300, h: 150 }, 0.5);
    expect(rect.x).assertEqual(100);
    expect(rect.w).assertEqual(200);
  });

  it('viewFromRect 把新布局映射到旧瓦片矩形', () => {
    const v: ViewTransform = viewFromRect({ x: 100, y: 50, w: 400, h: 300 }, 800, 600);
    expect(v.scale).assertEqual(0.5);
    expect(v.ox).assertEqual(-200);
    expect(v.oy).assertEqual(-100);
    // base (0,0) 落在矩形左上角，(800,600) 落在右下角。
    expect((0 - v.ox) * v.scale).assertEqual(100);
    expect((800 - v.ox) * v.scale).assertEqual(500);
  });

  it('normalizeWheelSteps 区分滚轮步距与触控板连续滚动', () => {
    expect(normalizeWheelSteps(-120, 120)).assertEqual(-1);
    expect(normalizeWheelSteps(120, 120)).assertEqual(1);
    expect(normalizeWheelSteps(-30, 0)).assertEqual(-0.25);
    expect(normalizeWheelSteps(Number.NaN, 120)).assertEqual(0);
    expect(normalizeWheelSteps(-1200, 120)).assertEqual(-1.5);
  });

  it('穿层阈值同时检查倍率、目录与冷却', () => {
    expect(shouldDrillThrough(1.85, true, false)).assertTrue();
    expect(shouldDrillThrough(1.75, true, false)).assertTrue();
    expect(shouldDrillThrough(1.74, true, false)).assertFalse();
    expect(shouldDrillThrough(1.85, false, false)).assertFalse();
    expect(shouldDrillThrough(1.85, true, true)).assertFalse();
  });

  it('几何占比穿层：大目录需至少放大到 1.45×，小目录需放大到铺满占比或保底倍率', () => {
    expect(shouldDrillByCoverage(1.25, 700, 400, 1000, 600, false)).assertFalse();
    expect(shouldDrillByCoverage(1.5, 700, 400, 1000, 600, false)).assertTrue();
    expect(shouldDrillByCoverage(1.8, 150, 100, 1000, 600, false)).assertFalse();
    expect(shouldDrillByCoverage(3.2, 150, 100, 1000, 600, false)).assertTrue();
    expect(shouldDrillByCoverage(2.0, 700, 400, 1000, 600, true)).assertFalse();
  });

  it('回退阈值要求归位后继续下滚累计两格', () => {
    expect(shouldStepBack(1, 2, false)).assertTrue();
    expect(shouldStepBack(1.03, 1, false)).assertFalse();
    expect(shouldStepBack(1.04, 3, false)).assertFalse();
    expect(shouldStepBack(1, 2, true)).assertFalse();
  });

  it('parentPathOf 与面包屑共用压缩规则', () => {
    expect(parentPathOf('/a/b/c', [])).assertEqual('/a/b');
    expect(parentPathOf('/u/Documents/2026/报告', ['/u/Documents'])).assertEqual('/u/Documents/2026');
    expect(parentPathOf('/a', ['/a'])).assertEqual('');
    expect(parentPathOf('', [])).assertEqual('');
  });
});
