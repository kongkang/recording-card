// 录音卡原型验收脚本：窄屏 390×844 @2x + 宽屏双栏检查；本地 file://，断言无网络请求、无 JS 异常。
// 运行：cd prototype && npm install && node verify.cjs
const fs = require('node:fs');
const path = require('node:path');
const { pathToFileURL } = require('node:url');
const assert = require('node:assert/strict');


// 在两个版本的独立全新存储运行。通过与用户相同的入口进入时间线，不写入录音或调用模型。
async function verifyTimelineLessonInPage(isCurrent = false) {
  const otherKey = isCurrent ? 'rc-recorder-v1' : 'rc-recorder-cur-v1';
  const otherBefore = localStorage.getItem(otherKey);
  const el = id => document.querySelector('[data-testid="' + id + '"]');
  const tap = id => el(id).click();
  const visible = id => el(id).getBoundingClientRect().width > 0;
  const lesson = el('learn-timeline');
  let checks = 0;
  function check(ok, title) {
    if (!ok) throw new Error('首次体验 · ' + title);
    checks++;
  }
  const ids = () => EVENTS.map(e => e.id).sort().join('|');
  const sums = () => summaries.filter(s => s.state === 'done').map(s => s.id).sort().join('|');
  const before = [ids(), sums(), JSON.stringify(takeOutput())];
  check(recorderPrefs.mode === 'demand' && !recorderPrefs.learned, '新用户默认按需录音');
  check(visible('take-toggle') && visible('take-list') && !visible('summary-start'), '首页可录音和查历史，不露出时间线控件');
  check(!lesson.open && !el('day-review').open, '不弹教学或付费操作');
  const ownBefore = localStorage.getItem(recorderPrefsKey);
  const takesBefore = sessionStorage.getItem(takeHistoryKey);
  try {
    localStorage.removeItem(recorderPrefsKey);
    sessionStorage.setItem(takeHistoryKey, '[]');
    check(loadRecorderPrefs().mode === 'timeline', '只有历史录音时沿用旧首页');
    localStorage.setItem(recorderPrefsKey, JSON.stringify({mode:'timeline', original:true, summary:false}));
    const old = loadRecorderPrefs();
    check(old.mode === 'timeline' && old.learned && !old.focus && old.original && !old.summary, '旧版时间线与转写偏好保留');
    localStorage.setItem(recorderPrefsKey, JSON.stringify({mode:'demand'}));
    check(loadRecorderPrefs().mode === 'demand' && !loadRecorderPrefs().learned, '老用户已选择按需录音');
  } finally {
    if (takesBefore === null) sessionStorage.removeItem(takeHistoryKey);
    else sessionStorage.setItem(takeHistoryKey, takesBefore);
    localStorage.setItem(recorderPrefsKey, ownBefore);
  }
  tap('demand-settings');
  check(el('nt-learn') && el('nt-item-timeline') && !visible('try-focus'), '首次体验进度与入口');
  check(el('mode-demand').getAttribute('aria-pressed') === 'true', '设置选中按需录音');
  tap('mode-timeline');
  check(lesson.open && el('learn-enable').disabled && el('learn-trace').hidden, '先体验，不能跳过核对');
  tap('learn-enable');
  check(recorderPrefs.mode === 'demand', '未学习不切换');
  tap('learn-stay');
  check(!lesson.open && recorderPrefs.mode === 'demand', '退出不改变选择');
  tap('mode-timeline');
  tap('learn-source');
  check(visible('learn-trace') && el('learn-trace').textContent.includes('周五') && !el('learn-enable').disabled, '核对两句原话');
  tap('learn-close');
  tap('mode-timeline');
  check(el('learn-enable').disabled, '关闭示例没有偷偷升级');
  tap('learn-source');
  const wasRecording = phoneRec.on;
  phoneRec.on = true;
  tap('learn-enable');
  check(lesson.open && recorderPrefs.mode === 'demand' && !document.getElementById('learn-error').hidden, '体验中开始录音仍锁定');
  phoneRec.on = wasRecording;
  const write = Storage.prototype.setItem;
  try {
    Storage.prototype.setItem = function(key, value) {
      if (key === recorderPrefsKey) throw new Error('测试存储不可用');
      return write.call(this, key, value);
    };
    tap('learn-enable');
    check(lesson.open && recorderPrefs.mode === 'demand' && document.getElementById('learn-error').textContent.includes('无法保存'), '保存失败仍可原地重试');
  } finally {
    Storage.prototype.setItem = write;
  }
  tap('learn-enable');
  check(!lesson.open && recorderPrefs.mode === 'timeline' && recorderPrefs.learned, '本人确认后才启用');
  check(visible('focus-home') && visible('focus-row-0') && !visible('summary-start'), '简洁首页默认收起复杂操作');
  check(!el('day-review').open && !summaries.some(s=>s.geminiDay), '升级不触发整理');
  check(loadRecorderPrefs().mode === 'timeline' && loadRecorderPrefs().learned, '学习与选择持久化');
  tap('focus-row-0');
  check(subStack.at(-1).t === 'detail', '录音可直接找回');
  goBack();
  tap('focus-lead');
  check(el('day-review').open && !summaries.some(s=>s.geminiDay), '首次整理仍要确认发送范围');
  tap('day-close');
  await new Promise(resolve => requestAnimationFrame(() => requestAnimationFrame(resolve)));
  check(visible('focus-home') && !selMode, '取消后直接回到简洁首页');
  tap('focus-expand');
  check(visible('summary-start') && visible('focus-return'), '一键展开完整时间线');
  tap('focus-return');
  check(visible('focus-home'), '可回简洁首页');
  tap('nav-setting');
  tap('mode-demand');
  check(recorderPrefs.mode === 'demand' && recorderPrefs.learned, '可随时切回按需录音');
  tap('mode-timeline');
  check(!lesson.open && recorderPrefs.mode === 'timeline', '已学过不重复打扰');
  tap('nav-timeline');
  tap('focus-expand');
  check(ids() === before[0] && sums() === before[1] && JSON.stringify(takeOutput()) === before[2], '原录音、总结和整理偏好均保留');
  check(localStorage.getItem(otherKey) === otherBefore, '不改动另一版本的录音模式');
  return checks;
}

// 仅依赖页面 DOM 的双版本验收，也可在隔离预览页中直接执行。
async function verifyGeminiDayInPage(isCurrent) {
  const q = selector => document.querySelector(selector);
  const test = name => q('[data-testid="' + name + '"]');
  const click = name => test(name).click();
  const chip = name => q('#rangebar [data-r="' + name + '"]').click();
  const dayCards = () => summaries.filter(s => s.geminiDay);
  const done = () => dayCards().filter(s => s.state === 'done');
  const frame = () => new Promise(resolve => requestAnimationFrame(() => requestAnimationFrame(resolve)));
  const waitResult = async () => {
    const stop = Date.now() + 5500;
    while (Date.now() < stop && !test('day-overview')) await new Promise(resolve => setTimeout(resolve, 100));
    check(test('day-overview') && curSum.state === 'done', '完整结果在同页展示');
  };
  let checks = 0;
  function check(value, message) {
    if (!value) throw new Error('全天整理 · ' + message);
    checks++;
  }
  function fits(el) {
    const r = el.getBoundingClientRect();
    return r.width > 0 && r.left >= -1 && r.right <= innerWidth + 1;
  }

  check(test('nc-btn').textContent.trim() === 'NC·1' && test('nt-btn').textContent.trim() === 'NT·7', '顶栏项目数');
  check(!!q('.tbc-badge') !== isCurrent, '目标版保留独有标记');
  check(!dayCards().length && !test('day-review').open, '打开时间线不会触发整理');
  click('summary-start');
  check(fits(test('day-entry')) && test('day-entry').querySelector('.nt-badge'), '选择页入口与 NT 徽标');
  chip('today');
  const count = selIds.size;
  check(count >= 3 && !selIds.has('e_triv2') && !dayCards().length, '今日先选择可见记录，不直接执行');
  check(fits(test('card-e1').querySelector('.pc')), '选择后记录正文不溢出');
  click('card-e1');
  click('card-e1');
  check(selIds.size === count && test('day-entry').hidden && !GeminiDay.selected, '手选凑齐相同数量仍为普通总结');
  for (const range of ['week','month']) {
    chip(range);
    check(!GeminiDay.selected && test('generate-summary').textContent === '生成总结', range + ' 维持原路径');
  }
  chip('today');
  click('generate-summary');
  const review = test('day-review');
  check(review.open && fits(review) && fits(test('day-confirm')), '确认范围，无横向截断');
  check(review.textContent.includes('Gemini 3.8 Flash') && review.textContent.includes('录音、图片和声纹留在本机'), '说明模型与上传边界');
  q('.gd-scope summary').click();
  check(review.querySelectorAll('li').length === count + 2 && review.querySelectorAll('li em').length === 2, '仅额外纳入两段折叠短句');
  check(review.textContent.includes('10:38') && !review.textContent.includes('与运维确认发布窗口'), '无跨日记录');
  click('day-manual');
  check(!review.open && selIds.size === count && !GeminiDay.selected && !dayCards().length, '改手选不发起请求，不改变勾选');
  chip('none');
  check(!test('day-entry').hidden && q('#gen-btn2').disabled, '清除后可以重新选择');
  click('day-entry');
  click('day-close');
  check(!review.open && !dayCards().length, '关闭不执行');
  agCfg.localOnlyLock = true;
  click('generate-summary');
  check(test('day-notice').textContent.includes('仅本机') && !test('day-scope'), '仅本机锁禁止云整理');
  click('day-close');
  agCfg.localOnlyLock = false;
  agCfg.auth = false;
  click('generate-summary');
  check(test('day-confirm').textContent === '去登录' && !dayCards().length, '未登录不提交');
  click('day-close');
  agCfg.auth = true;
  cloudService = 'custom';
  click('generate-summary');
  check(test('day-notice').textContent.includes('未选择外脑') && cloudService === 'custom', '不覆盖用户的模型服务');
  click('day-close');
  cloudService = 'wainao';
  const originalEvents = EVENTS;
  EVENTS = [{id:'empty',kind:'event',time:'11:00',off:0,dlg:[],raw:[]}];
  click('generate-summary');
  check(test('day-notice').textContent.includes('暂无可整理') && !dayCards().length, '无转写时明确拦截');
  click('day-close');
  EVENTS = originalEvents;
  click('nt-btn');
  click('nt-item-day');
  check(review.open && !dayCards().length, 'NT 可直达确认页');
  const originalText = EVENTS.find(e => e.id === 'e_triv2').raw[0][1];
  EVENTS.find(e => e.id === 'e_triv2').raw[0][1] += '。';
  click('day-confirm');
  check(review.open && test('day-notice').textContent.includes('范围已变化') && !dayCards().length, '确认前文本变更必须再次确认');
  EVENTS.find(e => e.id === 'e_triv2').raw[0][1] = originalText;
  click('day-close');
  click('generate-summary');
  click('day-confirm');
  check(test('day-processing') && q('#sum-gen').hidden && q('#export-btn').hidden && !test('day-overview'), '整包响应前无流式正文或导出');
  click('day-later');
  check(dayCards().length === 1 && test('card-' + dayCards()[0].id).getAttribute('aria-disabled') === 'true', '离开时保留一张生成卡');
  click('nt-btn');
  click('nt-item-day');
  check(test('day-confirm').textContent === '查看进度', '重复点击回到同一任务');
  click('day-confirm');
  await waitResult();
  const first = curSum;
  check(first.geminiDay && first.srcIds.length === count + 2 && first.srcIds.includes('e_triv2') && first.srcIds.includes('e_triv1'), '按完整来源保留折叠转写');
  check(!first.srcIds.includes('e4') && !q('#sum-render img'), '无跨日或图片内容');
  check(first.topics.some(t => t.refs.some(r=>r[0]==='e3') && t.refs.some(r=>r[0]==='e1')), '同一话题跨时段归并');
  check(test('day-changes').textContent.includes('已取消') && !test('day-todos').textContent.includes('明早'), '已取消的计划不进入待办');
  check(!test('day-waiting').querySelector('input') && test('day-waiting').textContent.includes('等运维'), '等待与待办分开');
  check(!test('day-todos').textContent.includes('筛选') && !test('day-todos').textContent.includes('我正在说话'), '建议和无关口头语不变成待办');
  check(test('day-overview').querySelectorAll('.gd-counts button').length === 3, '概览可直达话题和行动项');
  check(!q('#export-btn').hidden && fits(test('day-topics')) && fits(q('#sum-title')), '结果可查看和导出');
  q('#stabs [data-st=todo]').click();
  q('#sec-todo input').click();
  check(q('#ix-done').textContent === '1', '待办可勾选');
  q('#sec-todo .gd-wait button').click();
  check(currentEventId === 'e_triv2' && test('rawline-e_triv2-0').classList.contains('gd-focus') && q('#dt-raw').innerText.includes('00:45'), '精确跳到 45 秒折叠记录原话');
  check(q('#dt-raw').innerText.includes('等运维通知'), '原话可核对');
  if (innerWidth >= 720) q('#pb-detail').click(); else click('crumb-back');
  await frame();
  check(sresCur === 'todo' && q('#sec-todo input').checked && curSum === first, '返回保留当前页签和勾选');
  for (const key of ['all','ov','map','pt','todo','ft','src']) {
    q('#stabs [data-st=' + key + ']').click();
    check(q('#sum-render .ssec.on') && q('#sum-render .ssec.on').innerText.length > 0, key + ' 页签有内容');
  }
  check(q('#sec-src [data-testid="src-e_triv2"]') && !q('#sec-src [data-testid="src-e4"]'), '来源清单边界');
  goBack();
  check(test('trivial-cluster-0') && !test('card-e_triv2') && !!test('card-' + first.id), '不拆开时间线折叠组');
  click('card-' + first.id);
  check(curSum === first && sresCur === 'all', '总结卡直接进入整理结果');
  goBack();
  agCfg.localOnlyLock = true;
  click('nt-btn'); click('nt-item-day');
  check(test('day-confirm').textContent === '查看已有整理', '已有结果本地复用');
  click('day-confirm');
  check(dayCards().length === 1 && curSum === first && !test('day-processing'), '内容未变不重复生成');
  agCfg.localOnlyLock = false;
  click('nt-btn'); click('nt-item-day-update');
  check(test('day-confirm').textContent === '更新整理' && done()[0] === first, '新增转写后先提示更新');
  click('day-close');
  click('nt-btn'); click('nt-item-day-retry');
  check(test('day-notice').textContent.includes('未完成') && test('day-previous') && dayCards().length === 1, '失败保留旧结果，不自动重试');
  click('day-previous');
  check(curSum === first && !first.srcIds.includes('e7'), '失败后旧结果仍可读');
  click('nt-btn'); click('nt-item-day');
  check(test('day-confirm').textContent === '重新整理', '退出后仍提示上次失败');
  click('day-confirm');
  check(done()[0] === first && dayCards().length === 2, '重试完成前保留旧结果');
  await waitResult();
  check(dayCards().length === 1 && curSum !== first && curSum.srcIds.includes('e7'), '完整新结果替换旧卡片');
  check(test('day-todos').textContent.includes('登录和支付'), '新转写反映在更新结果中');
  check(q('#sec-todo input').checked && q('#ix-done').textContent === '1', '补录后保留已完成的待办');
  const store = JSON.parse(sessionStorage.getItem(isCurrent ? 'rc-route-cur-v1' : 'rc-route-v1'));
  check(store.sums.filter(s=>s.geminiDay).length===1 && store.stack.at(-1).id === curSum.id, '复用该版本自己的结果与路由');
  check(store.sums.find(s=>s.geminiDay).todos[0].checked, '刷新后可恢复待办状态');
  check(!sessionStorage.getItem(isCurrent ? 'rc-route-v1' : 'rc-route-cur-v1'), '两版存储互不覆盖');
  return {checks, id:curSum.id};
}
let pp;
try { pp = require('puppeteer-core'); }
catch { pp = require('/tmp/node_modules/puppeteer-core'); }

const CHROME_CANDIDATES = [
  process.env.CHROME_PATH,
  '/Applications/Google Chrome.app/Contents/MacOS/Google Chrome',
  '/usr/bin/google-chrome',
].filter(Boolean);
const exe = CHROME_CANDIDATES.find(p => fs.existsSync(p));
if (!exe) { console.error('未找到 Chrome，可用 CHROME_PATH 指定'); process.exit(1); }

(async () => {
  const b = await pp.launch({ executablePath: exe, headless: true, args: ['--no-sandbox', '--disable-gpu'] });
  let errors = [], net = [];
  // 两个原型在同一浏览器中互不影响。验证新设置只影响后续录音，旧记录仍可查看。
  const modeContext = await b.createBrowserContext();
  const modePage = await modeContext.newPage();
  modePage.on('pageerror', e => errors.push(e.message));
  modePage.on('request', r => { if (!/^(file|data):/.test(r.url())) net.push(r.url()); });
  const tap = id => modePage.click('[data-testid="' + id + '"]');
  for (const file of ['current.html', 'index.html']) {
    await modePage.setViewport({ width: 390, height: 844 });
    await modePage.goto(pathToFileURL(path.join(__dirname, file)).href);
    for (const item of ['record-mode', 'simple-settings']) {
      await tap('nt-btn');
      await tap('nt-item-' + item);
      assert(await modePage.$eval('[data-testid="simple-settings"]', x => x.offsetWidth > 0));
    }
    assert.equal(await modePage.$$eval('.simple-settings .nt-badge', x => x.length), 4);
    const initial = 'mode-demand';
    assert(await modePage.$eval('[data-testid="' + initial + '"]', x => x.getAttribute('aria-pressed') === 'true'));
    assert(await modePage.$eval('#advanced-settings', x => x.hidden));
    await tap('mode-demand');
    await tap('set-auto-polish');
    assert.deepEqual(await modePage.evaluate(() => takeOutput()), { transcribe: true, polish: false, summary: true });
    await tap('set-original-only');
    assert.deepEqual(await modePage.evaluate(() => takeOutput()), { transcribe: true, polish: false, summary: false });
    await modePage.reload();
    assert.equal(await modePage.evaluate(() => recorderPrefs.mode), 'demand');
    assert(await modePage.$eval('#output-options', x => x.hidden));
    await tap('nav-timeline');
    await tap('take-row-e1');
    assert(await modePage.$eval('#dt-raw', x => x.offsetWidth > 0 && x.innerText.includes('冰美式')));
    await tap('crumb-back');
    await tap('demand-history');
    assert(await modePage.$('[data-testid="take-row-sum-demo"]'));
    await tap('demand-history');
    const count = () => modePage.$$eval('#take-list .take-row', rows => rows.length);
    const before = await count();
    await modePage.evaluate(() => { agCfg.askedPhotoOnRec = true; });
    await tap('take-toggle');
    for (const item of ['record-mode', 'simple-settings']) {
      await tap('nt-btn');
      await tap('nt-item-' + item);
      assert(await modePage.$eval('[data-testid="simple-settings"]', x => x.offsetWidth > 0));
    }
    assert.equal(await modePage.$$eval('.simple-settings .nt-badge', x => x.length), 4);
    assert(await modePage.$eval('[data-testid="mode-timeline"]', x => x.disabled));
    await tap('set-original-only');
    await tap('nav-timeline');
    await tap('take-toggle');
    assert.equal(await count(), before + 1);
    assert.equal(await modePage.evaluate(() => EVENTS[0].take.output.summary), false);
    await modePage.reload();
    assert.equal(await count(), before + 1);
    await tap('nav-setting');
    await tap('mode-timeline');
    await tap('learn-source');
    await tap('learn-enable');
    await tap('focus-expand');
    assert(await modePage.$('[data-testid^="card-take-"]'));
    assert(await modePage.$('[data-testid="card-e1"]'));
  }
  await modeContext.close();

  const p = await b.newPage();
  await p.setViewport({ width: 390, height: 844, deviceScaleFactor: 2 });
  p.on('pageerror', e => errors.push(e.message));
  p.on('request', r => { if (!r.url().startsWith('file:') && !r.url().startsWith('data:')) net.push(r.url()) });
  await p.goto(pathToFileURL(path.join(__dirname, 'index.html')).href);
  const lessonChecks = await p.evaluate(verifyTimelineLessonInPage);
  console.log('首次时间线体验通过 ' + lessonChecks + ' 项检查');
  const shot = async n => p.screenshot({ path: path.join(__dirname, 'screenshots', `${n}.png`) });
  const navVisible = () => p.$eval('nav.bottom', x => getComputedStyle(x).display !== 'none');
  const secVis = id => p.$eval('#' + id, x => getComputedStyle(x).display !== 'none');

  // 首页：固定高度顶栏、底栏（含居中凸起日出 AI 入口 OS1）、tab 文案、根页 crumb 隐藏
  assert.equal(await p.$$eval('nav.bottom button', e => e.length), 3);
  assert.deepEqual(await p.$$eval('nav.bottom button', e => e.map(x => x.innerText.trim())), ['Timeline', 'OS1', 'Setting']);
  const sunriseRise = await p.evaluate(() => {
    const navTop = document.querySelector('nav.bottom').getBoundingClientRect().top;
    const orbTop = document.querySelector('[data-testid="nav-ai-sunrise"] .ai-sunrise-orb').getBoundingClientRect().top;
    return navTop - orbTop;
  });
  assert(sunriseRise >= 14, '底部日出圆钮应高于底栏顶部 >=14px，实际 ' + sunriseRise);
  assert.deepEqual(await p.$$eval('#p-timeline .tabs button', e => e.map(x => x.innerText.replace(/\s+/g, '').replace('NC', '').trim())), ['全部', '记录', '总结', '客户纪要', '+应用']);
  assert(await p.$eval('#app-title', x => !x.hidden && x.innerText === '录音卡'));
  assert.equal(await p.$eval('#crumb-back', x => getComputedStyle(x).display), 'none');
  const hh = await p.$eval('header.app', x => x.offsetHeight);
  assert(hh >= 50 && hh <= 56, 'header 高度应固定 ≈52，实际 ' + hh);
  assert(!(await p.evaluate(() => document.body.innerText.includes('模拟') || document.body.innerText.includes('演示'))));
  // 没连设备：灰点 + 电量位置改显「无设备」（文字替代电池图标，不给用户留疑问）
  assert(await p.$eval('[data-testid="hw-capsule"]', x => x.classList.contains('off')));
  assert(await p.$eval('[data-testid="hw-capsule"]', x => (x.getAttribute('aria-label') || '').includes('无设备')));
  assert(await p.$eval('[data-testid="capsule-nodata"]', x => x.innerText.trim() === '无设备'));
  assert(
    await p.$eval('[data-testid="capsule-nodata"]', x => getComputedStyle(x).display !== 'none'),
    '无设备时电量位置必须是「无设备」文字',
  );
  assert.equal(await p.$eval('.capsule .batt', x => getComputedStyle(x).display), 'none');
  assert(!(await p.$eval('[data-testid="hw-capsule"]', x => /\d/.test(x.innerText))));
  // feed 倒序：按日分组今天→昨天→更早；同一天内按时间从晚到早（不依赖数据源顺序）
  const feedGroups = await p.evaluate(() => {
    const groups = []; let cur = null;
    [...document.querySelectorAll('#feed > *')].forEach(el => {
      if (el.classList.contains('tl-date')) {
        cur = { day: el.textContent.trim(), times: [] };
        groups.push(cur);
      } else if (cur && el.classList.contains('tl-item')) {
        const card = el.querySelector('.card');
        const when = el.querySelector('.when');
        if (card && card.dataset.kind === 'event' && when) {
          cur.times.push(when.textContent.split('·')[0].trim());
        }
      }
    });
    return groups;
  });
  for (const g of feedGroups) {
    const mins = g.times.map(t => { const [h, m] = t.split(':').map(Number); return h * 60 + m; });
    for (let i = 1; i < mins.length; i++) {
      assert(mins[i - 1] >= mins[i], `${g.day} 内时间应倒序：${g.times.join(', ')}`);
    }
  }
  // 相册缩略图：每天最多两张带图记录；1 张单图、2 张层叠、>3 张第 4 层总数遮罩
  assert.equal(await p.$('[data-testid="pics-e1"]'), null, 'e1 今天不带图（今天最多 e2/e3 两张）');
  assert.equal(await p.$$eval('[data-testid="pics-e2"] .pthumb', x => x.length), 2);
  assert.equal(await p.$$eval('[data-testid="pics-e3"] .pthumb', x => x.length), 4);
  assert.equal(await p.$$eval('[data-testid="pics-e5"] .pthumb', x => x.length), 1);
  assert.equal(await p.$$eval('[data-testid="pics-e6"] .pthumb', x => x.length), 3);
  assert.equal(await p.$$eval('[data-testid="pics-e3"] .pthumb.count', x => x.length), 1);
  assert.equal(await p.$eval('[data-testid="pics-e3"] .pcount', x => x.textContent.trim()), '4');
  assert.equal(await p.$('[data-testid="pics-e6"] .pcount'), null);
  const thumbBox = await p.$eval('[data-testid="pics-e3"] .pthumb', x => { const r = x.getBoundingClientRect(); return { w: r.width, h: r.height }; });
  assert(Math.abs(thumbBox.w - thumbBox.h) < 0.5, '缩略图应为正方形');
  const stackH = await p.$eval('[data-testid="pics-e3"]', x => x.getBoundingClientRect().height);
  const textH = await p.$eval('[data-testid="card-e3"] .pc-text', x => x.getBoundingClientRect().height);
  assert(Math.abs(stackH - textH) <= 1, `缩略图应与标题时间同高：${stackH}/${textH}`);
  assert(await p.$eval('[data-testid="card-e3"] .pc-text h3', x => getComputedStyle(x).textOverflow === 'ellipsis' && getComputedStyle(x).whiteSpace === 'nowrap'));
  // 总结卡的图片计数：放在左下角时间与「已选 N 片段」之后（含 2 张 = e2 的两张），右侧仅保留箭头
  assert.equal(await p.$eval('[data-testid="card-sum-demo"] .sumphotos', x => x.textContent.trim()), '含 2 张图片');
  assert(await p.$eval('[data-testid="card-sum-demo"] .when', x => x.textContent.includes('已选 1 片段 · 含 2 张图片')));
  assert.equal(await p.$('[data-testid="card-sum-demo"] .sum-side .sumphotos'), null);
  // 分组内倒序：日终产物（睡前日记/未归类）在顶部，总结按覆盖结尾时间内联插入，做梦卡在底部
  const dayKinds = await p.evaluate(() => {
    const out = []; let cur = null;
    [...document.querySelectorAll('#feed > *')].forEach(el => {
      if (el.classList.contains('tl-date')) { cur = { day: el.textContent.trim(), kinds: [] }; out.push(cur); }
      else if (cur) { const c = el.querySelector('.card'); if (c) cur.kinds.push(c.dataset.kind); }
    });
    return out;
  });
  assert.equal(dayKinds[0].day, '今天');
  assert.deepEqual(dayKinds[0].kinds.slice(0, 2), ['daily', 'unclassified'], '睡前日记/未归类应在今天分组顶部');
  assert.equal(dayKinds[0].kinds[dayKinds[0].kinds.length - 1], 'dream', '做梦卡是当天最早事件，应在倒序分组底部');
  assert.equal(dayKinds[1].kinds[0], 'daily', '睡前日记应在昨天分组顶部');
  assert(await p.$eval('[data-testid="card-dream-0"]', x => x.innerText.includes('做梦完成') && x.innerText.includes('知识库')));
  assert.equal(await p.$eval('[data-testid="tbc-dream"]', x => x.innerText.trim()), 'TBC');
  assert(await p.$eval('[data-testid="card-unc-0"]', x => x.innerText.includes('今日未归类图片') && x.innerText.includes('1 张')));
  assert.equal(await p.$('[data-testid="tbc-unc"]'), null, '未归类图片卡片本身已对齐上线，外层不再标 TBC');
  assert(await p.$eval('[data-testid="card-daily-0"]', x => x.innerText.includes('今日睡前日记') && x.innerText.includes('待标注 3')));
  assert(await p.$eval('[data-testid="card-daily-1"]', x => x.innerText.includes('昨日睡前日记') && x.innerText.includes('已标注')));
  assert.equal(await p.$eval('[data-testid="tbc-daily"]', x => x.innerText.trim()), 'TBC');
  assert.equal(await p.$('[data-testid="tbc-slice-merge"]'), null);
  assert.equal(await p.$eval('[data-testid="nc-btn"]', x => x.innerText.trim()), 'NC·1', 'index.html 顶栏应展示待确认 NC·1 胶囊');
  assert((await p.$$eval('.nc-badge', x => x.length)) >= 2, 'index.html 应展示专业 Agent App NC 徽标');
  assert(await p.$('[data-testid="set-health-location"]'), 'index.html 应包含定位与健康采集行');
  assert.equal(await p.$('[data-testid="nc-merge-panel"]'), null);
  assert(await p.$eval('[data-testid="ev-merge-badge-e1"]', x => x.innerText.includes('已合并 6 分片')));
  assert(await p.$eval('[data-testid="fork-card-demo"]', x => x.innerText.includes('录音卡 V2') && x.innerText.includes('手机本机')));
  assert.equal(await p.$eval('[data-testid="nt-badge-fork-card"]', x => x.innerText.trim()), 'NT');
  assert(await p.$('[data-testid="fork-col-ble"]'));
  assert(await p.$('[data-testid="fork-col-phone"]'));
  assert.equal(await p.evaluate(() => document.documentElement.scrollWidth <= window.innerWidth), true, 'fork card must not overflow 390px');
  const sumTop = await p.$eval('[data-testid="card-sum-demo"]', x => x.getBoundingClientRect().top);
  const e1Top = await p.$eval('[data-testid="card-e1"]', x => x.getBoundingClientRect().top);
  const e2Top = await p.$eval('[data-testid="card-e2"]', x => x.getBoundingClientRect().top);
  assert(e1Top < sumTop && sumTop < e2Top, `总结卡应插入在覆盖结尾时间点（e1 之下、e2 之上）：e1=${e1Top}, sum=${sumTop}, e2=${e2Top}`);
  // 无意义碎碎念折叠成紧凑胶囊，点击弹窗列明细并可跳入独立记录详情
  assert(await p.$eval('[data-testid="trivial-cluster-0"]', x => x.innerText.includes('无意义碎碎念 · 2 段')));
  assert.equal(await p.$('[data-testid="card-e_triv1"]'), null, '无意义碎碎念不得单独铺开为普通卡片');
  await p.click('[data-testid="trivial-cluster-0"]');
  assert(await p.$eval('#trivial-wrap', x => x.classList.contains('show')));
  await p.click('[data-testid="trivial-item-e_triv1"]');
  assert(await p.$eval('#p-detail', x => x.classList.contains('show')));
  assert(await p.$eval('#dt-h3', x => x.innerText.includes('我正在说话')));
  await p.evaluate(() => goBack());
  await new Promise(r => setTimeout(r, 300));
  // 睡前日记：有趣叙事 + 点赞反馈 + 1~5 个待确认轻标注（点选后同步声纹与待标注计数）
  await p.evaluate(() => document.querySelector('[data-testid="card-daily-0"]').click());
  assert(await p.$eval('#p-diary', x => x.classList.contains('show')));
  assert(await p.$eval('#diary-title', x => x.innerText.includes('今日睡前日记')));
  const annotCnt = await p.$$eval('#diary-body [data-testid^="annot-card-"]', x => x.length);
  assert(annotCnt >= 1 && annotCnt <= 5, '睡前日记每次应提供 1~5 个待确认标注点，实际 ' + annotCnt);
  await p.click('[data-testid="diary-like-0"]');
  assert(await p.$eval('[data-testid="diary-like-0"]', x => x.classList.contains('on') && x.innerText.includes('已赞')));
  await p.click('[data-testid="annot-yes-0"]');
  assert(await p.$eval('[data-testid="diary-annot-prog"]', x => x.innerText.includes('已标注 1 / 3')));
  assert(await p.$eval('[data-testid="card-daily-0"]', x => x.innerText.includes('待标注 2')));
  assert.equal(await p.evaluate(() => SPEAKER_DB.s1.confirmed && SPEAKER_DB.s1.name), '老陈');
  await shot('bedtime-diary');
  await p.click('[data-testid="diary-sw-1"]');
  assert(await p.$eval('#diary-title', x => x.innerText.includes('昨日睡前日记')));
  await p.evaluate(() => goBack());
  await new Promise(r => setTimeout(r, 300));
  // 做梦卡：4~6 格天马行空梦境漫画（可切换无漫画常规夜保留每日总结）+ 重复事项提醒提炼 Skill + 记忆纠偏
  await p.evaluate(() => document.querySelector('[data-testid="card-dream-0"]').click());
  assert(await p.$eval('#dream-wrap', x => x.classList.contains('show')));
  const comicPanels = await p.$$eval('[data-testid="dream-comic"] .drm-panel svg', x => x.length);
  assert(comicPanels >= 4 && comicPanels <= 6, '做梦漫画应为 4~6 格，实际 ' + comicPanels);
  assert(await p.$eval('[data-testid="dream-repeat-card"]', x => x.innerText.includes('3 次') && x.innerText.includes('Skill')));
  await shot('dream-comic');
  await p.click('[data-testid="dream-mode-plain"]');
  assert.equal(await p.$('[data-testid="dream-comic"]'), null, '无漫画日不展示漫画格，但保留每日总结与 Skill');
  assert(await p.$('[data-testid="dream-repeat-card"]'));
  await p.click('[data-testid="dream-mode-comic"]');
  assert(await p.$('[data-testid="dream-comic"]'));
  assert.equal(await p.$$eval('#drm-body .drm-mem', x => x.length), 6);
  await p.click('[data-testid="dream-rm-0"]');
  assert.equal(await p.$$eval('#drm-body .drm-mem', x => x.length), 5);
  assert(await p.$eval('[data-testid="card-dream-0"]', x => x.innerText.includes('加入知识库 5 条')));
  await p.click('[data-testid="dream-skill-sw"]');
  assert(await p.$eval('[data-testid="card-dream-0"]', x => x.innerText.includes('提炼技能 0 个')));
  await p.click('[data-testid="dream-skill-sw"]');
  await p.evaluate(() => closeDreamSheet());
  await shot('timeline-collapsed');

  // 详情：照片按时间插入对话流；标记「不属于本段」→ 外侧缩略图减少 + 移入未归类
  await p.click('[data-testid="card-e2"]');
  await p.click('[data-testid="detail-e2"]');
  assert(await p.$eval('#p-detail', x => x.classList.contains('show')));
  assert.equal(await p.$$eval('#dt-dlg .dphoto', x => x.length), 2);
  const flowKinds = await p.$$eval('#dt-dlg > *', els => els.map(el => el.classList.contains('dphoto') ? 'photo' : 'turn'));
  assert(flowKinds.includes('photo') && flowKinds[0] === 'turn', '照片应插在对话中间');
  await shot('detail-photo');
  const exclBtnW = await p.$eval('#dt-dlg .dphoto-x', x => x.getBoundingClientRect().width);
  assert(exclBtnW > 40 && exclBtnW < 100, '「不属于本段」按钮应紧凑不拉伸，实际宽度 ' + exclBtnW);
  await p.evaluate(() => document.querySelector('#dt-dlg .dphoto-x').click());
  assert.equal(await p.$$eval('#dt-dlg .dphoto', x => x.length), 1);
  assert.equal(await p.$$eval('[data-testid="pics-e2"] .pthumb', x => x.length), 1);
  assert.equal(await p.$eval('[data-testid="card-sum-demo"] .sumphotos', x => x.textContent.trim()), '含 1 张图片');
  assert.equal(await p.$eval('[data-testid="card-unc-0"] .unccount', x => x.textContent.trim()), '2 张');
  await p.evaluate(() => goBack());
  await new Promise(r => setTimeout(r, 300));
  // 未归类图片卡：右下角提供「不归类」按钮；点击卡片进入双列正方形相册详情页查看或归类
  assert(await p.$('[data-testid="unc-dismiss-day-0"]'), '未归类图片卡片右下角应提供「不归类」按钮');
  await p.click('[data-testid="card-unc-0"]');
  assert(await p.$eval('#p-unc', x => x.classList.contains('show')));
  assert.equal(await p.$$eval('#uncp-body .unc-tile', x => x.length), 2);
  const uncSq = await p.$eval('#uncp-body .unc-sq', x => { const r = x.getBoundingClientRect(); return { w: r.width, h: r.height }; });
  assert(Math.abs(uncSq.w - uncSq.h) < 1.5, '未归类详情相册图片应为 1:1 正方形，实际 ' + uncSq.w + 'x' + uncSq.h);
  const uncCols = await p.$$eval('#uncp-body .unc-tile', els => new Set(els.map(e => Math.round(e.getBoundingClientRect().left))).size);
  assert.equal(uncCols, 2, '未归类详情页应为双列网格');
  await p.click('[data-testid="unc-reassign-e2-0-e2"]');
  assert.equal(await p.$$eval('#uncp-body .unc-tile', x => x.length), 1);
  assert.equal(await p.$eval('[data-testid="card-unc-0"] .unccount', x => x.textContent.trim()), '1 张');
  assert.equal(await p.$$eval('[data-testid="pics-e2"] .pthumb', x => x.length), 2);
  assert.equal(await p.$eval('[data-testid="card-sum-demo"] .sumphotos', x => x.textContent.trim()), '含 2 张图片');
  await p.evaluate(() => { goBack(); excludePhoto('e2', 0); });
  assert.equal(await p.$eval('[data-testid="card-unc-0"] .unccount', x => x.textContent.trim()), '2 张');

  // 卡片展开/收起 → 详情按钮进详情页（单屏压栈）
  await p.click('[data-testid="card-e1"]');
  assert(await p.$eval('[data-testid="card-e1"]', x => x.classList.contains('open')));
  await shot('timeline-expanded');
  await p.click('[data-testid="card-e1"]');
  assert(!(await p.$eval('[data-testid="card-e1"]', x => x.classList.contains('open'))));
  await p.click('[data-testid="card-e1"]');
  await p.$eval('[data-testid="detail-e1"]', x => x.scrollIntoView({ block: 'center' }));
  await p.click('[data-testid="detail-e1"]');
  assert(await p.$eval('#p-detail', x => x.classList.contains('show')));
  assert(!(await navVisible()));
  assert(await p.$eval('#crumb-back', x => getComputedStyle(x).display !== 'none' && x.innerText.includes('Timeline')));
  assert(await p.$eval('#dtab-refs', x => x.hidden));
  // 声纹标记 + 上下文呼语称呼消解（“老陈，你点什么喝的？”）+ 日间清洗三元记忆提取
  assert(await p.$eval('[data-testid="vp-infer-banner"]', x => x.innerText.includes('老陈') && x.innerText.includes('声纹簇已绑定')));
  assert(await p.$eval('[data-testid="turn-who-e1-1"]', x => x.innerText.includes('老陈') && x.innerText.includes('声纹已标')));
  assert(await p.$eval('[data-testid="turn-mark-e1"]', x => x.innerText.includes('单击重点 14:26')));
  assert(await p.$eval('[data-testid="dlg-mem-extract"]', x => x.innerText.includes('冰美式少冰') && x.innerText.includes('关系升格') && x.innerText.includes('可验证小方案')));
  await p.click('[data-testid="vp-card-s1"]');
  assert(await p.$eval('#spk-wrap', x => x.classList.contains('show')));
  assert(await p.$eval('#spk-body', x => x.innerText.includes('冰美式少冰') && x.innerText.includes('94%')));
  assert(await p.$('[data-testid="spk-detach-cur"]'), '声纹卡应提供单段防串音解绑入口');
  assert(await p.$('[data-testid="spk-merge-s2_e4"]'), '声纹卡应支持合并至已有声纹档案');
  assert(await p.$('[data-testid="spk-prov-e1"]'), '声纹卡应支持点击关联事件溯源原话');
  await p.click('[data-testid="spk-detach-cur"]');
  assert(await p.$eval('[data-testid="turn-who-e1-1"]', x => x.innerText.includes('本段已解绑')));
  await p.click('[data-testid="spk-detach-cur"]');
  assert(await p.$eval('[data-testid="turn-who-e1-1"]', x => x.innerText.includes('老陈')));
  await p.evaluate(() => resetSpeaker('s1'));
  assert(await p.$eval('[data-testid="vp-infer-banner"]', x => x.innerText.includes('上下文称呼推断') && x.innerText.includes('你点什么喝的')));
  await p.click('[data-testid="vp-confirm-s1"]');
  assert(await p.$eval('[data-testid="turn-who-e1-1"]', x => x.innerText.includes('老陈')));
  await shot('event-detail');
  await p.click('[data-testid="det-tab-raw"]');
  assert(await p.$eval('#dt-raw', x => x.style.display === 'block' && x.innerText.includes('啊不对')));
  // 原始数据顶部必须能回听：只播本机实收录音，断档如实提示，清理后只剩一行说明
  assert(
    await p.evaluate(() => document.getElementById('dt-raw').firstElementChild?.dataset.testid === 'raw-audio-player'),
    '播放器应是原始数据页的第一个元素',
  );
  assert(await p.$eval('[data-testid="raw-audio-state"]', x => x.innerText.includes('本机原始录音')));
  const rawTime = await p.$eval('[data-testid="raw-audio-time"]', x => x.innerText.trim());
  assert(/^00:00 \/ \d{2}:\d{2}$/.test(rawTime), '时长格式应为 mm:ss / mm:ss，实际 ' + rawTime);
  assert(!rawTime.endsWith('00:00'), '播放器应显示本段真实时长');
  // 播放控件是触控目标：不低于 44
  assert(await p.$eval('[data-testid="raw-audio-toggle"]', x => x.getBoundingClientRect().height >= 44));
  await p.click('[data-testid="raw-audio-toggle"]');
  await p.waitForFunction(
    (initial) => document.querySelector('[data-testid="raw-audio-time"]').innerText.trim() !== initial,
    { timeout: 3000 },
    rawTime,
  );
  assert(await p.$('[data-testid="raw-audio-slider"]'));
  await p.click('[data-testid="rawline-e1-2"]');
  assert(await p.$eval('[data-testid="raw-audio-time"]', x => x.innerText.startsWith('06:0')));
  assert(await p.$eval('[data-testid="rawline-e1-2"]', x => x.classList.contains('active')));
  await shot('detail-raw-audio');
  await p.click('[data-testid="raw-audio-delete"]');
  assert(await p.$('[data-testid="raw-audio-delete-confirm"]'), '点击清理应先弹出内联二次确认');
  assert(await p.$('[data-testid="raw-audio-delete-cancel"]'));
  assert(await p.$('[data-testid="raw-audio-player"]'), '未点确认前不应删除音频');
  await p.click('[data-testid="raw-audio-delete-cancel"]');
  assert.equal(await p.$('[data-testid="raw-audio-delete-confirm"]'), null);
  await p.click('[data-testid="raw-audio-delete"]');
  await p.$eval('[data-testid="raw-audio-delete-confirm"]', x => x.click());
  assert(await p.$eval('[data-testid="raw-audio-cleared"]', x => x.innerText.includes('原始录音已清理')));
  assert.equal(await p.$('[data-testid="raw-audio-player"]'), null, '清理后不应假装还能播');
  await shot('raw-data');
  await p.click('[data-testid="det-tab-dlg"]');
  await p.click('[data-testid="crumb-back"]');
  assert(await navVisible());

  // 总结：勾选模式锁定 Tab 到「记录」+ Action Card + 范围全选
  await p.click('[data-testid="summary-start"]');
  assert.equal(await p.$eval('[data-f="all"]', x => x.disabled), true);
  assert.equal(await p.$eval('[data-f="summary"]', x => x.disabled), true);
  assert.equal(await p.$eval('[data-f="event"]', x => x.disabled), false);
  assert(await p.$eval('[data-f="event"]', x => x.classList.contains('on')));
  assert.equal(await p.$$eval('#feed [data-sel]', x => x.length), await p.evaluate(() => EVENTS.filter(e => !isLowValueEvent(e) && !isSilentEvent(e)).length));
  await shot('summary-multiselect');
  const checkedCount = () => p.$$eval('[data-sel]:checked', x => x.length);
  // 范围计数按页面同一套日期语义推导（周一/月初跑脚本时硬编码会过期）
  const expCount = async r => p.evaluate((r) => {
    const pred = r === 'today' ? (o) => o === 0
      : r === 'week' ? (o) => o <= (new Date().getDay() + 6) % 7
      : (o) => { const d = new Date(); d.setDate(d.getDate() - o); const n = new Date(); return d.getMonth() === n.getMonth() && d.getFullYear() === n.getFullYear(); };
    return EVENTS.filter(e => pred(e.off) && !e.lowValue && !isSilentEvent(e)).length;
  }, r);
  await p.click('.rangebar .chip[data-r="today"]');
  assert.equal(await checkedCount(), await expCount('today'));
  await p.click('.rangebar .chip[data-r="week"]');
  assert.equal(await checkedCount(), await expCount('week'));
  await p.click('.rangebar .chip[data-r="month"]');
  assert.equal(await checkedCount(), await expCount('month'));
  await p.click('.rangebar .chip[data-r="none"]');
  assert.equal(await checkedCount(), 0);
  // 基于最近标记起点的滚动区间连选：「选到此处」（下滑）与「选择到这儿」（上滑）
  await p.evaluate(() => window.scrollTo(0, 0));
  await p.click('[data-testid="card-e1"]');
  assert(await p.$('[data-testid="sel-anchor-badge-e1"]'), '点击后应展示起点徽标');
  await p.evaluate(() => { window.scrollTo(0, document.body.scrollHeight); updateStickyRange(); });
  await p.waitForSelector('[data-testid="sticky-select-bottom"].show', { timeout: 2000 });
  assert(await p.$eval('[data-testid="sticky-select-bottom"]', x => x.innerText.includes('选到此处')));
  await p.click('[data-testid="sticky-select-bottom"]');
  assert((await checkedCount()) >= 3, '点选到此处应全选起点至当前可见最末记录');
  assert(!(await p.$eval('[data-testid="sticky-select-bottom"]', x => x.classList.contains('show'))));
  await p.click('.rangebar .chip[data-r="none"]');
  await p.evaluate(() => window.scrollTo(0, document.body.scrollHeight));
  await p.click('[data-testid="card-e6"]');
  await p.evaluate(() => { window.scrollTo(0, 0); updateStickyRange(); });
  await p.waitForSelector('[data-testid="sticky-select-top"].show', { timeout: 2000 });
  assert(await p.$eval('[data-testid="sticky-select-top"]', x => x.innerText.includes('选择到这儿')));
  await p.click('[data-testid="sticky-select-top"]');
  assert((await checkedCount()) >= 3, '点选择到这儿应全选当前可见最顶记录至起点');
  await p.click('.rangebar .chip[data-r="none"]');
  await p.evaluate(() => window.scrollTo(0, 0));
  await p.click('.rangebar .chip[data-r="week"]');
  assert.equal(await checkedCount(), await expCount('week'));
  assert.equal(await p.$eval('#sel-count2', x => x.innerText), '已选 ' + (await expCount('week')) + ' 项');
  assert.equal(await p.$eval('#gen-btn2', x => x.innerText.trim()), '生成总结');
  assert.equal(await p.$$eval('#sumbar .row2 .btn', x => x.length), 2);

  // 生成：立即切到总结页生成态（已生成/预计还需秒数 + 步骤），完成后就地填充结果
  await p.click('[data-testid="generate-summary"]');
  assert(await p.$eval('#p-sumres', x => x.classList.contains('show')));
  assert(await p.$eval('#sum-gen', x => !x.hidden));
  assert(await p.$eval('#stickbar', x => x.hidden));
  assert(await p.$eval('#gen-elapsed', x => x.innerText.includes('已生成')));
  await new Promise(r => setTimeout(r, 1200));
  const el1 = await p.$eval('#gen-elapsed', x => x.innerText);
  assert(/已生成 [1-9]\d* 秒/.test(el1), '应有递增秒数：' + el1);
  assert(await p.$eval('#gen-eta', x => x.innerText.includes('预计还需')));
  await p.waitForFunction(() => document.getElementById('sum-gen') && document.getElementById('sum-gen').hidden === true, { timeout: 15000 });
  assert(await p.$eval('#p-sumres', x => x.classList.contains('show')));
  assert(await p.$eval('#stickbar', x => !x.hidden));
  assert.equal(await p.$eval('#sum-title', x => x.innerText), '项目排期与客户反馈');
  assert(await p.$eval('#sum-sub', x => x.innerText.includes('条记录') && !x.innerText.includes('来源')));
  assert.deepEqual(await p.$$eval('#stabs button', e => e.map(x => x.innerText.trim())), ['全部', '概览', '逻辑结构', '信息点', '行动项', '全文', '来源记录']);
  assert(await secVis('sec-ov') && await secVis('sec-map') && await secVis('sec-pt') && await secVis('sec-todo') && await secVis('sec-ft') && await secVis('sec-src'));
  assert(await p.$eval('[data-testid="sum-fulltext-body"]', x => x.innerText.trim().length > 10));
  // 总结结果页图文穿插（不设独立多媒体模块）：概览自然穿插单张代表图；逻辑结构关联节点配线性 icon；信息点正文内联配图
  assert.equal(await p.$('[data-testid="sum-ov-photos"]'), null, '不应渲染独立多媒体模块框');
  assert(await p.$('[data-testid="sum-ov-inline-photo"]'), '概览下方应自然穿插有价值的代表图');
  assert.equal(await p.$('[data-testid="mleaf-pic-e2-0"]'), null, '已排除照片节点应自动降级为纯文字胶囊');
  assert(await p.$eval('[data-testid="mleaf-pic-e2-1"]', x => !!x.querySelector('svg') && !x.querySelector('img')));
  assert(await p.$eval('[data-testid="mleaf-pic-e3-1"]', x => !!x.querySelector('svg') && !x.querySelector('img')));
  assert.equal(await p.$('[data-testid="map-photo-legend"]'), null);
  assert.equal(await p.$('[data-testid="pt-picico-0"]'), null, 'e1 无照片，对应信息点不应出现图片图标');
  assert(await p.$('[data-testid="pt-picico-1"]'), 'e2 有照片，对应信息点标题应显示线性图片图标');
  assert(await p.$('[data-testid="pt-picico-3"]'), 'e3 10:14-10:15 对应信息点标题应显示线性图片图标');
  assert.equal(await p.$('[data-testid="pt-figs-0"]'), null);
  assert(await p.$('[data-testid="pt-figs-1"]'));
  assert(await p.$('[data-testid="pt-figs-3"]'));
  // 行动项按需元信息芯片（已标记声纹自动实名联动）+ 极简版切换
  assert.equal(await p.$('[data-testid="td-meta-0"]'), null, '无额外元信息的行动项应保持极简单行');
  assert(await p.$eval('[data-testid="td-who-1"]', x => x.innerText.includes('@老陈（声纹）')));
  assert(await p.$eval('[data-testid="td-who-2"]', x => x.innerText.includes('@说话人 2（推测）')));
  assert(await p.$eval('[data-testid="td-due-2"]', x => x.innerText.includes('周五前')));
  assert(await p.$eval('[data-testid="td-src-2"]', x => x.innerText.includes('14:31')));
  await p.click('[data-testid="todo-mode-plain"]');
  assert.equal(await p.$('[data-testid="td-meta-2"]'), null);
  await p.click('[data-testid="todo-mode-rich"]');
  assert(await p.$('[data-testid="td-meta-2"]'));
  assert.equal(await p.$('#sum-md'), null);
  await shot('summary-result');
  // 目录浮钮：滚动中持续右上角；全部视图信息点默认收起
  assert.equal(await p.$$eval('#sum-render .pt.open', x => x.length), 0);
  await p.click('[data-testid="toc-btn"]');
  assert(await p.$eval('#toc-pop', x => !x.hidden));
  await p.click('#toc-pop button:nth-child(4)');
  assert(await p.$eval('#toc-pop', x => x.hidden));
  assert(await secVis('sec-todo') && await secVis('sec-ov'));
  await p.evaluate(() => window.scrollTo(0, 900));
  const sb = await p.$eval('#stickbar', x => x.getBoundingClientRect().top);
  assert(sb >= 46 && sb <= 60, '吸顶位置异常: ' + sb);
  const tb = await p.$eval('#toc-btn', x => x.getBoundingClientRect().top);
  assert(tb >= 90 && tb <= 118, '目录浮钮应悬于内容右上角且留出间距: ' + tb);
  assert.equal(await p.$eval('#stabs', x => getComputedStyle(x).borderBottomWidth), '1px');
  assert.equal(await p.$eval('#stabs', x => getComputedStyle(x).overflowX), 'auto');
  assert.equal(await p.$eval('.stabs button', x => getComputedStyle(x).whiteSpace), 'nowrap');
  // 窄屏下 tabs 溢出可横向滑动
  await p.setViewport({ width: 320, height: 844, deviceScaleFactor: 2 });
  await new Promise(r => setTimeout(r, 200));
  assert.equal(await p.$eval('#stabs', x => x.scrollWidth > x.clientWidth), true);
  await p.setViewport({ width: 390, height: 844, deviceScaleFactor: 2 });
  await new Promise(r => setTimeout(r, 200));

  // Tab 切换：概览单显；信息点展开 + 溯源跳转
  await p.click('#stabs button[data-st="ov"]');
  assert(await secVis('sec-ov') && !(await secVis('sec-map')));
  await p.click('#stabs button[data-st="pt"]');
  assert(await secVis('sec-pt') && !(await secVis('sec-ov')));
  // 信息点 tab：默认全部展开；可手动收起/再展开
  assert.equal(await p.$$eval('#sum-render .pt.open', x => x.length), 4);
  await p.click('#pt-0 .pt-h');
  assert(!(await p.$eval('#pt-0', x => x.classList.contains('open'))));
  await p.click('#pt-0 .pt-h');
  assert(await p.$eval('#pt-0', x => x.classList.contains('open') && x.querySelector('.pt-d').offsetParent !== null));
  assert((await p.$$('#pt-0 .srcchip')).length > 0);
  await shot('summary-render-todo');
  await p.click('#pt-0 .srcchip');
  assert(await p.$eval('#p-detail', x => x.classList.contains('show')));
  assert.equal(await p.$eval('#crumb-dest', x => x.innerText), '总结');
  assert.equal(await p.$eval('#pb-detail', x => getComputedStyle(x).display), 'none');
  // 详情页第三个 tab：被引用总结（>0 才显示）
  assert(await p.$eval('#dtab-refs', x => !x.hidden && x.innerText.includes('被引用总结 1')));
  await p.click('[data-testid="det-tab-refs"]');
  assert(await p.$eval('#dt-refs', x => x.style.display === 'block' && x.innerText.includes('项目排期与客户反馈')));
  assert.equal(await p.$eval('#dt-refs .refbox', x => getComputedStyle(x).borderTopWidth), '0px', '被引用总结列表外层不应再套边框');
  await shot('detail-backlink');
  await p.click('[data-testid^="ref-"]');
  // 历史扁平化：该总结已在路由栈中 → 直接回到先前的总结（不纵深），面包屑即显示 Timeline
  assert(await p.$eval('#p-sumres', x => x.classList.contains('show')));
  assert.equal(await p.$eval('#crumb-dest', x => x.innerText), 'Timeline');
  await p.click('[data-testid="crumb-back"]');
  assert(await p.$eval('#p-timeline', x => x.classList.contains('show')));
  assert(await navVisible());
  assert.equal(await p.$eval('[data-f="all"]', x => x.disabled), false);
  assert(await p.$eval('[data-f="all"]', x => x.classList.contains('on')));

  // 总结卡：位置在它所总结内容的最早一条之后；整卡点击直接进结果页
  const anchorInfo = await p.evaluate(() => {
    const mins = t => { const [h, m] = (t || '0:0').split(':').map(Number); return h * 60 + m; };
    const s = summaries.find(x => x.state === 'done' && x.id !== 'sum-demo');
    const srcs = EVENTS.filter(e => (s.srcIds || []).includes(e.id));
    // 最新来源：日偏移最小、同日时间最晚；总结卡应在这条记录上方（分组顶部）
    srcs.sort((a, b) => (a.off - b.off) || (mins(b.time) - mins(a.time)));
    const anchor = srcs[0];
    const cardEl = document.querySelector('[data-testid="card-' + s.id + '"]');
    const anchorEl = anchor ? document.querySelector('[data-testid="card-' + anchor.id + '"]') : null;
    return {
      hasCards: !!cardEl && !!anchorEl,
      cardTop: cardEl ? cardEl.getBoundingClientRect().top : -1,
      anchorTop: anchorEl ? anchorEl.getBoundingClientRect().top : -1,
    };
  });
  assert(anchorInfo.hasCards, '总结卡或锚点记录不在 DOM');
  assert(anchorInfo.cardTop < anchorInfo.anchorTop, '总结卡应在最新来源记录上方（当天分组顶部）');
  // 点「刚生成的」总结卡（demo 卡也在这条 feed 里，不能按 first 点）
  const genSumId = await p.evaluate(() => summaries.find(s => s.state === 'done' && s.id !== 'sum-demo').id);
  await p.click(`[data-testid="card-${genSumId}"]`);
  assert(await p.$eval('#p-sumres', x => x.classList.contains('show')));
  // 窄屏滚动到底部留白校验：结尾必须保留 >= 44px 呼吸空间
  const narrowSumBottomGap = await p.evaluate(() => {
    window.scrollTo(0, document.documentElement.scrollHeight);
    const items = [...document.querySelectorAll('#p-sumres .srclist .srcitem')];
    const last = items[items.length - 1];
    const gap = window.innerHeight - last.getBoundingClientRect().bottom;
    window.scrollTo(0, 0);
    return gap;
  });
  assert(narrowSumBottomGap >= 44, '窄屏总结结果页滚到底部必须保留留白 padding（>=44px），实际 ' + narrowSumBottomGap);
  await p.click('#stabs button[data-st="src"]');
  assert(await secVis('sec-src') && !(await secVis('sec-ov')));
  // 来源记录：单层卡片展示标题、时间时长，有图记录在左下元信息紧跟「含 N 张图片」
  assert.equal(await p.$('[data-testid="src-piccount-e1"]'), null, '无图记录不应展示图片计数');
  assert(await p.$eval('[data-testid="src-piccount-e2"]', x => x.innerText.includes('含 1 张图片')));
  assert(await p.$eval('[data-testid="src-piccount-e3"]', x => x.innerText.includes('含 4 张图片')));
  await p.click('[data-testid="src-e1"]');
  assert(await p.$eval('#p-detail', x => x.classList.contains('show')));
  await p.click('[data-testid="crumb-back"]');
  assert(await p.$eval('#p-sumres', x => x.classList.contains('show')));

  // 导出：4 种纯格式完整导出（含图文纪要与文字记录：默认 AI 智能优化版 / 可切原文，不包含标记说话人按钮）
  await p.click('[data-testid="export-btn"]');
  assert(await p.$eval('#export-pop', x => !x.hidden));
  assert.equal(await p.$('[data-testid="export-mark-speaker-btn"]'), null, '导出弹层不应展示标记说话人按钮');
  assert.deepEqual(await p.$$eval('#export-pop .export-fmt-btn', e => e.map(x => x.innerText.trim())), ['PDF', 'Word 文档', 'Markdown', '图片']);
  assert(await p.$eval('#exp-mode-ai', x => x.classList.contains('on')));
  await p.click('#exp-mode-raw');
  assert(await p.$eval('#exp-mode-raw', x => x.classList.contains('on')));
  await p.click('#exp-mode-ai');
  assert(await p.$eval('#exp-mode-ai', x => x.classList.contains('on')));
  await shot('summary-export');
  await p.click('[data-testid="export-fmt-PDF"]');
  assert(await p.$eval('#toast', x => x.classList.contains('show') && x.innerText.includes('系统分享') && x.innerText.includes('PDF')));
  assert(await p.$eval('#export-pop', x => x.hidden));
  await p.click('[data-testid="crumb-back"]');

  // 取消总结：pending 卡移除，解锁 tab 回到全部
  await p.click('[data-testid="summary-start"]');
  assert.equal(await p.$$eval('#feed [data-sel]', x => x.length), 6);
  await p.click('#sumbar .btn.ghost');
  // demo 卡常驻；这里只关心本次生成的卡是否被取消
  assert.equal(await p.$$eval('.card[data-kind="summary"]:not([data-id="sum-demo"])', x => x.length), 1);
  assert.equal(await p.$$eval('#feed [data-sel]', x => x.length), 0);
  assert(!(await p.$eval('#rangebar', x => x.classList.contains('show'))));
  assert(!(await p.$eval('#sumbar', x => x.classList.contains('show'))));
  assert.equal(await p.$eval('[data-f="all"]', x => x.disabled), false);
  assert(await p.$eval('[data-f="all"]', x => x.classList.contains('on')));

  // Setting 与录音卡状态页（含 App 反向同步的 V2 模型/提示词/扩展/隐私页，以及未实现项 TBC 标记）
  await p.click('[data-testid="nav-setting"]');
  await shot('setting');
  await p.click('[data-testid="set-advanced"]');
  assert.equal(await p.$eval('[data-testid="tbc-sw-continuous"]', x => x.innerText.trim()), 'TBC');
  assert.equal(await p.$eval('[data-testid="tbc-sw-mark"]', x => x.innerText.trim()), 'TBC');
  assert.equal(await p.$('[data-testid="tbc-sw-wifi"]'), null, '仅使用 Wi-Fi 同步已在 App 实装，不再标 TBC');
  const sw = await p.$eval('#advanced-settings [aria-label="自动转录开关"]', x => x.getAttribute('aria-checked'));
  await p.click('#advanced-settings [aria-label="自动转录开关"]');
  assert.notEqual(await p.$eval('#advanced-settings [aria-label="自动转录开关"]', x => x.getAttribute('aria-checked')), sw);
  await p.click('[data-testid="crumb-back"]');
  // 外脑 OAuth2 与微信/Google/GitHub/Facebook 绑定
  assert.equal(await p.$eval('[data-testid="sv-auth"]', x => x.innerText.trim()), 'owner@wainao.chat');
  await p.click('[data-testid="set-auth-entry"]');
  assert(await p.$('[data-testid="auth-wainao-card"]'));
  assert(await p.$('[data-testid="auth-signout-btn"]'));
  assert(await p.$('[data-testid="auth-bind-wechat"]'));
  assert(await p.$('[data-testid="auth-bind-apple"]'));
  assert(await p.$('[data-testid="auth-bind-google"]'));
  assert(await p.$('[data-testid="auth-bind-github"]'));
  assert(await p.$('[data-testid="auth-bind-facebook"]'));
  await p.click('[data-testid="auth-open-login-page"]');
  assert(await p.$eval('#login-gate', x => x.classList.contains('show')));
  assert(await p.$('[data-testid="login-submit"]'));
  assert(await p.$('[data-testid="login-wechat"]'));
  assert(await p.$('[data-testid="login-apple"]'));
  assert(await p.$('[data-testid="login-google"]'));
  await p.click('[data-testid="login-gate-close"]');
  assert.equal(await p.$eval('#login-gate', x => x.classList.contains('show')), false);
  await p.evaluate(() => {
    window.__prevPhotoState = { p: agCfg.photoPerm, a: agCfg.askedPhotoOnRec };
    startPhoneRec(false);
  });
  await p.click('[data-testid="auth-signout-btn"]');
  assert(await p.$eval('#signout-rec-wrap', x => x.classList.contains('show')));
  assert(await p.$eval('[data-testid="signout-recording-confirm-dialog"]', x => x.innerText.includes('自动关闭录音')));
  await p.click('[data-testid="signout-recording-cancel"]');
  assert.equal(await p.$eval('#signout-rec-wrap', x => x.classList.contains('show')), false);
  assert.equal(await p.evaluate(() => phoneRec.on && agCfg.auth), true);
  await p.click('[data-testid="auth-signout-btn"]');
  await p.click('[data-testid="signout-recording-confirm"]');
  assert.equal(await p.evaluate(() => phoneRec.on), false);
  assert.equal(await p.evaluate(() => agCfg.auth), false);
  await p.click('[data-testid="auth-signin-btn"]');
  assert.equal(await p.evaluate(() => agCfg.auth), true);
  await p.evaluate(() => {
    if (window.__prevPhotoState) {
      agCfg.photoPerm = window.__prevPhotoState.p;
      agCfg.askedPhotoOnRec = window.__prevPhotoState.a;
      delete window.__prevPhotoState;
    }
  });
  await p.click('[data-testid="crumb-back"]');
  // 本地语音引擎与多设备兜底：NT·7 入口
  assert.equal(await p.$eval('[data-testid="nt-btn"]', x => x.innerText.trim()), 'NT·7');
  assert.equal(await p.$$eval('[data-testid="nt-item-recpoint"]', nodes => nodes.length), 1);
  await p.click('[data-testid="nt-btn"]');
  assert(await p.$eval('#nt-pop', x => !x.hidden && x.innerText.includes('Android 多品牌端侧 ASR') && x.innerText.includes('多设备断连兜底')));
  assert(await p.$('[data-testid="nt-item-multi-device-failover"]'));
  await p.click('[data-testid="nt-item-android-asr"]');
  assert(await p.$eval('#p-setsub', x => x.classList.contains('show') && x.innerText.includes('系统转写') && !x.innerText.includes('Google')));
  assert(await p.$eval('[data-testid="nt-badge-local-sub"]', x => x.innerText.trim() === 'NT'));
  assert(await p.$eval('[data-testid="local-help"]', x => x.hidden));
  await p.click('[data-testid="local-engine-help"]');
  assert(await p.$eval('[data-testid="local-help"]', x => !x.hidden));
  await p.$eval('[data-testid="plat-chip-ios26"]', x => x.scrollIntoView({ block: 'center' }));
  await p.click('[data-testid="plat-chip-ios26"]');
  await p.click('[data-testid="crumb-back"]');
  await p.click('[data-testid="set-advanced"]');
  assert.equal(await p.$eval('#sv-local', x => x.innerText.trim()), '系统内置 · 即用');
  assert(await p.$eval('[data-testid="nt-badge-local-row"]', x => x.innerText.trim() === 'NT'));
  await p.$eval('[data-testid="set-local-model"]', x => x.scrollIntoView({ block: 'center' }));
  await p.click('[data-testid="set-local-model"]');
  assert(await p.$eval('#p-setsub', x => x.classList.contains('show') && x.innerText.includes('系统转写') && x.innerText.includes('增强转写')));
  assert.equal(await p.$('[data-testid="local-verify-btn"]'), null);
  assert.equal(await p.$('[data-testid="model-install-all"]'), null);
  assert.equal(await p.$('[data-testid="model-delete-sensevoice-small-int8"]'), null);
  assert(await p.$eval('[data-testid="asr-opt-system"]', x => x.classList.contains('on')));
  await p.$eval('[data-testid="model-dl-asr"]', x => x.scrollIntoView({ block: 'center' }));
  await p.click('[data-testid="model-dl-asr"]');
  await p.waitForSelector('[data-testid="model-delete-sensevoice-small-int8"]', { timeout: 3000 });
  assert(await p.$eval('[data-testid="asr-opt-sensevoice"]', x => x.classList.contains('on')));
  await p.$eval('[data-testid="model-delete-sensevoice-small-int8"]', x => x.scrollIntoView({ block: 'center' }));
  await p.click('[data-testid="model-delete-sensevoice-small-int8"]');
  assert(await p.$eval('#mdl-del-wrap', x => x.classList.contains('show')));
  assert(await p.$eval('[data-testid="model-delete-confirm-dialog"]', x => x.innerText.includes('228 MB') && x.innerText.includes('切回系统模型')));
  await p.click('[data-testid="model-delete-confirm-btn"]');
  assert.equal(await p.$('[data-testid="model-install-all"]'), null);
  assert(await p.$eval('#p-setsub', x => x.innerText.includes('系统转写')));
  assert(await p.$eval('[data-testid="local-help"]', x => x.hidden));
  await p.click('[data-testid="local-engine-help"]');
  // Android GMS（Pixel）：原生端侧语音模型免下载即用，且界面绝不出现 iOS / SpeechAnalyzer 推荐文案
  await p.$eval('[data-testid="plat-chip-android-gms"]', x => x.scrollIntoView({ block: 'center' }));
  await p.click('[data-testid="plat-chip-android-gms"]');
  assert.equal(await p.$eval('#sv-local', x => x.innerText.trim()), '系统内置 · 即用');
  assert(await p.$eval('[data-testid="local-device-summary"]', x => x.innerText.includes('Pixel')));
  assert(await p.$eval('[data-testid="asr-opt-system"]', x => x.classList.contains('on') && x.innerText.includes('系统转写')));
  assert(await p.$eval('#setsub-body', x => {
    const txt = [...x.children].filter(el => el.dataset.testid !== 'local-help').map(el => el.innerText).join('\n');
    return !txt.includes('iOS') && !txt.includes('SpeechAnalyzer');
  }), 'Android GMS 页面不应出现 iOS 模型推荐');
  await p.$eval('[data-testid="model-dl-sys-pack"]', x => x.scrollIntoView({ block: 'center' }));
  await p.click('[data-testid="model-dl-sys-pack"]');
  assert.equal(await p.$('[data-testid="model-dl-sys-pack"]'), null);
  // Android 兼容方案（三星 Galaxy 直连 Google 端侧语音）：兼容方案优先、绕开 Bixby、零 iOS 文案
  await p.$eval('[data-testid="plat-chip-android-compat"]', x => x.scrollIntoView({ block: 'center' }));
  await p.click('[data-testid="plat-chip-android-compat"]');
  assert.equal(await p.$eval('#sv-local', x => x.innerText.trim()), '兼容方案 · 即用');
  assert(await p.$eval('[data-testid="local-status-card"]', x => x.innerText.includes('系统转写') && !x.innerText.includes('三星 Galaxy')));
  assert(await p.$eval('[data-testid="asr-opt-system"]', x => x.classList.contains('on') && x.innerText.includes('系统转写')));
  assert(await p.$eval('#setsub-body', x => {
    const txt = [...x.children].filter(el => el.dataset.testid !== 'local-help').map(el => el.innerText).join('\n');
    return !txt.includes('iOS') && !txt.includes('SpeechAnalyzer');
  }), 'Android 兼容方案页面不应出现 iOS 模型推荐');
  // 国产 Android（HyperOS 等）：隐藏系统选项，将本地 SenseVoice 设为第一选择
  await p.$eval('[data-testid="plat-chip-android-cn"]', x => x.scrollIntoView({ block: 'center' }));
  await p.click('[data-testid="plat-chip-android-cn"]');
  assert.equal(await p.$('[data-testid="asr-opt-system"]'), null);
  assert(await p.$eval('[data-testid="model-install-all"]', x => x.innerText.includes('下载')));
  assert(await p.$eval('#setsub-body', x => {
    const txt = [...x.children].filter(el => el.dataset.testid !== 'local-help').map(el => el.innerText).join('\n');
    return !txt.includes('Xiaomi 15') && !txt.includes('iOS') && !txt.includes('SpeechAnalyzer');
  }));
  // 三星仅 Bixby：明确拦截说明并仅展示 SenseVoice
  await p.$eval('[data-testid="plat-chip-android-bixby"]', x => x.scrollIntoView({ block: 'center' }));
  await p.click('[data-testid="plat-chip-android-bixby"]');
  assert.equal(await p.$('[data-testid="asr-opt-system"]'), null);
  assert(await p.$eval('#setsub-body', x => {
    const txt = [...x.children].filter(el => el.dataset.testid !== 'local-help').map(el => el.innerText).join('\n');
    return !txt.includes('Bixby') && !txt.includes('麦克风') && !txt.includes('iOS') && !txt.includes('SpeechAnalyzer');
  }));
  // 旧 iOS 15–25：同样隐藏不可用系统选项，引导手动下载并在删完后提示云端风险，绝不出现 Android 字样
  await p.$eval('[data-testid="plat-chip-ios-old"]', x => x.scrollIntoView({ block: 'center' }));
  await p.click('[data-testid="plat-chip-ios-old"]');
  assert.equal(await p.$('[data-testid="asr-opt-system"]'), null);
  assert(await p.$eval('#setsub-body', x => {
    const txt = [...x.children].filter(el => el.dataset.testid !== 'local-help').map(el => el.innerText).join('\n');
    return !txt.includes('Android') && !txt.includes('Bixby');
  }));
  await p.waitForSelector('[data-testid="model-install-all"]', { timeout: 3000 });
  await p.$eval('[data-testid="model-install-all"]', x => x.scrollIntoView({ block: 'center' }));
  await p.click('[data-testid="model-install-all"]');
  await p.waitForSelector('[data-testid="asr-opt-sensevoice"].on', { timeout: 4000 });
  await p.$eval('[data-testid="model-delete-sensevoice-small-int8"]', x => x.scrollIntoView({ block: 'center' }));
  await p.click('[data-testid="model-delete-sensevoice-small-int8"]');
  assert(await p.$eval('[data-testid="model-delete-confirm-dialog"]', x => x.innerText.includes('重新下载前暂停转写')));
  await p.click('[data-testid="model-delete-confirm-btn"]');
  await p.waitForSelector('[data-testid="model-install-all"]', { timeout: 3000 });
  await p.$eval('[data-testid="plat-chip-ios26"]', x => x.scrollIntoView({ block: 'center' }));
  await p.click('[data-testid="plat-chip-ios26"]');
  assert(await p.$eval('#p-setsub', x => x.innerText.includes('系统转写')));
  await p.click('[data-testid="crumb-back"]');
  assert(await p.$eval('#p-setting', x => x.classList.contains('show')));
  // 外脑默认自动选模，并且无需先启用云端模型。
  assert.equal(await p.$eval('#sv-cloud', x => x.innerText.trim()), '外脑（Wainao）');
  await p.click('[data-testid="set-cloud-model"]');
  assert.equal(await p.$eval('[data-testid="cloud-provider-wainao"]', x => x.getAttribute('aria-pressed')), 'true');
  assert.equal(await p.$('[data-testid="cloud-enable-switch"]'), null);
  assert.equal(await p.$('[data-testid="cloud-api-key"]'), null);
  await p.click('[data-testid="cloud-provider-deepseek"]');
  assert(await p.$('[data-testid="cloud-api-key"]'));
  assert.equal(await p.$eval('[data-testid="cloud-advanced"]', x => x.open), false);
  await p.click('[data-testid="cloud-test-connection"]');
  assert.equal(await p.$eval('#cloud-connection-status', x => x.innerText), '请输入 API Key');
  await p.type('[data-testid="cloud-api-key"]', 'preview-key');
  await p.click('[data-testid="cloud-test-connection"]');
  assert.equal(await p.$eval('#cloud-connection-status', x => x.innerText), '预览 · 示例模型');
  await p.click('[data-testid="cloud-save-provider"]');
  assert.equal(await p.$eval('#cloud-connection-status', x => x.innerText), '请选择总结模型');
  await p.select('[data-testid="cloud-model-summary"]', 'deepseek-chat');
  await p.click('[data-testid="cloud-save-provider"]');
  assert.equal(await p.$eval('[data-testid="cloud-provider-deepseek"]', x => x.getAttribute('aria-pressed')), 'true');
  await p.click('[data-testid="cloud-provider-custom"]');
  await p.click('[data-testid="cloud-test-connection"]');
  assert.equal(await p.$eval('#cloud-connection-status', x => x.innerText), '请输入有效的 HTTPS API 地址');
  await p.type('[data-testid="cloud-custom-api-input"]', 'https://api.example.com/v1');
  await p.click('[data-testid="cloud-test-connection"]');
  assert(await p.$('[data-testid="cloud-model-summary"]'));
  await p.click('[data-testid="cloud-provider-wainao"]');
  await p.click('[data-testid="cloud-provider-deepseek"]');
  await p.click('[data-testid="cloud-use-configured"]');
  await p.click('[data-testid="crumb-back"]');
  assert.equal(await p.$eval('#sv-cloud', x => x.innerText.trim()), 'DeepSeek');
  await p.$eval('[data-testid="setting-version"]', x => x.scrollIntoView({ block: 'center' }));
  for (let i = 0; i < 7; i++) {
    await p.click('[data-testid="setting-version"]');
  }
  assert.equal(await p.$eval('#lbl-version', x => x.innerText.trim()), '版本（开发者）');
  // 交叉反馈：每分钟自动关联系统相册照片（默认开启开关 + 关后重开弹权限弹窗）+ 灵动岛按机型隐藏
  assert.equal(await p.$eval('[data-testid="sw-photo-sync"]', x => x.getAttribute('aria-checked')), 'true');
  assert(await p.$eval('#sv-photo-imp', x => x.innerText.includes('每分钟随切片自动对齐')));
  await p.$eval('[data-testid="set-photo-import"]', x => x.scrollIntoView({ block: 'center' }));
  await p.click('[data-testid="set-photo-import"]');
  assert.equal(await p.$eval('[data-testid="sw-photo-sync"]', x => x.getAttribute('aria-checked')), 'false');
  assert(await p.$eval('#sv-photo-imp', x => x.innerText.includes('已关闭')));
  await p.$eval('[data-testid="set-photo-import"]', x => x.scrollIntoView({ block: 'center' }));
  await p.click('[data-testid="set-photo-import"]');
  assert(await p.$eval('#photo-perm-wrap', x => x.classList.contains('show')));
  assert(await p.$('[data-testid="photo-perm-dialog"]'));
  await p.click('[data-testid="photo-perm-grant"]');
  assert.equal(await p.$eval('[data-testid="sw-photo-sync"]', x => x.getAttribute('aria-checked')), 'true');
  assert(await p.$eval('#sv-photo-imp', x => x.innerText.includes('每分钟随切片自动对齐')));
  assert(await p.$eval('[data-testid="set-dynamic-island"]', x => !x.hidden));
  await p.$eval('[data-testid="toggle-island-hw"]', x => x.scrollIntoView({ block: 'center' }));
  await p.click('[data-testid="toggle-island-hw"]');
  assert(await p.$eval('[data-testid="set-dynamic-island"]', x => x.hidden));
  await p.$eval('[data-testid="toggle-island-hw"]', x => x.scrollIntoView({ block: 'center' }));
  await p.click('[data-testid="toggle-island-hw"]');
  assert(await p.$eval('[data-testid="set-dynamic-island"]', x => !x.hidden));
  await p.click('[data-testid="set-prompts"]');
  assert(await p.$('[data-testid="agent-prompt-editor"]'));
  await p.click('[data-testid="preset-meeting"]');
  await p.click('[data-testid="prompt-save"]');
  await p.click('[data-testid="crumb-back"]');
  assert.equal(await p.$eval('#sv-preset', x => x.innerText.trim()), '深度会议');
  await p.click('[data-testid="set-extensions"]');
  assert.equal(await p.$eval('[data-testid="tbc-mcp"]', x => x.innerText.trim()), 'TBC');
  assert(await p.$('[data-testid="mcp-add-btn"]'));
  assert(await p.$('[data-testid="sw-agent-web"]'));
  assert(await p.$('[data-testid="sw-agent-records"]'));
  assert(await p.$('[data-testid="sw-agent-health"]'));
  assert(await p.$('[data-testid="agent-search-url-input"]'));
  await p.click('[data-testid="sw-sk-risk"]');
  await p.click('[data-testid="crumb-back"]');
  assert.equal(await p.$eval('#sv-ext', x => x.innerText.trim()), '已启用 6 项');
  // 批量转写周期设置（默认每 15 分钟 → 切换 30 分钟）
  assert.equal(await p.$eval('#sv-transcribe-cycle', x => x.innerText.trim()), '每 15 分钟');
  await p.click('[data-testid="set-transcribe-cycle"]');
  assert(await p.$eval('#cycle-wrap', x => x.classList.contains('show')));
  await p.click('[data-testid="cycle-opt-30"]');
  assert.equal(await p.$eval('#sv-transcribe-cycle', x => x.innerText.trim()), '每 30 分钟');
  // 开发者设置（清洗周期 + 层叠重叠上下文 + 存量重洗）
  await p.click('[data-testid="set-developer"]');
  assert.equal(await p.$eval('[data-testid="dev-cycle-value"]', x => x.innerText.trim()), '15 分钟');
  await p.click('[data-testid="dev-cycle-preset-30"]');
  assert.equal(await p.$eval('[data-testid="dev-cycle-value"]', x => x.innerText.trim()), '30 分钟');
  await p.click('[data-testid="dev-overlap-mode-minutes"]');
  await p.click('[data-testid="dev-overlap-min-5"]');
  assert.equal(await p.$eval('[data-testid="dev-overlap-value"]', x => x.innerText.trim()), '5 分钟');
  await p.click('[data-testid="dev-reclean-btn"]');
  assert(await p.$eval('[data-testid="dev-reclean-status"]', x => x.innerText.includes('30 分钟')));
  await p.click('[data-testid="crumb-back"]');
  assert.equal(await p.$eval('#sv-developer', x => x.innerText.trim()), '每 30 分钟 · 叠 5分');
  await p.click('[data-testid="privacy-entry"]');
  assert(await p.$eval('#p-setsub', x => x.innerText.includes('privacy@reai.chat')));
  await p.click('[data-testid="crumb-back"]');
  // 三元记忆图谱（事件 / 可升格为点的关系 / 人·物·私有概念实体 + 不在场提及人保护 + 状态新陈代谢）
  await p.$eval('[data-testid="set-memory-graph"]', x => x.scrollIntoView({ block: 'center' }));
  await p.click('[data-testid="set-memory-graph"]');
  assert(await p.$eval('#p-setsub', x => x.classList.contains('show') && x.innerText.includes('《007黄金眼》') && x.innerText.includes('可验证小方案')));
  assert(await p.$eval('[data-testid="mg-mentioned-only"]', x => x.innerText.includes('未在场无声纹') && x.innerText.includes('防误绑保护')));
  assert(await p.$eval('[data-testid="mg-rel-upgraded"]', x => x.innerText.includes('升格关系点') && x.innerText.includes('老陈') && x.innerText.includes('当前生效')));
  assert(await p.$eval('[data-testid="mg-rel-archived"]', x => x.innerText.includes('历史归档')));
  await shot('memory-graph');
  await p.click('[data-testid="crumb-back"]');
  // 录音卡物理按键触发（单击 Mark / 长按灵动岛收听 + A/B 先后两条系统消息推送 / 双击暂空预留）
  await p.click('[data-testid="set-hw-button"]');
  assert(await p.$eval('#p-setsub', x => x.innerText.includes('单击') && x.innerText.includes('长按') && x.innerText.includes('双击')));
  await p.click('[data-testid="sub-trig-agent"]');
  assert(await p.$eval('#dyn-island', x => x.classList.contains('show') && x.innerText.includes('前几天看的电影是什么名字')));
  await p.waitForFunction(() => !!document.querySelector('[data-testid="agent-push-a"]'), { timeout: 4000 });
  assert(await p.$eval('[data-testid="agent-push-a"]', x => x.innerText.includes('我现在就去查一下')));
  await p.waitForFunction(() => !!document.querySelector('[data-testid="agent-push-b"]'), { timeout: 5000 });
  assert(await p.$eval('[data-testid="agent-push-b"]', x => x.innerText.includes('《007黄金眼》') && x.innerText.includes('9 月 5 日周三下午') && x.innerText.includes('爆米花')));
  await shot('agent-island-push');
  await p.click('[data-testid="push-dismiss"]');
  assert.equal(await p.$('[data-testid="agent-push-a"]'), null);
  assert(!(await p.evaluate(() => document.body.innerText.includes('模拟') || document.body.innerText.includes('演示'))));
  await p.click('[data-testid="crumb-back"]');
  await p.click('[data-testid="crumb-back"]');
  assert.equal(await p.$$eval('.app-badge', x => x.length), 0, '已对齐项不应再展示不同步/已同步对比徽标');
  await p.click('[data-testid="parity-btn"]');
  assert(await p.$eval('#parity-wrap', x => x.classList.contains('show')));
  assert.equal(await p.$('#parity-tabs'), null, '清理后不再保留 App 超前对比分页');
  assert.equal(await p.$$eval('#parity-list .p-item', x => x.length), 11);
  await p.evaluate(() => closeParity());
  assert.equal(await p.$eval('[data-testid="nc-btn"]', x => x.innerText.trim()), 'NC·1');
  assert((await p.$$eval('.nc-badge', x => x.length)) >= 2);
  await p.click('[data-testid="hw-capsule"]');
  assert(await p.$eval('#sheet', x => x.classList.contains('show')));
  // 默认未连接：弹层先给连接引导，自动扫描三款自有硬件（DYJ* / REAI_VB_*），按 RSSI 从强到弱
  assert(await p.$eval('#dev-connect', x => !x.hidden));
  assert(await p.$eval('#dev-main', x => x.hidden));
  assert(await p.$eval('#conn-sub', x => x.innerText.includes('扫描')));
  await p.waitForFunction(() => document.querySelectorAll('#conn-list .conn-item').length === 3, { timeout: 5000 });
  assert.deepEqual(await p.$$eval('#conn-list .cn', e => e.map(x => x.innerText.trim())), ['T4W25T', 'B7K9Q2', 'L3M8N1']);
  assert.deepEqual(await p.$$eval('#conn-list .cbadge', e => e.map(x => x.innerText.trim())), ['录音卡 V2', '点一机 V1', '语音AI键盘 V2.1']);
  assert(await p.evaluate(() => {
    const items = [...document.querySelectorAll('#conn-list .conn-item')];
    const bgs = items.map(it => getComputedStyle(it.querySelector('.cbadge')).backgroundColor);
    const leftOk = items.every(it => it.querySelector('.cbadge').getBoundingClientRect().left < it.querySelector('.cn').getBoundingClientRect().left);
    return leftOk && new Set(bgs).size === 3;
  }), '产品徽章应置前且分色展示');
  assert.equal(await p.$$eval('#conn-list .conn-item', e => e.length), 3, '非自有硬件设备不应出现');
  // 未绑定硬件时，支持独立开启本机录音，胶囊展示「本机录音」且灵动岛展示 App Logo
  assert(await p.$('[data-testid="phone-rec-row"]'));
  await p.click('[data-testid="phone-rec-toggle"]');
  assert(await p.$eval('[data-testid="capsule-phone-rec"]', x => getComputedStyle(x).display !== 'none' && x.innerText.trim() === '本机录音'));
  assert(await p.$eval('#dyn-island', x => x.classList.contains('show') && !x.querySelector('[data-testid="di-app-logo"]').hidden));
  await p.click('[data-testid="phone-rec-toggle"]');
  assert(!(await p.$eval('#dyn-island', x => x.classList.contains('show'))));
  await shot('device-connect');
  // 目标版验证：超过 60s 后 BLE 列表置灰过期、点击无效，点重新扫描恢复
  await p.evaluate(() => { conn.scanAt = Date.now() - 61000; markScanExpired(); });
  assert(await p.$eval('#conn-sub', x => x.classList.contains('expired') && x.innerText.includes('已过期')));
  assert(await p.$eval('[data-testid="dev-item-DYJV2_T4W25T"]', x => x.classList.contains('expired') && x.getAttribute('aria-disabled') === 'true' && x.innerText.includes('已过期')));
  await p.click('[data-testid="dev-item-DYJV2_T4W25T"]');
  assert(await p.$eval('#dev-connect', x => !x.hidden));
  await p.click('[data-testid="conn-rescan"]');
  await p.waitForFunction(() => {
    const el = document.querySelector('[data-testid="dev-item-DYJV2_T4W25T"]');
    return el && !el.classList.contains('expired') && el.innerText.includes('连接');
  }, { timeout: 5000 });
  await p.click('#conn-list .conn-item');
  await p.waitForFunction(() => !document.getElementById('dev-main').hidden, { timeout: 5000 });
  assert.equal(await p.$eval('#dev-name', x => x.innerText.trim()), 'T4W25T');
  assert(await p.evaluate(() => document.querySelector('[data-testid="dev-header-kind"]').getBoundingClientRect().left < document.getElementById('dev-name').getBoundingClientRect().left));
  assert(await p.$('[data-testid="dev-bt-icon"]'));
  assert(await p.$eval('[data-testid="dev-disconnect"]', x => getComputedStyle(x).borderStyle === 'none' || getComputedStyle(x).borderWidth === '0px'));
  assert.equal(await p.$('[data-testid="tbc-hw-wifi"]'), null, '硬件 Wi-Fi 配网已在 App 实装，不再标 TBC');
  assert(await p.$eval('[data-testid="hw-capsule"]', x => !x.classList.contains('off')));
  // 已连接未录音 = 橙点待机（绿点只代表正在录音）
  assert(await p.$eval('[data-testid="hw-capsule"]', x => x.classList.contains('idle')));
  assert.equal(await p.$eval('.capsule .dot', x => getComputedStyle(x).backgroundColor), 'rgb(255, 149, 0)');
  assert(await p.$eval('.capsule .batt', x => x.classList.contains('lv-hi') && getComputedStyle(x).display !== 'none'));
  // 连上后默认未录音；录音状态行本身就是开关
  assert(await p.$eval('#rec-off', x => getComputedStyle(x).display !== 'none' && x.innerText.includes('未录音')));
  assert.equal(await p.$eval('#rec-sw', x => x.getAttribute('aria-checked')), 'false');
  await p.click('[data-testid="rec-toggle"]');
  assert(await p.$eval('#recval', x => x.classList.contains('on')));
  assert.equal(await p.$eval('#rec-sw', x => x.getAttribute('aria-checked')), 'true');
  // 已连硬件不展示本机录音行，且硬件蓝牙录音同样亮起灵动岛与锁屏实况提示
  assert.equal(await p.$('#dev-main [data-testid="phone-rec-main-row"]'), null, '已连硬件时不应显示本机录音开关行');
  assert(await p.$eval('#dyn-island', x => x.classList.contains('show') && !x.querySelector('[data-testid="di-app-logo"]').hidden && x.innerText.includes('蓝牙录音中') && x.innerText.includes('锁屏实况')));
  assert(!(await p.$eval('[data-testid="hw-capsule"]', x => x.classList.contains('idle'))));
  assert.equal(await p.$eval('.capsule .dot', x => getComputedStyle(x).backgroundColor), 'rgb(52, 199, 89)');
  assert.equal(await p.$('#dev-main .chip-ok'), null);
  assert(await p.$eval('#dev-sub', x => !x.innerText.includes('已连接') && !x.innerText.includes('可用') && x.innerText.includes('固件 2.1.0')));
  assert(await p.$eval('#dev-main', x => x.innerText.includes('可录至') && x.innerText.includes('电量高')));
  // 充电中闪电图标与呼吸效果（顶栏胶囊 + 弹层电量行）
  await p.click('[data-testid="toggle-charge-btn"]');
  assert.equal(await p.$$eval('.batt.charging [data-testid="batt-bolt"]', x => x.filter(el => getComputedStyle(el).display !== 'none').length), 2);
  await p.click('[data-testid="toggle-charge-btn"]');
  assert.equal(await p.$$eval('#dev-main .row', x => x.length), 7);
  assert.equal(await p.$$eval('.batt', x => x.length), 2);
  assert.equal(await p.$$eval('.batt svg', x => x.length), 2);
  assert(['inline-flex', 'flex'].includes(await p.$eval('.recval', x => getComputedStyle(x).display)));
  assert.equal(await p.$$eval('#dev-main .actions', x => x.length), 0);
  assert(await p.$eval('#rec-clock', x => /^\d+:\d{2}:\d{2}$/.test(x.innerText)));
  const ck = await p.$eval('#rec-clock', x => x.innerText);
  const cw = await p.$eval('#rec-clock', x => x.offsetWidth);
  await new Promise(r => setTimeout(r, 1300));
  assert.notEqual(await p.$eval('#rec-clock', x => x.innerText), ck);
  assert.equal(await p.$eval('#rec-clock', x => x.offsetWidth), cw);
  assert(await p.$eval('#sync-rel', x => /刚刚|秒前|分钟前/.test(x.innerText)));
  assert.equal(await p.$$eval('#dev-main .syncico', x => x.length), 0);
  assert(await p.$eval('[data-testid="sync-now"]', x => x.innerText.includes('自动同步') && !!x.querySelector('.syncidle svg')));
  assert(await p.$eval('[data-testid="wifi-row"]', x => x.hidden === true));
  await shot('hardware-capsule');
  await p.click('[data-testid="sync-now"]');
  assert(await p.$eval('#sync-ico.spin svg', x => !!x));
  assert(await p.$eval('#sync-txt', x => x.innerText.includes('正在同步')));
  await new Promise(r => setTimeout(r, 1200));
  assert(await p.$eval('#sync-ico.okcheck', x => !!x));
  assert(await p.$eval('#sync-txt', x => x.innerText.includes('同步成功')));
  // 10 秒冷却：点击无效
  await p.click('[data-testid="sync-now"]');
  await new Promise(r => setTimeout(r, 400));
  assert(await p.$eval('#sync-ico.okcheck', x => !!x));
  await p.click('[data-testid="fw-update"]');
  assert(await p.$eval('#dev-upg', x => !x.hidden && x.innerText.includes('主控芯片') && x.innerText.includes('2.1.0 → 2.2.0') && x.innerText.includes('1.4.2 → 1.5.0')));
  assert(await p.$eval('[data-testid="upg-wifi-row"]', x => !x.hidden && x.textContent.includes('已配置 · 2 个网络') && !!x.querySelector('.rowchev')));
  // Wi-Fi 二级页（仅 Wi-Fi 芯片有升级时从固件更新页进入）：已保存置顶（前3+展开）→ 扫描 → 范围外置灰 → 直连 → 新网络保存 → 返回固件更新页
  await p.click('[data-testid="upg-wifi-row"]');
  assert(await p.$eval('#dev-wifi', x => !x.hidden));
  assert.equal(await p.$('#dev-wifi .tbc-badge'), null);
  assert.equal(await p.$$eval('#wsaved .witem', x => x.length), 3);
  assert(await p.$eval('#wmore', x => !x.hidden && x.innerText.includes('查看更多已保存')));
  assert(await p.$eval('#wstate', x => x.innerText.includes('正在扫描')));
  await p.waitForFunction(() => document.getElementById('wstate') && document.getElementById('wstate').textContent.includes('扫描完成'), { timeout: 8000 });
  assert.equal(await p.$$eval('#wsaved .witem.off', x => x.length), 2);
  assert.equal(await p.$$eval('#wlist .witem', x => x.length), 3);
  assert(await p.$eval('#dev-wifi', x => x.innerText.includes('2.4GHz')));
  // 直连已保存且在范围内的网络
  await p.click('#wsaved .witem:not(.off)');
  assert(await p.$eval('#wsaved', x => x.innerText.includes('正在连接')));
  await p.waitForFunction(() => document.getElementById('wstate') && document.getElementById('wstate').textContent.includes('连接成功'), { timeout: 8000 });
  // 新网络：输入密码 → 保存 → 连接并计数
  await p.click('[data-n="Office-2.4G"]');
  await new Promise(r => setTimeout(r, 200));
  await p.type('#wifi-pwd', 'demo-password');
  await p.click('[data-testid="wifi-connect"]');
  assert(await p.$eval('#wlist .wform', x => x.innerText.includes('正在验证')));
  await p.waitForFunction(() => document.getElementById('wstate') && document.getElementById('wstate').textContent.includes('Office-2.4G 连接成功'), { timeout: 8000 });
  assert(await p.$eval('#wlist', x => x.innerText.includes('已连接')));
  assert.equal(await p.$eval('#upg-wifi-n', x => x.innerText), '5');
  await p.click('[data-testid="wifi-back"]');
  assert(await p.$eval('#dev-upg', x => !x.hidden));
  assert(await p.$eval('[data-testid="upg-wifi-row"]', x => !x.hidden && x.textContent.includes('5 个网络')));
  // 录音进行中点升级：弹出确认弹窗，确认后停硬件录音、自动切本机录音（灵动岛显示 App Logo），升级完成后关闭本机录音并隐藏 Wi-Fi 入口
  await p.click('#upg-btn');
  assert(await p.$eval('[data-testid="ota-rec-confirm-dialog"]', x => !x.hidden && x.innerText.includes('当前正在录音')));
  assert.equal(await p.$eval('#upg-back', x => x.disabled), false);
  await p.click('[data-testid="ota-rec-confirm"]');
  await new Promise(r => setTimeout(r, 120));
  assert(await p.evaluate(() => phoneRec.on === true && rec.on === false));
  assert(await p.$eval('#dyn-island', x => x.classList.contains('show') && !x.querySelector('[data-testid="di-app-logo"]').hidden));
  assert(await p.$eval('#upg-back', x => x.disabled));
  assert(await p.$eval('#upg-warn', x => !x.hidden));
  // 更新中锁定：点空白处弹层不消失
  await p.click('#sheet .backdrop');
  assert(await p.$eval('#sheet', x => x.classList.contains('show')));
  await new Promise(r => setTimeout(r, 1200));
  assert(await p.$eval('#upg-stage', x => x.innerText.includes('主控芯片')));
  await p.waitForFunction(() => document.getElementById('upg-back') && document.getElementById('upg-back').disabled === false, { timeout: 15000 });
  assert(await p.evaluate(() => phoneRec.on === false));
  assert.equal(await p.$eval('#fw-val', x => x.innerText.trim()), '已是最新');
  assert(await p.$eval('#dev-state', x => x.innerText.includes('已更新到 主控 2.2.0 / Wi-Fi 1.5.0')));
  await p.click('[data-testid="fw-update"]');
  assert(await p.$eval('#dev-upg', x => !x.hidden));
  assert(await p.$eval('[data-testid="upg-wifi-row"]', x => x.hidden === true));
  await p.click('#upg-back');
  assert(await p.$eval('#dev-main', x => !x.hidden));
  // 同步冷却结束后恢复箭头，再开启录音以验收 Timeline 顶部实时状态块
  await p.waitForFunction(() => document.querySelector('#sync-ico.syncidle'), { timeout: 13000 });
  assert(await p.$eval('#sync-txt', x => x.innerText.includes('手动同步')));
  await p.click('[data-testid="rec-toggle"]');
  await p.click('#dev-main > .btn:last-child');
  // 状态弹层是从 Setting 页打开的；先回 Timeline 再看记录顶部状态块
  await p.click('[data-testid="nav-timeline"]');

  // 录音中：Timeline 记录顶部有实时状态块（计时跟着走），顶部留白、单行固定高度
  assert(await p.$eval('#live-status', x => x.innerText.includes('正在录音') && !!x.querySelector('#live-clock')));
  const liveRecGeom = await p.evaluate(() => {
    const tabRow = document.querySelector('#p-timeline .tabs').parentElement.getBoundingClientRect();
    const live = document.getElementById('live-status').getBoundingClientRect();
    return { gap: live.top - tabRow.bottom, h: live.height };
  });
  assert(liveRecGeom.gap >= 10, '顶部状态条应留有顶部间距 >=10px，实际 ' + liveRecGeom.gap);
  assert(liveRecGeom.h >= 38 && liveRecGeom.h <= 42, '顶部状态条应保持单行固定高度 ≈40px，实际 ' + liveRecGeom.h);
  // 停止录音：自动同步，状态块切「正在同步」（条内进度指示、同高度）并在完成后收起
  await p.click('[data-testid="hw-capsule"]');
  await new Promise(r => setTimeout(r, 200));
  await p.click('[data-testid="rec-toggle"]');
  assert.equal(await p.$eval('#rec-sw', x => x.getAttribute('aria-checked')), 'false');
  assert(await p.$eval('[data-testid="hw-capsule"]', x => x.classList.contains('idle')));
  await p.evaluate(() => closeSheet());
  await new Promise(r => setTimeout(r, 300));
  assert(await p.$eval('#live-status', x => x.innerText.includes('正在同步')));
  const liveSyncGeom = await p.evaluate(() => {
    const tabRow = document.querySelector('#p-timeline .tabs').parentElement.getBoundingClientRect();
    const el = document.getElementById('live-status');
    const live = el.getBoundingClientRect();
    return {
      gap: live.top - tabRow.bottom,
      h: live.height,
      hasProg: !!el.querySelector('[data-testid="recording-status-progress"]'),
    };
  });
  assert(liveSyncGeom.gap >= 10, '同步态状态条应留有顶部间距 >=10px，实际 ' + liveSyncGeom.gap);
  assert(Math.abs(liveSyncGeom.h - liveRecGeom.h) <= 1, '带进度与录音态状态条高度必须一致，实际 ' + liveSyncGeom.h + ' vs ' + liveRecGeom.h);
  assert(liveSyncGeom.hasProg, '同步态顶部状态条应在条内展示轻量进度指示');
  await p.waitForFunction(() => !document.getElementById('live-status'), { timeout: 6000 });
  // 勾选总结 / 总结 Tab 时不出现在记录顶部
  await p.click('[data-testid="hw-capsule"]');
  await new Promise(r => setTimeout(r, 200));
  await p.click('[data-testid="rec-toggle"]');
  await p.evaluate(() => closeSheet());
  await new Promise(r => setTimeout(r, 300));
  assert(await p.$eval('#live-status', x => x.innerText.includes('正在录音')));
  await p.click('[data-testid="summary-start"]');
  assert.equal(await p.$('#live-status'), null, '勾选总结时不应出现实时状态块');
  await p.click('#sumbar .btn.ghost');
  assert(await p.$eval('#live-status', x => x.innerText.includes('正在录音')));
  await p.click('[data-f="summary"]');
  assert.equal(await p.$('#live-status'), null, '总结 Tab 不应出现实时状态块');
  await p.click('[data-f="all"]');
  // 收尾：停止录音
  await p.click('[data-testid="hw-capsule"]');
  await new Promise(r => setTimeout(r, 200));
  await p.click('[data-testid="rec-toggle"]');
  await p.evaluate(() => closeSheet());
  await new Promise(r => setTimeout(r, 300));
  await p.waitForFunction(() => !document.getElementById('live-status'), { timeout: 6000 });

  assert.equal(await p.evaluate(() => document.documentElement.scrollWidth > innerWidth), false);

  // 宽屏：双栏、左栏常显、固定高度、空态
  await p.setViewport({ width: 900, height: 1100, deviceScaleFactor: 2 });
  await p.reload({ waitUntil: 'domcontentloaded' });
  await new Promise(r => setTimeout(r, 300));
  // 新用户刷新后回简洁首页，旧版完整时间线的验收从展开入口继续。
  if (await p.$eval('[data-testid="focus-expand"]', el => el.offsetWidth > 0)) {
    await p.click('[data-testid="focus-expand"]');
  }
  assert.equal(await p.evaluate(() => getComputedStyle(document.body).display), 'grid');
  assert(await p.$eval('#empty-pane', x => getComputedStyle(x).display === 'flex'));
  assert(await navVisible());
  const hh2 = await p.$eval('header.app', x => x.offsetHeight);
  assert(hh2 >= 54 && hh2 <= 58, '宽屏 header 高度应固定 ≈56，实际 ' + hh2);
  const nh = await p.$eval('nav.bottom', x => x.offsetHeight);
  assert(nh >= 54 && nh <= 58, '宽屏 nav 高度应固定 ≈56，实际 ' + nh);
  await shot('wide-empty');
  await p.click('[data-testid="card-e1"]');
  await p.$eval('[data-testid="detail-e1"]', x => x.scrollIntoView({ block: 'center' }));
  await p.click('[data-testid="detail-e1"]');
  assert(await p.$eval('#p-detail', x => x.classList.contains('show')));
  assert(await p.$eval('#p-timeline', x => x.classList.contains('show') && x.offsetParent !== null));
  assert(await p.$eval('#empty-pane', x => getComputedStyle(x).display === 'none'));
  assert(await navVisible());
  // 宽屏：面包屑停用（恒显标题），栈底时无面板内返回
  assert.equal(await p.$eval('#crumb-back', x => getComputedStyle(x).display), 'none');
  assert(await p.$eval('#app-title', x => getComputedStyle(x).display !== 'none'));
  assert(await p.$eval('#pb-detail', x => x.hidden));
  await shot('wide-detail');
  await p.click('[data-testid="nav-timeline"]');
  assert(await p.$eval('#empty-pane', x => getComputedStyle(x).display === 'flex'));
  assert(await p.$eval('#p-detail', x => !x.classList.contains('show')));
  // 宽屏嵌套：生成总结 → 溯源进详情 → 面板内「‹ 返回总结」→ 再跳回栈内已有的总结（扁平化）
  await p.click('[data-testid="summary-start"]');
  await p.click('.rangebar .chip[data-r="week"]');
  await p.click('[data-testid="generate-summary"]');
  await p.waitForFunction(() => document.getElementById('sum-gen') && document.getElementById('sum-gen').hidden === true, { timeout: 15000 });
  assert(await p.$eval('#p-sumres', x => x.classList.contains('show')));
  assert(await p.$eval('#pb-sum', x => x.hidden));
  await p.click('#stabs button[data-st="src"]');
  // 宽屏滚动到底部留白校验：修复前 height:100% 会导致溢出后底部 padding 丢失（间距=0）
  await p.click('#stabs button[data-st="all"]');
  const wideSumBottomGap = await p.evaluate(() => {
    const sc = document.getElementById('sidecol');
    sc.scrollTop = sc.scrollHeight;
    const scRect = sc.getBoundingClientRect();
    const items = [...document.querySelectorAll('#p-sumres .srclist .srcitem')];
    const last = items[items.length - 1];
    return scRect.bottom - last.getBoundingClientRect().bottom;
  });
  assert(wideSumBottomGap >= 44, '宽屏总结结果页滚到底部必须保留留白 padding（>=44px），实际 ' + wideSumBottomGap);
  const wideTlBottomGap = await p.evaluate(() => {
    const rc = document.getElementById('rootcol');
    rc.scrollTop = rc.scrollHeight;
    const rcRect = rc.getBoundingClientRect();
    const cards = [...document.querySelectorAll('#p-timeline #feed .card')];
    const last = cards[cards.length - 1];
    return rcRect.bottom - last.getBoundingClientRect().bottom;
  });
  assert(wideTlBottomGap >= 44, '宽屏 Timeline 滚到底部必须保留留白 padding（>=44px），实际 ' + wideTlBottomGap);
  await p.click('#stabs button[data-st="src"]');
  await p.click('[data-testid="src-e1"]');
  assert(await p.$eval('#p-detail', x => x.classList.contains('show')));
  assert(await p.$eval('#pb-detail', x => !x.hidden && x.innerText.includes('返回总结')));
  await shot('wide-nested');
  await p.click('#pb-detail');
  assert(await p.$eval('#p-sumres', x => x.classList.contains('show')));
  await p.click('#stabs button[data-st="src"]');
  await p.click('[data-testid="src-e1"]');
  assert(await p.$eval('#p-detail', x => x.classList.contains('show')));
  await p.click('[data-testid="det-tab-refs"]');
  await p.click('[data-testid^="ref-"]');
  assert(await p.$eval('#p-sumres', x => x.classList.contains('show')));
  assert(await p.$eval('#pb-sum', x => x.hidden));
  // 直接点左侧列表（根上下文）→ 栈重置为单层，不出现「返回记录」
  await p.click('[data-testid="card-e4"]');
  await p.click('[data-testid="detail-e4"]');
  assert(await p.$eval('#p-detail', x => x.classList.contains('show')));
  assert(await p.$eval('#pb-detail', x => x.hidden));
  // 会话存储：刷新后右栏页面与总结卡保留
  await p.reload({ waitUntil: 'domcontentloaded' });
  await new Promise(r => setTimeout(r, 300));
  // 新用户刷新后回简洁首页，旧版完整时间线的验收从展开入口继续。
  if (await p.$eval('[data-testid="focus-expand"]', el => el.offsetWidth > 0)) {
    await p.click('[data-testid="focus-expand"]');
  }
  assert(await p.$eval('#p-detail', x => x.classList.contains('show')));
  assert(await p.$eval('#dt-h3', x => x.innerText.includes('发布窗口')));
  assert(await p.$eval('#pb-detail', x => x.hidden));
  await p.click('[data-testid="nav-timeline"]');
  assert(await p.$eval('#empty-pane', x => getComputedStyle(x).display === 'flex'));
  // sessionStorage 同标签页跨刷新保留：窄屏段 1 张 + 宽屏段 1 张
  // demo 卡每次初始化都会补回；这里验证 sessionStorage 里的两张生成卡
  assert.equal(await p.$$eval('.card[data-kind="summary"]:not([data-id="sum-demo"])', x => x.length), 2);

  // 目标版三项新特性（TBC）：1) GPS 圈地运动；2) 睡眠 × 心率/HRV 对话情绪标定；3) 底部日出 AI 空间（Her OS1 + 有人味轻聊）
  await p.setViewport({ width: 390, height: 844, deviceScaleFactor: 2 });
  await p.click('[data-testid="nav-timeline"]');
  assert(await p.$eval('[data-testid="territory-card"]', x => !x.hidden && x.innerText.includes('老陈') && x.innerText.includes('TBC')));
  await p.click('[data-testid="territory-card"]');
  assert(await p.$eval('#territory-wrap', x => x.classList.contains('show')));
  assert(await p.$eval('[data-testid="tr-zone-today"]', x => x.tagName.toLowerCase() === 'polygon'));
  assert.equal(await p.$eval('[data-testid="tr-fast-route"] path', x => x.getAttribute('fill')), 'none', '高速骑行/驾车路段只画虚线，不填充圈地');
  assert(await p.$eval('[data-testid="tr-total-area"]', x => x.innerText.includes('0.42 km²')));
  const sw0 = await p.$eval('[data-testid="tr-path-afternoon"]', x => parseFloat(x.getAttribute('stroke-width')));
  await p.click('[data-testid="tr-walk-plus-btn"]');
  await p.click('[data-testid="tr-walk-plus-btn"]');
  const sw2 = await p.$eval('[data-testid="tr-path-afternoon"]', x => parseFloat(x.getAttribute('stroke-width')));
  assert(sw2 > sw0, `同路径走得越多线条应越粗: ${sw0} -> ${sw2}`);
  await p.click('[data-testid="tr-color-sky"]');
  await p.$eval('[data-testid="territory-sign-inp"]', el => { el.value = '陈哥'; el.dispatchEvent(new Event('input', { bubbles: true })); });
  await p.click('[data-testid="tr-close-loop-btn"]');
  assert(await p.$eval('[data-testid="tr-zone-afternoon"]', x => x.tagName.toLowerCase() === 'polygon' && x.getAttribute('fill') === '#2563EB'));
  assert(await p.$eval('[data-testid="tr-total-area"]', x => x.innerText.includes('陈哥 · 0.69 km²')));
  await shot('territory-map');
  await p.evaluate(() => closeTerritorySheet());

  await p.evaluate(() => openDetail('e1', true));
  assert(await p.$eval('#dt-bio-box', x => !x.hidden));
  assert(await p.$eval('[data-testid="bio-sleep-baseline"]', x => x.innerText.includes('深睡') && x.innerText.includes('HRV 48ms')));
  assert(await p.$('[data-testid="bio-chart-svg"]'));
  assert(await p.$eval('[data-testid="turn-bio-e1-3"]', x => x.innerText.includes('静坐 0 步/分') && x.innerText.includes('情绪波动') && x.innerText.includes('HRV 22ms')));
  assert(await p.$eval('[data-testid="turn-bio-e1-6"]', x => x.innerText.includes('106 步/分') && x.innerText.includes('非情绪')));
  await shot('bio-emotion-detail');
  await p.click('[data-testid="crumb-back"]');

  await p.click('[data-testid="nav-ai-sunrise"]');
  assert(await p.$eval('#ai-space', x => x.classList.contains('show')));
  assert(await p.$eval('#ai-her-pane', x => !x.hidden), '日出 AI 默认进入《Her》OS1 沉浸通话形态');
  assert(await p.$eval('#ai-chat-pane', x => x.hidden));
  await p.click('[data-testid="ai-her-prompt-mood"]');
  await new Promise(r => setTimeout(r, 360));
  const herPixels = await p.$eval('[data-testid="ai-her-canvas"]', cv => {
    const ctx = cv.getContext('2d').getImageData(0, 0, cv.width, cv.height).data;
    let cnt = 0; for (let i = 3; i < ctx.length; i += 16) if (ctx[i] > 20) cnt++;
    return cnt;
  });
  assert(herPixels > 50, '《Her》OS1 蠕动声波条纹圆环应正常绘制');
  assert((await p.$$eval('#ai-her-emojis .her-emoji', els => els.length)) >= 1, '情绪起伏应冒出无声小心思 emoji');
  await shot('ai-her-os1');

  await p.click('[data-testid="ai-mode-chat"]');
  assert(await p.$eval('#ai-chat-pane', x => !x.hidden));
  await p.click('[data-testid="ai-quick-1"]');
  await new Promise(r => setTimeout(r, 220));
  assert(await p.$('[data-testid="ai-typing-bubble"]'), '工作时仅显示极简 typing 省略点');
  const latestReact = await p.$$eval('.ai-msg.me .ai-react', els => els[els.length - 1].innerText);
  assert(latestReact.includes('get'), '发出任务后应实时贴上轻确认反应徽章: ' + latestReact);
  const chatTxtBusy = await p.$eval('#ai-chat-pane', x => x.innerText);
  assert(!chatTxtBusy.includes('思考过程') && !chatTxtBusy.includes('调用工具'), '轻聊不应展示冰冷工具/思考链');
  await new Promise(r => setTimeout(r, 600));
  assert.equal(await p.$('[data-testid="ai-typing-bubble"]'), null);
  await shot('ai-human-chat');
  await p.click('[data-testid="ai-space-close"]');
  assert(!(await p.$eval('#ai-space', x => x.classList.contains('show'))));

  // 行为与健康信号已从 NC 落地；目标版仍保留圈地与生理信号的 TBC 入口
  // 验证目标版（index.html）：OS1 保持纯粹（仅沉浸通话/轻聊），专业 Agent App 挂载在 Timeline「总结」后方
  assert.equal(await p.$('[data-testid="ai-mode-apps"]'), null, 'OS1 不应出现专业应用第 3 形态');
  await p.click('[data-testid="nc-btn"]');
  assert(await p.$eval('#nc-pop', x => !x.hidden));
  await p.click('[data-testid="nc-item-pro-apps"]');
  assert(await p.$eval('#p-timeline', x => x.classList.contains('show')));
  assert(await p.$eval('[data-testid="tl-tab-app-crm_minutes"]', x => x.classList.contains('on')));
  assert(await p.$eval('#tl-proapp-pane', x => !x.hidden));
  assert(await p.$('[data-testid="proapp-locked-box"]'));
  assert.equal(await p.evaluate(() => document.documentElement.scrollWidth <= window.innerWidth), true, 'index.html Timeline 专业应用 390px 不能横向溢出');
  await p.click('[data-f="all"]');
  await p.click('[data-testid="nav-setting"]');
  await p.click('[data-testid="set-advanced"]');
  assert(await p.$('[data-testid="set-health-location"]'));
  await p.$eval('[data-testid="set-health-location"]', x => x.scrollIntoView({ block: 'center' }));
  await p.click('[data-testid="set-health-location"]');
  assert(await p.$('[data-testid="health-sync-switch"]'));
  assert.equal(await p.$$eval('#p-setsub .nc-badge:not(#advanced-settings *)', x => x.length), 0);
  assert(await p.$('[data-testid="health-to-territory"]'), '目标版保留 GPS 圈地 TBC');
  assert(await p.$('[data-testid="health-to-bio-detail"]'), '目标版保留生理信号 TBC');
  await p.click('[data-testid="crumb-back"]');
  assert.equal(await p.$('[data-testid="account-delete-entry"]'), null, 'index.html 不应提供注销账号入口');

  // 当前版本基线（current.html · App 已有功能）：零 TBC 标记、保持两栏底栏、无日出 AI 与目标版新项
  const pCur = await b.newPage();
  await pCur.setViewport({ width: 390, height: 844, deviceScaleFactor: 2 });
  pCur.on('pageerror', e => errors.push('current.html: ' + e.message));
  pCur.on('request', r => { if (!r.url().startsWith('file:') && !r.url().startsWith('data:')) net.push(r.url()) });
  await pCur.goto(pathToFileURL(path.join(__dirname, 'current.html')).href);
  await pCur.evaluate(verifyTimelineLessonInPage, true);
  assert.equal(await pCur.title(), '当前版本 · 录音卡（App 已有功能）');
  assert.equal(await pCur.$eval('[data-testid="parity-btn"]', x => x.innerText.trim()), '当前版');
  assert.equal(await pCur.$eval('[data-testid="ver-switch-target"]', x => x.getAttribute('href')), 'index.html');
  assert.equal(await p.$eval('[data-testid="ver-switch-current"]', x => x.getAttribute('href')), 'current.html');
  assert.equal(await pCur.$$eval('.tbc-badge', x => x.length), 0, 'current.html 不应出现 TBC 标记');
  assert.deepEqual(await pCur.$$eval('nav.bottom button', e => e.map(x => x.innerText.trim())), ['Timeline', 'OS1', 'Setting'], 'current.html 底栏已晋升接入 OS1 入口');
  const curSunriseRise = await pCur.evaluate(() => {
    const navTop = document.querySelector('nav.bottom').getBoundingClientRect().top;
    const orbTop = document.querySelector('[data-testid="nav-ai-sunrise"] .ai-sunrise-orb').getBoundingClientRect().top;
    return navTop - orbTop;
  });
  assert(curSunriseRise >= 14, 'current.html 底部日出圆钮应高于底栏顶部 >=14px，实际 ' + curSunriseRise);
  await pCur.click('[data-testid="nav-ai-sunrise"]');
  assert(await pCur.$eval('#ai-space', x => x.classList.contains('show')));
  assert.equal(await pCur.$$eval('#ai-space .tbc-badge', x => x.length), 0);
  await pCur.click('[data-testid="ai-her-prompt-mood"]');
  await new Promise(r => setTimeout(r, 360));
  const curHerPixels = await pCur.$eval('[data-testid="ai-her-canvas"]', cv => {
    const ctx = cv.getContext('2d').getImageData(0, 0, cv.width, cv.height).data;
    let cnt = 0; for (let i = 3; i < ctx.length; i += 16) if (ctx[i] > 20) cnt++;
    return cnt;
  });
  assert(curHerPixels > 50, 'current.html 《Her》OS1 声波圆环应正常绘制');
  await pCur.click('[data-testid="ai-mode-chat"]');
  assert(await pCur.$eval('#ai-chat-pane', x => !x.hidden));
  await pCur.click('[data-testid="ai-quick-1"]');
  await new Promise(r => setTimeout(r, 220));
  assert(await pCur.$('[data-testid="ai-typing-bubble"]'), 'current.html 轻聊等待态应显示极简 typing 点');
  const curBusyTxt = await pCur.$eval('#ai-chat-pane', x => x.innerText);
  assert(!curBusyTxt.includes('思考过程') && !curBusyTxt.includes('调用工具'));
  await new Promise(r => setTimeout(r, 600));
  assert.equal(await pCur.$('[data-testid="ai-typing-bubble"]'), null);
  assert(await pCur.$('[data-testid="ai-chat-clear"]'));
  await pCur.click('[data-testid="ai-space-close"]');
  assert(!(await pCur.$eval('#ai-space', x => x.classList.contains('show'))));
  assert.equal(await pCur.$eval('[data-testid="nc-btn"]', x => x.innerText.trim()), 'NC·1', 'current.html 顶栏应展示待确认 NC·1 胶囊');
  assert((await pCur.$$eval('.nc-badge', x => x.length)) >= 2, 'current.html 应展示专业 Agent App NC 徽标');
  assert.equal(await pCur.$$eval('.card[data-kind="daily"], .card[data-kind="dream"]', x => x.length), 0);
  assert(!(await pCur.evaluate(() => document.body.innerText.includes('模拟') || document.body.innerText.includes('演示'))));
  // 验证当前版同样具备：总结卡左下图片数、未归类双列正方形详情页与「不归类」按钮、总结正文自然穿插配图
  assert(await pCur.$eval('[data-testid="card-sum-demo"] .when', x => x.textContent.includes('已选 1 片段 · 含 2 张图片')));
  await pCur.click('[data-testid="card-unc-0"]');
  assert(await pCur.$eval('#p-unc', x => x.classList.contains('show')));
  assert.equal(await pCur.$$eval('#uncp-body .unc-tile', x => x.length), 1);
  await pCur.click('[data-testid="crumb-back"]');
  await pCur.click('[data-testid="unc-dismiss-day-0"]');
  assert.equal(await pCur.$('[data-testid="card-unc-0"]'), null, '点击卡片右下角「不归类」后未归类卡片应收起');
  await pCur.click('[data-testid="card-sum-demo"]');
  assert(await pCur.$('[data-testid="sum-ov-inline-photo"]'));
  assert(await pCur.$('[data-testid="mleaf-pic-e2-0"]'));
  assert(await pCur.$('[data-testid="pt-figs-0"]'));
  assert.deepEqual(await pCur.$$eval('#stabs button', e => e.map(x => x.innerText.trim())), ['全部', '概览', '逻辑结构', '信息点', '行动项', '全文', '来源记录']);
  assert(await pCur.$eval('[data-testid="sum-fulltext-body"]', x => x.innerText.trim().length > 10));
  assert.equal(await pCur.$('[data-testid="sum-mark-speaker-btn"]'), null, '全文直接点击说话人命名，不再展示复杂按钮');
  assert.equal(await pCur.$('[data-testid="nc-ft-merge"]'), null);
  assert.equal(await pCur.$('[data-testid="account-delete-entry"]'), null, 'current.html 不应提供注销账号入口');
  // 全文同说话人连续发言应合并为单段整段（e2 共 5 条 dlg，首两条均为说话人 2，合并后为 4 组）
  assert.equal(await pCur.$$eval('#sec-ft [data-testid^="sum-ft-group-e2-"]', e => e.length), 4);
  assert(await pCur.$eval('[data-testid="sum-ft-group-e2-0"]', x => x.innerText.includes('偏慢') && x.innerText.includes('两三秒')));
  assert.equal(await pCur.$$eval('#export-pop .export-fmt-btn', e => e.length), 4);
  assert(await pCur.$eval('#exp-mode-ai', x => x.classList.contains('on')));
  assert.equal(await pCur.$('[data-testid="export-mark-speaker-btn"]'), null, '导出弹层不应出现标记说话人按钮');
  // 点击全文说话人弹出极简命名弹窗（记住声音、同改其余 X 处、最近 5 个名称、可能为他提示）
  await pCur.click('[data-testid="sum-ft-who-e2-0"]');
  assert(await pCur.$eval('#spk-quick-wrap', x => x.classList.contains('show')));
  assert(await pCur.$eval('[data-testid="qspk-fuzzy-hint"]', x => x.innerText.includes('可能为') && x.innerText.includes('张总')));
  assert.equal(await pCur.$eval('[data-testid="qspk-chk-remember"]', x => x.checked), true);
  assert.equal(await pCur.$eval('[data-testid="qspk-chk-batch"]', x => x.checked), true);
  assert.equal(await pCur.$eval('[data-testid="qspk-other-cnt"]', x => x.textContent.trim()), '2');
  assert.equal(await pCur.$$eval('[data-testid="qspk-recent-list"] .qspk-chip', e => e.length), 5);
  // 取消勾选「同时修改其他 X 处」时，只修改当前这 1 处
  await pCur.click('[data-testid="qspk-chk-batch"]');
  await pCur.$eval('[data-testid="qspk-name-inp"]', x => { x.value = '陈总'; x.dispatchEvent(new Event('input', { bubbles: true })); });
  await pCur.click('[data-testid="qspk-save-btn"]');
  assert(!(await pCur.$eval('#spk-quick-wrap', x => x.classList.contains('show'))));
  assert.equal(await pCur.$$eval('#sec-ft [data-testid^="sum-ft-group-e2-"]', e => e.length), 5, '只改首句后与次句说话人不同应拆开');
  assert(await pCur.$eval('[data-testid="sum-ft-who-e2-0"]', x => x.innerText.includes('陈总')));
  assert(await pCur.$eval('[data-testid="sum-ft-who-e2-1"]', x => x.innerText.includes('说话人 2')));
  // 再次勾选「同时修改其他 X 处」并用「可能为：张总」快捷填入
  await pCur.click('[data-testid="sum-ft-who-e2-1"]');
  await pCur.click('[data-testid="qspk-apply-hint"]');
  assert.equal(await pCur.$eval('[data-testid="qspk-name-inp"]', x => x.value), '张总');
  await pCur.click('[data-testid="qspk-save-btn"]');
  assert.equal(await pCur.$$eval('#sec-ft [data-testid^="sum-ft-group-e2-"]', e => e.length), 4);
  assert(await pCur.$eval('[data-testid="sum-ft-who-e2-0"]', x => x.innerText.includes('张总')));
  assert(await pCur.evaluate(() => diClockHTML(3660).includes('di-colon') && diClockHTML(3661).includes('dim')));
  await pCur.click('[data-testid="crumb-back"]');
  // 验证「当前版」已落地清单、合并分片徽标及声纹管理（5 常用槽位含我的声音+单独录音 / 不限人数人物库）
  assert.equal(await pCur.$eval('[data-testid="ver-switch-target"]', x => x.innerText.trim()), '目标版·11');
  assert.equal(await pCur.$eval('[data-testid="nc-btn"]', x => x.innerText.trim()), 'NC·1', 'current.html 顶栏应展示 NC·1 胶囊');
  assert((await pCur.$$eval('.nc-badge', x => x.length)) >= 2, 'current.html 应展示专业 Agent App NC 徽标');
  await pCur.click('[data-testid="nav-setting"]');
  await pCur.click('[data-testid="set-advanced"]');
  await pCur.$eval('[data-testid="set-local-model"]', x => x.scrollIntoView({ block: 'center' }));
  await pCur.click('[data-testid="set-local-model"]');
  await pCur.click('[data-testid="asr-opt-byo-cloud"]');
  assert(await pCur.$eval('#p-setsub', x => x.classList.contains('show')));
  assert(await pCur.$eval('[data-testid="asr-opt-byo-cloud"]', x => x.classList.contains('on')));
  assert(await pCur.$('[data-testid="nc-byo-asr-card"]'));
  await pCur.click('[data-testid="byo-asr-save-btn"]');
  assert(await pCur.$eval('[data-testid="byo-asr-status"]', x => x.innerText.includes('已连接')));
  assert(await pCur.$eval('#sv-local', x => x.innerText.includes('Qwen3-ASR-0.6B')));
  await pCur.click('[data-testid="asr-opt-system"]');
  assert.equal(await pCur.$eval('#sv-local', x => x.innerText.trim()), '系统内置 · 即用');
  assert(await pCur.$('[data-testid="nc-hotwords-card"]'));
  const hwCountBefore = await pCur.$$eval('#hotwords-list > span', xs => xs.length);
  await pCur.type('[data-testid="hotword-inp"]', '端侧热词校准');
  await pCur.click('[data-testid="hotword-add-btn"]');
  assert(await pCur.$eval('#hotwords-list', x => x.innerText.includes('端侧热词校准')));
  await pCur.click('[data-testid="hotword-del-5"]');
  assert.equal(await pCur.$$eval('#hotwords-list > span', xs => xs.length), hwCountBefore);
  await pCur.click('[data-testid="crumb-back"]');
  await pCur.click('[data-testid="sw-privacy-lock"]');
  assert.equal(await pCur.$eval('[data-testid="sw-privacy-lock"]', x => x.getAttribute('aria-checked')), 'true');
  await pCur.click('[data-testid="sw-privacy-lock"]');
  assert.equal(await pCur.$eval('[data-testid="sw-privacy-lock"]', x => x.getAttribute('aria-checked')), 'false');
  await pCur.click('[data-testid="crumb-back"]');
  await pCur.click('[data-testid="nav-timeline"]');
  await pCur.click('[data-testid="parity-btn"]');
  assert(await pCur.$eval('#parity-wrap', x => x.classList.contains('show')));
  assert((await pCur.$$eval('#parity-list .p-item', x => x.length)) >= 9);
  await pCur.evaluate(() => closeParity());
  assert(await pCur.$eval('[data-testid="ev-merge-badge-e1"]', x => x.innerText.includes('已合并 6 分片')));
  assert(await pCur.$eval('[data-testid="fork-card-demo"]', x => x.innerText.includes('录音卡 V2') && x.innerText.includes('手机本机')));
  assert.equal(await pCur.$eval('[data-testid="nt-badge-fork-card"]', x => x.innerText.trim()), 'NT');
  assert(await pCur.$('[data-testid="fork-col-ble"]'));
  assert(await pCur.$('[data-testid="fork-col-phone"]'));
  assert.equal(await pCur.evaluate(() => document.documentElement.scrollWidth <= window.innerWidth), true);
  // 当前版验证：总结卡内联位置 + 无意义碎碎念胶囊 + 滚动区间连选 + 批量转写周期设置
  const curE1Top = await pCur.$eval('[data-testid="card-e1"]', x => x.getBoundingClientRect().top);
  const curSumTop = await pCur.$eval('[data-testid="card-sum-demo"]', x => x.getBoundingClientRect().top);
  const curE2Top = await pCur.$eval('[data-testid="card-e2"]', x => x.getBoundingClientRect().top);
  assert(curE1Top < curSumTop && curSumTop < curE2Top, 'current.html 总结卡应在 e1 之下、e2 之上');
  assert(await pCur.$eval('[data-testid="trivial-cluster-0"]', x => x.innerText.includes('无意义碎碎念 · 2 段')));
  await pCur.click('[data-testid="summary-start"]');
  await pCur.click('[data-testid="card-e1"]');
  await pCur.evaluate(() => { window.scrollTo(0, document.body.scrollHeight); updateStickyRange(); });
  await pCur.waitForSelector('[data-testid="sticky-select-bottom"].show', { timeout: 2000 });
  await pCur.click('[data-testid="sticky-select-bottom"]');
  assert(await pCur.$eval('#sel-count2', x => parseInt(x.innerText.replace(/\D/g, ''), 10) >= 3));
  await pCur.click('#sumbar .btn.ghost');
  assert.equal(await pCur.$eval('[data-testid="nt-btn"]', x => x.innerText.trim()), 'NT·7');
  assert.equal(await pCur.$$eval('[data-testid="nt-item-recpoint"]', nodes => nodes.length), 1);
  await pCur.click('[data-testid="nt-btn"]');
  assert(await pCur.$('[data-testid="nt-item-multi-device-failover"]'));
  await pCur.click('[data-testid="nt-btn"]');
  await pCur.click('[data-testid="nav-setting"]');
  await pCur.click('[data-testid="set-advanced"]');
  assert.equal(await pCur.$eval('#sv-transcribe-cycle', x => x.innerText.trim()), '每 15 分钟');
  await pCur.click('[data-testid="set-transcribe-cycle"]');
  await pCur.click('[data-testid="cycle-opt-30"]');
  assert.equal(await pCur.$eval('#sv-transcribe-cycle', x => x.innerText.trim()), '每 30 分钟');
  assert.equal(await pCur.$eval('#sv-local', x => x.innerText.trim()), '系统内置 · 即用');
  assert(await pCur.$eval('[data-testid="nt-badge-local-row"]', x => x.innerText.trim() === 'NT'));
  await pCur.$eval('[data-testid="set-local-model"]', x => x.scrollIntoView({ block: 'center' }));
  await pCur.click('[data-testid="set-local-model"]');
  assert(await pCur.$('[data-testid="asr-engine-group"]'));
  assert(await pCur.$eval('[data-testid="nt-badge-local-sub"]', x => x.innerText.trim() === 'NT'));
  assert(await pCur.$eval('[data-testid="asr-opt-system"]', x => x.classList.contains('on')));
  assert(await pCur.$('[data-testid="model-dl-asr"]'));
  assert(await pCur.$eval('[data-testid="local-help"]', x => x.hidden));
  await pCur.click('[data-testid="local-engine-help"]');
  assert(await pCur.$eval('[data-testid="local-help"]', x => !x.hidden));
  await pCur.$eval('[data-testid="plat-chip-android-gms"]', x => x.scrollIntoView({ block: 'center' }));
  await pCur.click('[data-testid="plat-chip-android-gms"]');
  assert(await pCur.$eval('[data-testid="asr-opt-system"]', x => x.classList.contains('on') && x.innerText.includes('系统转写')));
  assert(await pCur.$eval('#setsub-body', x => {
    const txt = [...x.children].filter(el => el.dataset.testid !== 'local-help').map(el => el.innerText).join('\n');
    return !txt.includes('iOS') && !txt.includes('SpeechAnalyzer');
  }));
  await pCur.$eval('[data-testid="plat-chip-android-compat"]', x => x.scrollIntoView({ block: 'center' }));
  await pCur.click('[data-testid="plat-chip-android-compat"]');
  assert.equal(await pCur.$eval('#sv-local', x => x.innerText.trim()), '兼容方案 · 即用');
  assert(await pCur.$eval('[data-testid="asr-opt-system"]', x => x.classList.contains('on') && x.innerText.includes('系统转写')));
  assert(await pCur.$eval('#setsub-body', x => {
    const txt = [...x.children].filter(el => el.dataset.testid !== 'local-help').map(el => el.innerText).join('\n');
    return !txt.includes('iOS') && !txt.includes('SpeechAnalyzer');
  }));
  await pCur.$eval('[data-testid="plat-chip-android-cn"]', x => x.scrollIntoView({ block: 'center' }));
  await pCur.click('[data-testid="plat-chip-android-cn"]');
  assert.equal(await pCur.$('[data-testid="asr-opt-system"]'), null);
  await pCur.$eval('[data-testid="plat-chip-android-bixby"]', x => x.scrollIntoView({ block: 'center' }));
  await pCur.click('[data-testid="plat-chip-android-bixby"]');
  assert.equal(await pCur.$('[data-testid="asr-opt-system"]'), null);
  await pCur.$eval('[data-testid="plat-chip-ios26"]', x => x.scrollIntoView({ block: 'center' }));
  await pCur.click('[data-testid="plat-chip-ios26"]');
  assert((await pCur.$$eval('.nc-badge', x => x.length)) >= 2);
  assert.equal(await pCur.$$eval('.tbc-badge', x => x.length), 0);
  assert((await pCur.$$eval('.nt-badge', x => x.length)) >= 1);
  await pCur.click('[data-testid="crumb-back"]');
  await pCur.evaluate(() => { agCfg.local.spk = 'none'; syncSetSummary(); });
  await pCur.$eval('[data-testid="set-voiceprint"]', x => x.scrollIntoView({ block: 'center' }));
  await pCur.click('[data-testid="set-voiceprint"]');
  assert(await pCur.$('[data-testid="voiceprint-install-btn"]'));
  await pCur.click('[data-testid="voiceprint-install-btn"]');
  await pCur.waitForFunction(() => agCfg.local.spk === 'ready', { timeout: 3000 });
  assert.equal(await pCur.$('[data-testid="voiceprint-install-btn"]'), null);
  assert.equal(await pCur.$$eval('[data-testid="vp-frequent-section"] .vp-slot', e => e.length), 5);
  assert(await pCur.$eval('[data-testid="vp-slot-1"]', x => x.innerText.includes('我的声音') && x.innerText.includes('3 组样本')));
  await pCur.click('[data-testid="vp-record-self-btn"]');
  await pCur.waitForFunction(() => document.querySelector('[data-testid="vp-record-countdown-dialog"]'), { timeout: 2000 });
  await pCur.waitForFunction(() => document.querySelector('[data-testid="vp-slot-1"]').innerText.includes('4 组样本'), { timeout: 6000 });
  assert(await pCur.$('[data-testid^="vp-sample-"]'), '录音样本应为可点胶囊条');
  assert((await pCur.$$eval('[data-testid="vp-library-section"] [data-testid^="vp-lib-person-"]', e => e.length)) >= 7, '人物库人数应大于 5（无上限）');
  await pCur.click('[data-testid="crumb-back"]');
  await pCur.$eval('[data-testid="set-developer"]', x => x.scrollIntoView({ block: 'center' }));
  await pCur.click('[data-testid="set-developer"]');
  await pCur.click('[data-testid="dev-cycle-preset-60"]');
  await pCur.click('[data-testid="dev-overlap-para-5"]');
  await pCur.click('[data-testid="dev-reclean-btn"]');
  assert(await pCur.$eval('[data-testid="dev-reclean-status"]', x => x.innerText.includes('1 小时')));
  await pCur.click('[data-testid="crumb-back"]');
  assert.equal(await pCur.$eval('#sv-developer', x => x.innerText.trim()), '每 1 小时 · 叠 5段');
  await pCur.click('[data-testid="crumb-back"]');
  await pCur.$eval('[data-testid="set-auth-entry"]', x => x.scrollIntoView({ block: 'center' }));
  await pCur.click('[data-testid="set-auth-entry"]');
  await pCur.click('[data-testid="auth-open-login-page"]');
  assert(await pCur.$eval('#login-gate', x => x.classList.contains('show')));
  await pCur.click('[data-testid="login-apple"]');
  assert.equal(await pCur.$eval('#login-gate', x => x.classList.contains('show')), false);
  // 当前版验证：连接硬件后不显示本机录音行；硬件蓝牙录音同步点亮灵动岛/锁屏实况并挂起待命；蓝牙意外断开自动开启本机保底录音
  await pCur.click('[data-testid="hw-capsule"]');
  await pCur.waitForFunction(() => document.querySelectorAll('#conn-list .conn-item').length === 3, { timeout: 5000 });
  assert(await pCur.$('[data-testid="phone-rec-row"]'), '未连硬件时应显示独立本机录音行');
  await pCur.click('#conn-list .conn-item');
  await pCur.waitForFunction(() => !document.getElementById('dev-main').hidden, { timeout: 5000 });
  assert.equal(await pCur.$('#dev-main [data-testid="phone-rec-main-row"]'), null, 'current.html 已连硬件不应显示本机录音行');
  assert(await pCur.$eval('[data-testid="wifi-row"]', x => x.hidden === true), 'current.html 录音卡 V2 主弹层默认隐藏 Wi-Fi 行');
  assert(await pCur.$eval('#row-v2-ap', x => !x.hidden) && await pCur.$eval('#row-v2-cfg', x => !x.hidden), '连接录音卡 V2 时应展示热点快传与录音设置单行');
  await pCur.click('[data-testid="card-v2-ap-fast-btn"]');
  assert.equal(await pCur.$eval('[data-testid="card-v2-oled-pending"]', x => x.innerText.trim()), '已同步');
  await pCur.click('[data-testid="card-v2-guard-row"]');
  assert(await pCur.$eval('#dev-v2cfg', x => !x.hidden));
  await pCur.click('[data-testid="card-slice-opt-5"]');
  assert(await pCur.$eval('[data-testid="card-slice-opt-5"]', x => x.classList.contains('on')));
  await pCur.click('[data-testid="card-silence-opt-60"]');
  assert(await pCur.$eval('[data-testid="card-silence-opt-60"]', x => x.classList.contains('on')));
  await pCur.click('[data-testid="v2cfg-back"]');
  assert(await pCur.$eval('#dev-main', x => !x.hidden));
  assert(await pCur.$eval('#v2-cfg-val', x => x.innerText.includes('5 分钟 · 静音 60 分停')));
  await pCur.evaluate(() => { agCfg.cardSliceMin = 3; agCfg.cardSilenceStopMin = 30; agCfg.cardPendingSegs = 3; syncCardV2GuardUI(); });
  await pCur.click('[data-testid="fw-update"]');
  assert(await pCur.$eval('[data-testid="upg-wifi-row"]', x => !x.hidden && x.textContent.includes('已配置')));
  await pCur.click('[data-testid="upg-wifi-row"]');
  assert(await pCur.$eval('#dev-wifi', x => !x.hidden));
  await pCur.click('[data-testid="wifi-back"]');
  assert(await pCur.$eval('#dev-upg', x => !x.hidden));
  await pCur.click('#upg-back');
  assert(await pCur.$eval('#dev-main', x => !x.hidden));
  await pCur.click('[data-testid="rec-toggle"]');
  assert.deepEqual(await pCur.evaluate(() => ({ hw: rec.on, phone: phoneRec.on, standby: phoneRec.standby })), { hw: true, phone: false, standby: true });
  assert(await pCur.$eval('#dyn-island', x => x.classList.contains('show') && x.innerText.includes('蓝牙录音中') && x.innerText.includes('锁屏实况')));
  await pCur.click('[data-testid="hw-unexpected-drop-btn"]');
  await pCur.waitForFunction(() => !conn.retrying && !conn.connected, { timeout: 4000 });
  assert.deepEqual(await pCur.evaluate(() => ({ hw: rec.on, phone: phoneRec.on, failover: phoneRec.failover })), { hw: false, phone: true, failover: true });
  assert(await pCur.$eval('[data-testid="capsule-phone-rec"]', x => getComputedStyle(x).display !== 'none' && x.innerText.trim() === '本机录音'));
  assert(await pCur.$eval('#dyn-island', x => x.classList.contains('show') && x.innerText.includes('本机保底录音中')));
  await pCur.evaluate(() => stopPhoneRec());
  assert(!(await pCur.$eval('#dyn-island', x => x.classList.contains('show'))));
  assert.equal(await pCur.evaluate(() => document.documentElement.scrollWidth <= window.innerWidth), true);
  // 当前版验证：Setting → Apple Watch 硬件联动（默认关闭保持3设备，开启后加入四硬件扫描与能力裁剪）
  await pCur.click('[data-testid="crumb-back"]');
  await pCur.click('[data-testid="set-advanced"]');
  assert.equal(await pCur.$eval('#sv-watch', x => x.innerText.trim()), '未开启');
  await pCur.$eval('[data-testid="set-apple-watch"]', x => x.scrollIntoView({ block: 'center' }));
  assert.equal(await pCur.$('[data-testid="nc-watch-entry"]'), null);
  await pCur.click('[data-testid="set-apple-watch"]');
  assert(await pCur.$('[data-testid="watch-link-toggle-row"]'));
  assert(await pCur.$('[data-testid="watch-link-status-card"]'));
  assert(await pCur.$('[data-testid="watch-complication-guide"]'));
  assert.equal(await pCur.$('[data-testid="watch-remote-card"]'), null);
  assert.equal(await pCur.$('[data-testid="watch-slices-card"]'), null);
  assert.equal(await pCur.$$eval('#p-setsub .nc-badge:not(#advanced-settings *)', x => x.length), 0);
  const watchBtnGeom = await pCur.evaluate(() => {
    const b1 = document.querySelector('[data-testid="watch-connect-btn"]').getBoundingClientRect();
    const b2 = document.querySelector('[data-testid="watch-flush-btn"]').getBoundingClientRect();
    return { topDiff: Math.abs(b1.top - b2.top), widthDiff: Math.abs(b1.width - b2.width), w1: b1.width };
  });
  assert(watchBtnGeom.topDiff <= 1 && watchBtnGeom.widthDiff <= 1 && watchBtnGeom.w1 > 100, 'Watch 两个操作按钮必须左右同行且 50%/50% 等宽: ' + JSON.stringify(watchBtnGeom));
  assert(await pCur.$eval('[data-testid="watch-link-status-card"]', x => !x.innerText.includes('%') && !x.innerText.includes('已充满')));
  // 验证「表端未安装」自检横幅按状态显示与恢复
  await pCur.evaluate(() => { agCfg.watchInstalled = false; renderSetSub('watch'); });
  assert(await pCur.$('[data-testid="watch-install-guide-banner"]'));
  await pCur.evaluate(() => { agCfg.watchInstalled = true; renderSetSub('watch'); });
  assert.equal(await pCur.$('[data-testid="watch-install-guide-banner"]'), null);
  await pCur.click('[data-testid="watch-link-switch"]');
  await pCur.click('[data-testid="crumb-back"]');
  assert.equal(await pCur.$eval('#sv-watch', x => x.innerText.trim()), '已配对');
  await pCur.click('[data-testid="hw-capsule"]');
  await pCur.waitForFunction(() => document.querySelectorAll('#conn-list .conn-item').length === 4, { timeout: 5000 });
  assert(await pCur.$eval('#conn-list', x => x.innerText.includes('Apple Watch')));
  // 当前版验证：BLE 扫描列表 60s 过期禁用、Apple Watch 保持可连、重新扫描恢复
  await pCur.evaluate(() => { conn.scanAt = Date.now() - 61000; markScanExpired(); });
  assert(await pCur.$eval('#conn-sub', x => x.classList.contains('expired') && x.innerText.includes('已过期')));
  assert(await pCur.$eval('[data-testid="dev-item-DYJV2_T4W25T"]', x => x.classList.contains('expired') && x.getAttribute('aria-disabled') === 'true' && x.innerText.includes('已过期')));
  await pCur.click('[data-testid="dev-item-DYJV2_T4W25T"]');
  assert(await pCur.$eval('#dev-connect', x => !x.hidden), '过期 BLE 条目点击后不应触发建连');
  assert(await pCur.$eval('[data-testid="dev-item-APPLE_WATCH_S10"]', x => !x.classList.contains('expired') && x.getAttribute('aria-disabled') !== 'true' && x.innerText.includes('连接')));
  await pCur.click('[data-testid="conn-rescan"]');
  await pCur.waitForFunction(() => {
    const el = document.querySelector('[data-testid="dev-item-DYJV2_T4W25T"]');
    return el && !el.classList.contains('expired') && el.innerText.includes('连接');
  }, { timeout: 5000 });
  assert(await pCur.$eval('#conn-sub', x => !x.classList.contains('expired') && x.innerText.includes('信号强弱')));
  await pCur.click('[data-testid="dev-item-APPLE_WATCH_S10"]');
  await pCur.waitForFunction(() => !document.getElementById('dev-main').hidden, { timeout: 5000 });
  assert.equal(await pCur.$eval('#dev-kind-badge', x => x.innerText.trim()), 'Apple Watch');
  assert(await pCur.$eval('#row-sync', x => !x.hidden));
  assert(await pCur.$eval('#row-wifi', x => x.hidden));
  assert(await pCur.$eval('#row-fw', x => x.hidden));
  assert(await pCur.$eval('#row-v2-ap', x => x.hidden) && await pCur.$eval('#row-v2-cfg', x => x.hidden), '非 V2 硬件应隐藏 V2 热点快传与录音设置');
  assert(await pCur.$eval('#row-batt', x => !x.innerText.includes('%') && !x.innerText.includes('已充满')));
  await pCur.click('[data-testid="rec-toggle"]');
  assert.deepEqual(await pCur.evaluate(() => ({ hw: rec.on, phone: phoneRec.on, standby: phoneRec.standby })), { hw: true, phone: false, standby: true });
  assert(await pCur.$eval('#dyn-island', x => x.classList.contains('show') && x.innerText.includes('Apple Watch 录音中') && x.innerText.includes('锁屏实况')));
  await pCur.click('[data-testid="rec-toggle"]');
  await pCur.click('[data-testid="dev-disconnect"]');
  await pCur.click('[data-testid="disconnect-confirm"]');
  await pCur.waitForFunction(() => !document.getElementById('dev-connect').hidden, { timeout: 5000 });
  await pCur.evaluate(() => closeSheet());
  // 当前版验证：Watch 已启用联动时，BLE 意外断连优先 Watch 接力（Watch/手机互斥）+ 断连横幅 + 自动重连拉取合并
  await pCur.click('[data-testid="hw-capsule"]');
  await pCur.waitForSelector('[data-testid="dev-item-DYJV2_T4W25T"]', { timeout: 5000 });
  await pCur.click('[data-testid="dev-item-DYJV2_T4W25T"]');
  await pCur.waitForFunction(() => !document.getElementById('dev-main').hidden, { timeout: 5000 });
  await pCur.click('[data-testid="rec-toggle"]');
  await pCur.click('[data-testid="hw-unexpected-drop-btn"]');
  await pCur.waitForFunction(() => !conn.retrying && !conn.connected, { timeout: 4000 });
  assert.deepEqual(await pCur.evaluate(() => ({ hw: rec.on, watch: watchFailover.on, phone: phoneRec.on })), { hw: false, watch: true, phone: false });
  assert(await pCur.$eval('[data-testid="capsule-watch-rec"]', x => getComputedStyle(x).display !== 'none' && x.innerText.trim() === '手表录音'));
  assert(await pCur.$eval('#dyn-island', x => x.classList.contains('show') && x.innerText.includes('Apple Watch 接力录音中')));
  await pCur.click('[data-testid="hw-capsule"]');
  assert(await pCur.$eval('[data-testid="ble-disconnect-banner"]', x => !x.hidden && x.innerText.includes('Apple Watch')));
  await pCur.click('[data-testid="hw-auto-reconnect-btn"]');
  await pCur.waitForFunction(() => !document.getElementById('dev-main').hidden, { timeout: 4000 });
  assert.deepEqual(await pCur.evaluate(() => ({ conn: conn.connected, hw: rec.on, watch: watchFailover.on, phone: phoneRec.on })), { conn: true, hw: true, watch: false, phone: false });
  await pCur.click('[data-testid="rec-toggle"]');
  await pCur.click('[data-testid="dev-disconnect"]');
  await pCur.click('[data-testid="disconnect-confirm"]');
  await pCur.waitForFunction(() => !document.getElementById('dev-connect').hidden, { timeout: 5000 });
  await pCur.evaluate(() => closeSheet());
  await pCur.evaluate(() => { agCfg.watchLinkEnabled = false; syncSetSummary(); });
  assert.equal(await pCur.$eval('#sv-watch', x => x.innerText.trim()), '未开启');
  // 当前版验证：Setting → 第三方硬件联动（Omi 录音器 / 飞书录音豆）
  assert.equal(await pCur.$eval('#sv-exthw', x => x.innerText.trim()), '未开启');
  await pCur.$eval('[data-testid="set-ext-hw"]', x => x.scrollIntoView({ block: 'center' }));
  await pCur.click('[data-testid="set-ext-hw"]');
  await pCur.waitForSelector('[data-testid="ext-omi-switch"]', { timeout: 3000 });
  assert.equal(await pCur.$('[data-testid="ext-getseed-switch"]'), null);
  await pCur.click('[data-testid="ext-omi-switch"]');
  await pCur.click('[data-testid="crumb-back"]');
  assert.equal(await pCur.$eval('#sv-exthw', x => x.innerText.trim()), '已开启 1 款');
  await pCur.click('[data-testid="hw-capsule"]');
  await pCur.waitForFunction(() => document.querySelectorAll('#conn-list .conn-item').length === 4, { timeout: 5000 });
  assert.deepEqual(await pCur.$$eval('#conn-list .cn', e => e.map(x => x.innerText.trim())), ['T4W25T', '7F20', 'B7K9Q2', 'L3M8N1']);
  await pCur.click('[data-testid="dev-item-Omi-7F20"]');
  await pCur.waitForFunction(() => !document.getElementById('dev-main').hidden, { timeout: 5000 });
  assert.equal(await pCur.$eval('#dev-kind-badge', x => x.innerText.trim()), 'Omi 录音器');
  assert(await pCur.$eval('#rec-sw', x => !x.hidden));
  assert(await pCur.$eval('[data-testid="rec-physical-only"]', x => x.hidden));
  assert(await pCur.$eval('#row-sync', x => !x.hidden));
  assert(await pCur.$eval('#row-wifi', x => x.hidden));
  assert(await pCur.$eval('#row-fw', x => x.hidden));
  assert(await pCur.$eval('#row-v2-ap', x => x.hidden) && await pCur.$eval('#row-v2-cfg', x => x.hidden), '非 V2 硬件应隐藏 V2 热点快传与录音设置');
  await pCur.click('[data-testid="dev-disconnect"]');
  await pCur.click('[data-testid="disconnect-confirm"]');
  await pCur.waitForFunction(() => !document.getElementById('dev-connect').hidden, { timeout: 5000 });
  await pCur.evaluate(() => { closeSheet(); agCfg.omiLinkEnabled = false; agCfg.feishuLinkEnabled = false; agCfg.iflytekA1LinkEnabled = false; syncSetSummary(); });
  assert.equal(await pCur.$eval('#sv-exthw', x => x.innerText.trim()), '未开启');
  await pCur.$eval('[data-testid="set-ext-hw"]', x => x.scrollIntoView({ block: 'center' }));
  await pCur.click('[data-testid="set-ext-hw"]');
  await pCur.waitForSelector('[data-testid="ext-feishu-switch"]', { timeout: 3000 });
  assert.equal(await pCur.$eval('[data-testid="ext-feishu-beta"]', x => x.innerText.trim()), 'Beta');
  await pCur.click('[data-testid="ext-feishu-switch"]');
  await pCur.click('[data-testid="crumb-back"]');
  assert.equal(await pCur.$eval('#sv-exthw', x => x.innerText.trim()), '已开启 1 款');
  await pCur.click('[data-testid="hw-capsule"]');
  await pCur.waitForFunction(() => document.querySelectorAll('#conn-list .conn-item').length === 4, { timeout: 5000 });
  assert.ok((await pCur.$$eval('#conn-list .cn', e => e.map(x => x.innerText.trim()))).includes('C3A1'));
  await pCur.click('[data-testid="dev-item-D3200-C3A1"]');
  await pCur.waitForFunction(() => !document.getElementById('dev-main').hidden, { timeout: 5000 });
  assert.equal(await pCur.$eval('#dev-kind-badge', x => x.innerText.trim()), '飞书录音豆');
  assert(await pCur.$eval('#rec-sw', x => !x.hidden));
  assert(await pCur.$eval('[data-testid="rec-physical-only"]', x => x.hidden));
  assert(await pCur.$eval('#row-sync', x => !x.hidden));
  assert(await pCur.$eval('#row-wifi', x => x.hidden));
  assert(await pCur.$eval('#row-fw', x => x.hidden));
  assert(await pCur.$eval('#row-v2-ap', x => x.hidden) && await pCur.$eval('#row-v2-cfg', x => x.hidden), '非 V2 硬件应隐藏 V2 热点快传与录音设置');
  await pCur.click('[data-testid="dev-disconnect"]');
  await pCur.click('[data-testid="disconnect-confirm"]');
  await pCur.waitForFunction(() => !document.getElementById('dev-connect').hidden, { timeout: 5000 });
  await pCur.evaluate(() => { closeSheet(); agCfg.feishuLinkEnabled = false; syncSetSummary(); });
  assert.equal(await pCur.$eval('#sv-exthw', x => x.innerText.trim()), '未开启');
  await pCur.$eval('[data-testid="set-ext-hw"]', x => x.scrollIntoView({ block: 'center' }));
  await pCur.click('[data-testid="set-ext-hw"]');
  await pCur.waitForSelector('[data-testid="ext-iflytek-switch"]', { timeout: 3000 });
  assert.equal(await pCur.$('[data-testid="ext-iflytek-beta"]'), null);
  await pCur.click('[data-testid="ext-iflytek-switch"]');
  await pCur.click('[data-testid="crumb-back"]');
  assert.equal(await pCur.$eval('#sv-exthw', x => x.innerText.trim()), '已开启 1 款');
  await pCur.click('[data-testid="hw-capsule"]');
  await pCur.waitForFunction(() => document.querySelectorAll('#conn-list .conn-item').length === 4, { timeout: 5000 });
  assert.ok((await pCur.$$eval('#conn-list .cn', e => e.map(x => x.innerText.trim()))).includes('11E0'));
  await pCur.click('[data-testid="dev-item-IFLYTEK_A1_11E0"]');
  await pCur.waitForFunction(() => !document.getElementById('dev-main').hidden, { timeout: 5000 });
  assert.equal(await pCur.$eval('#dev-kind-badge', x => x.innerText.trim()), '讯飞智能录音笔 A1');
  assert(await pCur.$eval('#rec-sw', x => !x.hidden));
  assert(await pCur.$eval('[data-testid="rec-physical-only"]', x => x.hidden));
  assert(await pCur.$eval('#row-sync', x => !x.hidden));
  assert(await pCur.$eval('#row-wifi', x => x.hidden));
  assert(await pCur.$eval('#row-fw', x => x.hidden));
  assert(await pCur.$eval('#row-v2-ap', x => x.hidden) && await pCur.$eval('#row-v2-cfg', x => x.hidden), '非 V2 硬件应隐藏 V2 热点快传与录音设置');
  await pCur.click('[data-testid="dev-disconnect"]');
  await pCur.click('[data-testid="disconnect-confirm"]');
  await pCur.waitForFunction(() => !document.getElementById('dev-connect').hidden, { timeout: 5000 });
  await pCur.evaluate(() => { closeSheet(); agCfg.iflytekA1LinkEnabled = false; syncSetSummary(); });
  assert.equal(await pCur.$eval('#sv-exthw', x => x.innerText.trim()), '未开启');
  await pCur.$eval('[data-testid="set-ext-hw"]', x => x.scrollIntoView({ block: 'center' }));
  await pCur.click('[data-testid="set-ext-hw"]');
  await pCur.waitForSelector('[data-testid="ext-ae20-switch"]', { timeout: 3000 });
  assert.equal(await pCur.$('[data-testid="ext-ae20-beta"]'), null);
  await pCur.$eval('[data-testid="ext-ae20-switch"]', x => x.scrollIntoView({ block: 'center' }));
  await pCur.click('[data-testid="ext-ae20-switch"]');
  await pCur.click('[data-testid="crumb-back"]');
  assert.equal(await pCur.$eval('#sv-exthw', x => x.innerText.trim()), '已开启 1 款');
  await pCur.click('[data-testid="hw-capsule"]');
  await pCur.waitForFunction(() => document.querySelectorAll('#conn-list .conn-item').length === 4, { timeout: 5000 });
  assert.ok((await pCur.$$eval('#conn-list .cn', e => e.map(x => x.innerText.trim()))).includes('8821'));
  await pCur.click('[data-testid="dev-item-CB08-8821"]');
  await pCur.waitForFunction(() => !document.getElementById('dev-main').hidden, { timeout: 5000 });
  assert.equal(await pCur.$eval('#dev-kind-badge', x => x.innerText.trim()), '公模录音卡');
  assert(await pCur.$eval('#rec-sw', x => !x.hidden));
  assert(await pCur.$eval('[data-testid="rec-physical-only"]', x => x.hidden));
  assert(await pCur.$eval('#row-sync', x => !x.hidden));
  assert(await pCur.$eval('#row-wifi', x => x.hidden));
  assert(await pCur.$eval('#row-fw', x => x.hidden));
  assert(await pCur.$eval('#row-v2-ap', x => x.hidden) && await pCur.$eval('#row-v2-cfg', x => x.hidden), '非 V2 硬件应隐藏 V2 热点快传与录音设置');
  await pCur.click('[data-testid="dev-disconnect"]');
  await pCur.click('[data-testid="disconnect-confirm"]');
  await pCur.waitForFunction(() => !document.getElementById('dev-connect').hidden, { timeout: 5000 });
  await pCur.evaluate(() => { closeSheet(); agCfg.ae20LinkEnabled = false; syncSetSummary(); });
  assert.equal(await pCur.$eval('#sv-exthw', x => x.innerText.trim()), '未开启');
  await pCur.$eval('[data-testid="set-ext-hw"]', x => x.scrollIntoView({ block: 'center' }));
  await pCur.click('[data-testid="set-ext-hw"]');
  await pCur.waitForSelector('[data-testid="ext-pocket-switch"]', { timeout: 3000 });
  assert.equal(await pCur.$eval('[data-testid="ext-pocket-beta"]', x => x.innerText.trim()), 'Beta');
  await pCur.$eval('[data-testid="ext-pocket-switch"]', x => x.scrollIntoView({ block: 'center' }));
  await pCur.click('[data-testid="ext-pocket-switch"]');
  await pCur.click('[data-testid="crumb-back"]');
  assert.equal(await pCur.$eval('#sv-exthw', x => x.innerText.trim()), '已开启 1 款');
  await pCur.click('[data-testid="hw-capsule"]');
  await pCur.waitForFunction(() => document.querySelectorAll('#conn-list .conn-item').length === 4, { timeout: 5000 });
  assert.ok((await pCur.$$eval('#conn-list .cn', e => e.map(x => x.innerText.trim()))).includes('4F9A'));
  await pCur.click('[data-testid="dev-item-PKT01_GREY_4F9A"]');
  await pCur.waitForFunction(() => !document.getElementById('dev-main').hidden, { timeout: 5000 });
  assert.equal(await pCur.$eval('#dev-kind-badge', x => x.innerText.trim()), 'Pocket AI 录音卡');
  assert(await pCur.$eval('#rec-sw', x => x.hidden), 'Pocket AI 仅机身按键控录，应隐藏远程开关');
  assert(await pCur.$eval('[data-testid="rec-physical-only"]', x => !x.hidden), 'Pocket AI 应展示机身按键控录提示');
  assert(await pCur.$eval('#row-sync', x => !x.hidden));
  assert(await pCur.$eval('#row-wifi', x => x.hidden));
  assert(await pCur.$eval('#row-fw', x => x.hidden));
  assert(await pCur.$eval('#row-v2-ap', x => x.hidden) && await pCur.$eval('#row-v2-cfg', x => x.hidden), '非 V2 硬件应隐藏 V2 热点快传与录音设置');
  await pCur.click('[data-testid="dev-disconnect"]');
  await pCur.click('[data-testid="disconnect-confirm"]');
  await pCur.waitForFunction(() => !document.getElementById('dev-connect').hidden, { timeout: 5000 });
  await pCur.evaluate(() => { closeSheet(); agCfg.pocketLinkEnabled = false; syncSetSummary(); });
  assert.equal(await pCur.$eval('#sv-exthw', x => x.innerText.trim()), '未开启');
  await pCur.$eval('[data-testid="set-ext-hw"]', x => x.scrollIntoView({ block: 'center' }));
  await pCur.click('[data-testid="set-ext-hw"]');
  await pCur.waitForSelector('[data-testid="ext-limitless-switch"]', { timeout: 3000 });
  assert.equal(await pCur.$eval('[data-testid="ext-limitless-beta"]', x => x.innerText.trim()), 'Beta');
  await pCur.$eval('[data-testid="ext-limitless-switch"]', x => x.scrollIntoView({ block: 'center' }));
  await pCur.click('[data-testid="ext-limitless-switch"]');
  await pCur.click('[data-testid="crumb-back"]');
  assert.equal(await pCur.$eval('#sv-exthw', x => x.innerText.trim()), '已开启 1 款');
  await pCur.click('[data-testid="hw-capsule"]');
  await pCur.waitForFunction(() => document.querySelectorAll('#conn-list .conn-item').length === 4, { timeout: 5000 });
  assert.ok((await pCur.$$eval('#conn-list .cn', e => e.map(x => x.innerText.trim()))).includes('9C02'));
  await pCur.click('[data-testid="dev-item-Pendant-9C02"]');
  await pCur.waitForFunction(() => !document.getElementById('dev-main').hidden, { timeout: 5000 });
  assert.equal(await pCur.$eval('#dev-kind-badge', x => x.innerText.trim()), 'Limitless Pendant');
  assert(await pCur.$eval('#rec-sw', x => !x.hidden));
  assert(await pCur.$eval('[data-testid="rec-physical-only"]', x => x.hidden));
  assert(await pCur.$eval('#row-sync', x => !x.hidden));
  assert(await pCur.$eval('#row-wifi', x => x.hidden));
  assert(await pCur.$eval('#row-fw', x => x.hidden));
  assert(await pCur.$eval('#row-v2-ap', x => x.hidden) && await pCur.$eval('#row-v2-cfg', x => x.hidden), '非 V2 硬件应隐藏 V2 热点快传与录音设置');
  await pCur.click('[data-testid="dev-disconnect"]');
  await pCur.click('[data-testid="disconnect-confirm"]');
  await pCur.waitForFunction(() => !document.getElementById('dev-connect').hidden, { timeout: 5000 });
  await pCur.evaluate(() => { closeSheet(); agCfg.ae20LinkEnabled = false; agCfg.pocketLinkEnabled = false; agCfg.limitlessLinkEnabled = false; syncSetSummary(); });
  assert.equal(await pCur.$eval('#sv-exthw', x => x.innerText.trim()), '未开启');
  // 当前版：定位与健康采集读设计列表，开关可关，且没有目标版的信号联动预览
  assert.equal(await pCur.$eval('#sv-health', x => x.innerText.trim()), '已开启 · 6 条');
  await pCur.$eval('[data-testid="set-health-location"]', x => x.scrollIntoView({ block: 'center' }));
  await pCur.click('[data-testid="set-health-location"]');
  assert(await pCur.$('[data-testid="health-sync-switch"]'));
  assert.equal(await pCur.$$eval('[data-testid^="health-item-"]', x => x.length), 6);
  assert.equal(await pCur.$$eval('#p-setsub .nc-badge:not(#advanced-settings *)', x => x.length), 0);
  assert.equal(await pCur.$('[data-testid="health-to-territory"]'), null);
  assert.equal(await pCur.$('[data-testid="health-to-bio-detail"]'), null);
  await pCur.click('[data-testid="health-sync-switch"]');
  assert.equal(await pCur.$eval('#sv-health', x => x.innerText.trim()), '已关闭');
  assert.equal(await pCur.$$eval('[data-testid^="health-item-"]', x => x.length), 6, '关闭开关不清空已展示的设计列表');
  await pCur.evaluate(() => { agCfg.healthSignalEnabled = true; syncSetSummary(); });
  await pCur.click('[data-testid="crumb-back"]');
  // 当前版：Setting → 第三方数据接入 → 第三方 API 接入（扁平列出 Get 笔记与 11 款笔记/阅读/录音 API）
  assert.equal(await pCur.$eval('#sv-extapi', x => x.innerText.trim()), '未配置');
  assert.equal(await pCur.$('#sv-extdata'), null);
  assert.equal(await pCur.$('#sv-extnotes'), null);
  assert.equal(await pCur.$('#sv-extrecorders'), null);
  await pCur.$eval('[data-testid="set-ext-api"]', x => x.scrollIntoView({ block: 'center' }));
  await pCur.click('[data-testid="set-ext-api"]');
  await pCur.waitForSelector('[data-testid="ext-api-row-getnote"]', { timeout: 3000 });
  for (const id of ['getnote', 'notion', 'yuque', 'obsidian', 'flomo', 'weread', 'evernote', 'readwise', 'plaud', 'limitless', 'omi_cloud', 'fireflies']) {
    assert(await pCur.$(`[data-testid="ext-api-row-${id}"]`), '缺少扁平 API 行 ' + id);
  }
  await pCur.click('[data-testid="ext-api-row-getnote"]');
  await pCur.waitForSelector('[data-testid="getnote-import-other-switch"]', { timeout: 3000 });
  assert.equal(await pCur.$eval('#crumb-dest', x => x.innerText.trim()), '第三方 API 接入');
  assert.equal(await pCur.$eval('[data-testid="getnote-import-other-switch"]', x => x.getAttribute('aria-checked')), 'false');
  await pCur.type('[data-testid="getnote-client-id-input"]', 'cli_demo_123');
  await pCur.type('[data-testid="getnote-api-key-input"]', 'gk_live_demo_456');
  await pCur.click('[data-testid="getnote-test-btn"]');
  assert(await pCur.$eval('[data-testid="getnote-status-card"]', x => x.innerText.includes('已连接')));
  await pCur.click('[data-testid="getnote-sync-btn"]');
  assert(await pCur.$eval('[data-testid="getnote-status-card"]', x => x.innerText.includes('已导入 2 条')));
  await pCur.click('[data-testid="getnote-import-other-switch"]');
  assert.equal(await pCur.$eval('[data-testid="getnote-import-other-switch"]', x => x.getAttribute('aria-checked')), 'true');
  await pCur.click('[data-testid="getnote-sync-btn"]');
  assert(await pCur.$eval('[data-testid="getnote-status-card"]', x => x.innerText.includes('已导入 3 条')));
  await pCur.waitForSelector('[data-testid="getnote-auto-import-switch"]', { timeout: 3000 });
  assert.equal(await pCur.$eval('[data-testid="getnote-auto-import-switch"]', x => x.getAttribute('aria-checked')), 'false');
  await pCur.click('[data-testid="getnote-auto-import-switch"]');
  assert.equal(await pCur.$eval('[data-testid="getnote-auto-import-switch"]', x => x.getAttribute('aria-checked')), 'true');
  await pCur.click('[data-testid="crumb-back"]');
  await pCur.waitForSelector('[data-testid="ext-api-row-getnote"]', { timeout: 3000 });
  assert.equal(await pCur.$eval('#ext-api-val-getnote', x => x.innerText.trim()), '自动 · 3 条');
  await pCur.click('[data-testid="ext-api-row-notion"]');
  await pCur.waitForSelector('[data-testid="ext-conn-notion"]', { timeout: 3000 });
  await pCur.type('[data-testid="ext-field-notion"]', 'ntn_proto_secret');
  await pCur.click('[data-testid="ext-test-notion"]');
  assert(await pCur.$eval('[data-testid="ext-status-notion"]', x => x.innerText.includes('已连接')));
  await pCur.click('[data-testid="ext-auto-notion"]');
  assert.equal(await pCur.$eval('[data-testid="ext-auto-notion"]', x => x.getAttribute('aria-checked')), 'true');
  assert(await pCur.$eval('[data-testid="ext-status-notion"]', x => x.innerText.includes('已导入 1 条')));
  await pCur.click('[data-testid="crumb-back"]');
  await pCur.$eval('[data-testid="ext-api-row-plaud"]', x => x.scrollIntoView({ block: 'center' }));
  await pCur.click('[data-testid="ext-api-row-plaud"]');
  await pCur.waitForSelector('[data-testid="ext-conn-plaud"]', { timeout: 3000 });
  await pCur.type('[data-testid="ext-field-plaud"]', 'plaud_proto_token');
  await pCur.click('[data-testid="ext-auto-plaud"]');
  assert.equal(await pCur.$eval('[data-testid="ext-auto-plaud"]', x => x.getAttribute('aria-checked')), 'true');
  assert(await pCur.$eval('[data-testid="ext-status-plaud"]', x => x.innerText.includes('已导入 1 条')));
  await pCur.click('[data-testid="crumb-back"]');
  await pCur.waitForSelector('[data-testid="ext-api-row-plaud"]', { timeout: 3000 });
  await pCur.click('[data-testid="crumb-back"]');
  assert.equal(await pCur.$eval('#sv-extapi', x => x.innerText.trim()), '自动 3 项 · 已导入 5 条');
  await pCur.evaluate(() => { clearGetNoteProto(); clearAllExtHubProto(); });
  // 当前版宽屏全页面滚动到底部留白验证（Timeline / Setting / 总结详情 / 记录详情）
  await pCur.setViewport({ width: 900, height: 680, deviceScaleFactor: 2 });
  await pCur.click('[data-testid="nav-timeline"]');
  await pCur.click('[data-testid="card-sum-demo"]');
  const curWideGaps = await pCur.evaluate(() => {
    const sc = document.getElementById('sidecol');
    sc.scrollTop = sc.scrollHeight;
    const sumLast = [...document.querySelectorAll('#p-sumres .srclist .srcitem')].pop();
    const sumGap = sc.getBoundingClientRect().bottom - sumLast.getBoundingClientRect().bottom;
    const rc = document.getElementById('rootcol');
    rc.scrollTop = rc.scrollHeight;
    const tlLast = [...document.querySelectorAll('#p-timeline #feed .card')].pop();
    const tlGap = rc.getBoundingClientRect().bottom - tlLast.getBoundingClientRect().bottom;
    return { sumGap, tlGap };
  });
  assert(curWideGaps.sumGap >= 44 && curWideGaps.tlGap >= 44, 'current.html 宽屏底部留白不足: ' + JSON.stringify(curWideGaps));
  await pCur.click('[data-testid="nav-setting"]');
  const curSetGap = await pCur.evaluate(() => {
    const rc = document.getElementById('rootcol');
    rc.scrollTop = rc.scrollHeight;
    const kids = [...document.querySelectorAll('#p-setting > *')].filter(el => el.offsetParent !== null);
    const last = kids[kids.length - 1];
    return rc.getBoundingClientRect().bottom - last.getBoundingClientRect().bottom;
  });
  assert(curSetGap >= 44, 'current.html Setting 宽屏底部留白不足: ' + curSetGap);
  // 当前版：全库声纹 × 语义 1-Tap 轻确认横幅 & 单段防污染解绑
  await pCur.setViewport({ width: 390, height: 844, deviceScaleFactor: 2 });
  await pCur.click('[data-testid="nav-timeline"]');
  const e1Open = await pCur.$eval('[data-testid="card-e1"]', x => x.classList.contains('open'));
  if (!e1Open) await pCur.click('[data-testid="card-e1"]');
  await pCur.$eval('[data-testid="detail-e1"]', x => x.scrollIntoView({ block: 'center' }));
  await pCur.click('[data-testid="detail-e1"]');
  await pCur.waitForSelector('#p-detail.show #dt-dlg [data-testid="spk-suggest-bar"]', { timeout: 3000 });
  assert(await pCur.$eval('#p-detail #dt-dlg [data-testid="spk-suggest-bar"]', x => x.innerText.includes('老陈') && x.innerText.includes('小周')));
  assert(await pCur.$eval('[data-testid="turn-who-e1-1"]', x => x.innerText.includes('疑似老陈?')));
  await pCur.click('#p-detail [data-testid="spk-suggest-confirm-e1-1"]');
  assert(await pCur.$eval('[data-testid="turn-who-e1-1"]', x => x.innerText.trim() === '老陈'));
  await pCur.click('[data-testid="turn-who-e1-1"]');
  await pCur.waitForSelector('[data-testid="qspk-detach-btn"]:not([hidden])', { timeout: 2000 });
  await pCur.click('[data-testid="qspk-detach-btn"]');
  assert(await pCur.$eval('[data-testid="turn-who-e1-1"]', x => x.innerText.includes('说话人 1')));
  await pCur.click('[data-testid="crumb-back"]');
  await pCur.click('[data-testid="nav-setting"]');
  await pCur.click('[data-testid="set-advanced"]');
  await pCur.$eval('[data-testid="set-voiceprint"]', x => x.scrollIntoView({ block: 'center' }));
  await pCur.click('[data-testid="set-voiceprint"]');
  assert(await pCur.$eval('[data-testid="vp-library-section"]', x => x.innerText.includes('老陈')), '解绑单段后声纹库仍保留人物档案');
  await pCur.click('[data-testid="crumb-back"]');
  await pCur.click('[data-testid="crumb-back"]');
  // 当前版：会员与订阅、月度 3,600 分钟本地转写额度与满额柔和队列提示条
  await pCur.$eval('[data-testid="set-membership"]', x => x.scrollIntoView({ block: 'center' }));
  await pCur.click('[data-testid="set-membership"]');
  await pCur.waitForSelector('[data-testid="mem-quota-card"]', { timeout: 3000 });
  assert(await pCur.$('[data-testid="plan-card-local"]'));
  assert(await pCur.$('[data-testid="plan-card-basic"]'));
  assert(await pCur.$('[data-testid="plan-card-pro"]'));
  assert(await pCur.$('[data-testid="credits-pack-section"]'));
  assert(await pCur.$('[data-testid="paywall-restore-btn"]'));
  assert(await pCur.$eval('[data-testid="plan-card-pro"]', x => x.innerText.includes('¥848') && !/Gemini|DeepSeek|Flash|BYOK|StoreKit/i.test(x.innerText)));
  assert(await pCur.$eval('[data-testid="credits-pack-section"]', x => x.innerText.includes('¥38')));
  assert(await pCur.$eval('#sv-membership', x => !/Gemini|DeepSeek|Flash|BYOK|StoreKit/i.test(x.innerText)));
  await pCur.click('[data-testid="cycle-monthly"]');
  assert(await pCur.$eval('[data-testid="plan-card-local"]', x => x.innerText.includes('¥6')));
  await pCur.click('[data-testid="cycle-lifetime"]');
  assert(await pCur.$eval('[data-testid="plan-card-local"]', x => x.innerText.includes('¥198')));
  assert(!(await pCur.$('[data-testid="plan-card-basic"]')), 'lifetime tab must hide cloud basic');
  assert(!(await pCur.$('[data-testid="plan-card-pro"]')), 'lifetime tab must hide cloud pro');
  assert(!(await pCur.$('[data-testid="credits-pack-section"]')), 'lifetime tab must hide credit packs');
  await pCur.click('[data-testid="lifetime-switch-cloud-hint"]');
  assert(await pCur.$('[data-testid="plan-card-basic"]'));
  await pCur.click('[data-testid="mem-sim-full"]');
  assert(await pCur.$('[data-testid="mem-full-queue-note"]'));
  await pCur.click('[data-testid="crumb-back"]');
  await pCur.click('[data-testid="nav-timeline"]');
  assert(await pCur.$('[data-testid="quota-soft-banner"]'));
  await pCur.click('[data-testid="quota-banner-upgrade"]');
  await pCur.waitForSelector('[data-testid="mem-quota-card"]', { timeout: 3000 });
  await pCur.click('[data-testid="mem-sim-normal"]');
  await pCur.click('[data-testid="crumb-back"]');
  // 当前版：硬件照片视频默认存相册开关 + iCloud 同步（默认关，可选音频/音频+文本/仅文本）
  await pCur.click('[data-testid="set-advanced"]');
  assert.equal(await pCur.$eval('[data-testid="sw-hw-album-save"]', x => x.getAttribute('aria-checked')), 'true');
  assert.equal(await pCur.$eval('[data-testid="sv-icloud-sync"]', x => x.innerText.trim()), '已关闭');
  await pCur.$eval('[data-testid="set-hw-album-save"]', x => x.scrollIntoView({ block: 'center' }));
  await pCur.click('[data-testid="set-hw-album-save"]');
  assert.equal(await pCur.$eval('[data-testid="sw-hw-album-save"]', x => x.getAttribute('aria-checked')), 'false');
  await pCur.click('[data-testid="set-hw-album-save"]');
  assert.equal(await pCur.$eval('[data-testid="sw-hw-album-save"]', x => x.getAttribute('aria-checked')), 'true');
  await pCur.$eval('[data-testid="set-icloud-sync"]', x => x.scrollIntoView({ block: 'center' }));
  await pCur.click('[data-testid="set-icloud-sync"]');
  await pCur.waitForSelector('[data-testid="icloud-sync-toggle"]', { timeout: 3000 });
  assert.equal(await pCur.$eval('[data-testid="sw-icloud-sync"]', x => x.getAttribute('aria-checked')), 'false');
  await pCur.click('[data-testid="icloud-sync-toggle"]');
  assert.equal(await pCur.$eval('[data-testid="sw-icloud-sync"]', x => x.getAttribute('aria-checked')), 'true');
  await pCur.click('[data-testid="icloud-scope-audio"]');
  assert(await pCur.$eval('[data-testid="icloud-status-text"]', x => x.innerText.includes('仅音频')));
  await pCur.click('[data-testid="icloud-scope-text"]');
  assert(await pCur.$eval('[data-testid="icloud-status-text"]', x => x.innerText.includes('仅转录文本')));
  await pCur.click('[data-testid="icloud-scope-audio-text"]');
  await pCur.click('[data-testid="icloud-sync-now-btn"]');
  await pCur.click('[data-testid="crumb-back"]');
  assert.equal(await pCur.$eval('[data-testid="sv-icloud-sync"]', x => x.innerText.trim()), '已开启 · 音频 + 转录文本');
  // 当前版（NC）：02｜专业 Agent App（解耦安装包：配置 + 云端接口 + 沙箱离线 H5 本地界面 + 数据渠道 + 官方审核商店）
  assert.equal(await pCur.$('[data-testid="ai-mode-apps"]'), null, 'current.html OS1 不应出现专业应用第 3 形态');
  await pCur.click('[data-testid="nc-btn"]');
  assert(await pCur.$eval('#nc-pop', x => !x.hidden));
  await pCur.click('[data-testid="nc-item-pro-apps"]');
  assert(await pCur.$eval('#p-timeline', x => x.classList.contains('show')));
  assert(await pCur.$eval('[data-testid="tl-tab-app-crm_minutes"]', x => x.classList.contains('on')));
  assert(await pCur.$eval('#tl-proapp-pane', x => !x.hidden));
  assert(await pCur.$('[data-testid="proapp-locked-box"]'));
  await pCur.click('[data-testid="proapp-enable-btn"]');
  assert(await pCur.$eval('[data-testid="proapp-auth-dialog"]', x => !x.hidden && x.classList.contains('show')));
  await pCur.click('[data-testid="proapp-auth-confirm"]');
  // 验证包内本地界面运行于 sandbox="allow-scripts" 隔离 iframe，宿主不硬编码内容
  await pCur.waitForSelector('[data-testid="proapp-sandbox-frame"][data-loaded="1"]', { timeout: 5000 });
  assert.equal(await pCur.$eval('[data-testid="proapp-sandbox-frame"]', x => x.getAttribute('sandbox')), 'allow-scripts');
  let appFrame = await (await pCur.$('[data-testid="proapp-sandbox-frame"]')).contentFrame();
  await appFrame.waitForSelector('[data-testid="crm-h5-home"]', { timeout: 5000 });
  await appFrame.click('[data-testid="proapp-qchip-0"]');
  assert(await appFrame.$eval('[data-testid="proapp-ask-reply"]', x => x.innerText.includes('客户回访要点')));
  await appFrame.click('[data-testid="proapp-outcome-out-e2"]');
  assert(await appFrame.$eval('[data-testid="proapp-outcome-detail"]', x => x.innerText.includes('客户回访要点') && (x.innerText.includes('张总') || x.innerText.includes('未提及（已留空）'))));
  assert.equal(await pCur.evaluate(() => document.documentElement.scrollWidth <= window.innerWidth), true, 'current.html 沙箱应用页 390px 不能横向溢出');
  await appFrame.click('[data-testid="proapp-action-chk-a1"]');
  assert.equal(await appFrame.$eval('[data-testid="proapp-action-chk-a1"]', x => x.checked), true);
  await appFrame.click('[data-testid="proapp-copy-btn"]');
  assert(await appFrame.$eval('[data-testid="proapp-copy-btn"]', x => x.innerText.includes('已复制')));
  // 通过白名单 JS Bridge rc:openRecording 跳回宿主记录详情
  await appFrame.$eval('[data-testid="proapp-ev-jump-e2"]', x => x.scrollIntoView({ block: 'center' }));
  await appFrame.click('[data-testid="proapp-ev-jump-e2"]');
  await pCur.waitForSelector('#p-detail.show', { timeout: 3000 });
  assert(await pCur.$eval('[data-testid="detail-proapp-link"]', x => x.innerText.includes('客户沟通与会议纪要')));
  // 返回应用 → 点「+ 应用」从官方已审核目录查看包详情并安装第二个完全不同界面的应用（面试评估）
  await pCur.click('[data-testid="detail-proapp-link"]');
  await pCur.click('[data-testid="tl-app-add"]');
  assert(await pCur.$eval('[data-testid="proapp-store-sheet"]', x => !x.hidden && x.classList.contains('show')));
  assert(await pCur.$('[data-testid="store-pkg-sales_assistant"]'));
  assert(await pCur.$('[data-testid="store-pkg-interview_eval"]'));
  assert(await pCur.$('[data-testid="store-pkg-daily_energy"]'));
  await pCur.click('[data-testid="store-inspect-interview_eval"]');
  assert(await pCur.$eval('[data-testid="proapp-pkg-inspect"]', x => x.innerText.includes('manifest.json') && x.innerText.includes('https://apps.reai.chat') && x.innerText.includes('ui/index.html')));
  await pCur.click('[data-testid="proapp-store-install-btn"]');
  assert(!(await pCur.$eval('[data-testid="proapp-store-sheet"]', x => x.classList.contains('show'))));
  assert(await pCur.$eval('[data-testid="tl-tab-app-interview_eval"]', x => x.classList.contains('on')));
  await pCur.waitForSelector('[data-testid="proapp-sandbox-frame"][data-app-id="interview_eval"][data-loaded="1"]', { timeout: 5000 });
  const intFrame = await (await pCur.$('[data-testid="proapp-sandbox-frame"]')).contentFrame();
  await intFrame.waitForSelector('[data-testid="interview-scorecard"]', { timeout: 5000 });
  assert(await intFrame.$eval('[data-testid="interview-h5-home"]', x => x.innerText.includes('面试候选人评估看板')));
  const intFrameBox = await (await pCur.$('[data-testid="proapp-sandbox-frame"]')).boundingBox();
  assert(intFrameBox && intFrameBox.width >= 388, `期望沙箱区域满屏等宽 >=388，实际 ${intFrameBox && intFrameBox.width}`);
  // 安装并打开「销售助手」，验证等宽全屏铺开 + 点击「规则」唤起宿主根级原生 Drawer
  await pCur.click('[data-testid="tl-app-add"]');
  await pCur.click('[data-testid="store-inspect-sales_assistant"]');
  await pCur.click('[data-testid="proapp-store-install-btn"]');
  await pCur.waitForSelector('[data-testid="proapp-sandbox-frame"][data-app-id="sales_assistant"][data-loaded="1"]', { timeout: 5000 });
  const salesFrameBox = await (await pCur.$('[data-testid="proapp-sandbox-frame"]')).boundingBox();
  assert(salesFrameBox && salesFrameBox.width >= 388, `销售助手 iframe 应满屏等宽 >=388，实际 ${salesFrameBox && salesFrameBox.width}`);
  const salesFrame = await (await pCur.$('[data-testid="proapp-sandbox-frame"]')).contentFrame();
  await salesFrame.click('[data-testid="sales-prompt-btn"]');
  await pCur.waitForSelector('[data-testid="proapp-drawer-sheet"].show', { timeout: 3000 });
  const drSheetBox = await pCur.$eval('[data-testid="proapp-drawer-sheet"] .sheet', x => { const r = x.getBoundingClientRect(); return { width: r.width, height: r.height }; });
  assert(drSheetBox.width >= 388, `宿主 Drawer 应满屏等宽 >=388，实际 ${drSheetBox.width}`);
  assert(await pCur.$eval('[data-testid="proapp-drawer-sheet"]', x => x.innerText.includes('待办提取规则') && x.innerText.includes('提取提示词') && x.innerText.includes('录音同步后自动提取') && x.innerText.includes('重点抓取动作')));
  await pCur.click('[data-testid="proapp-drawer-field-autoExtract"]');
  await pCur.click('[data-testid="proapp-drawer-submit"]');
  assert(await pCur.$eval('[data-testid="proapp-drawer-sheet"]', x => x.hidden && !x.classList.contains('show')));
  assert.equal(await pCur.evaluate(() => document.documentElement.scrollWidth <= window.innerWidth), true, '销售助手全宽模式在 390px 下不能横向溢出');
  // 验证 Setting → 专业应用管理二级页与顶部状态同步
  await pCur.click('[data-testid="nav-setting"]');
  await pCur.click('[data-testid="set-advanced"]');
  assert(await pCur.$eval('#sv-proapps', x => x.innerText.includes('已启用 3 个包')));
  await pCur.$eval('[data-testid="set-pro-apps"]', x => x.scrollIntoView({ block: 'center' }));
  await pCur.click('[data-testid="set-pro-apps"]');
  assert(await pCur.$eval('#p-setsub', x => x.classList.contains('show')));
  assert(await pCur.$('[data-testid="set-proapp-card-crm_minutes"]'));
  assert(await pCur.$('[data-testid="set-proapp-card-interview_eval"]'));
  assert(await pCur.$('[data-testid="set-proapp-card-sales_assistant"]'));
  assert(await pCur.$eval('[data-testid="set-proapp-card-crm_minutes"]', x => x.innerText.includes('渠道运行中') && x.innerText.includes('https://apps.reai.chat')));
  assert(!(await pCur.evaluate(() => document.body.innerText.includes('模拟') || document.body.innerText.includes('演示'))));
  await pCur.close();
  // 两版原型的全天整理使用新的标签页，避免其他验收步骤的登录、模型及勾选状态干扰。
  for (const file of ['current.html', 'index.html']) {
    const dayContext = await b.createBrowserContext();
    const dayPage = await dayContext.newPage();
    dayPage.on('pageerror', e => errors.push(file + ': ' + e.message));
    dayPage.on('request', r => { if (!/^(file|data|about|blob):/.test(r.url())) net.push(r.url()); });
    await dayPage.setViewport({width:390,height:844,deviceScaleFactor:2});
    await dayPage.goto(pathToFileURL(path.join(__dirname, file)).href);
    await dayPage.evaluate(verifyTimelineLessonInPage, file === 'current.html');
    const day = await dayPage.evaluate(verifyGeminiDayInPage, file === 'current.html');
    await dayPage.reload();
    assert.equal(await dayPage.evaluate(() => curSum && curSum.id), day.id, file + ' 刷新后保留全天整理');
    assert(await dayPage.$('[data-testid="day-overview"]'));
    await dayContext.close();
    console.log(file + ' Gemini 全天整理通过 ' + day.checks + ' 项检查，刷新后保留结果');
  }


  assert.equal(errors.length, 0, errors.join(','));
  assert.equal(net.length, 0, net.join(','));
  console.log(JSON.stringify({ pass: true, viewport: '390x844 @2x + 900x1100', navigation: 2, errors, networkRequests: net, checks: ['first-timeline-lesson', 'gemini-day-both-versions', 'simple-settings', 'original-only', 'demand-recording', 'fixed-chrome', 'crumb-root-hidden', 'feed-time-desc', 'photo-thumbs', 'photo-detail', 'bedtime-diary', 'diary-likes-annotations', 'dream-card', 'dream-sheet', 'dream-comic-skill', 'unc-triage-sheet', 'voiceprint-context-tag', 'voiceprint-merge-detach', 'voiceprint-suggest-confirm-and-detach', 'memory-graph-triad', 'memory-provenance-metabolism', 'hw-button-island-push', 'tbc-markers', 'parity-drawer', 'two-line-card', 'expand-collapse', 'detail-entry', 'subpage-hides-nav', 'detail-tabs-raw', 'raw-audio-player', 'raw-seek', 'select-mode', 'tabs-lock-on-summary', 'action-card', 'range-today', 'range-week', 'range-month', 'tap-toggle', 'sumbar-rows', 'gen-status-view', 'generate-progress', 'sum-tabs', 'default-all-view', 'sum-contextual-photos', 'map-photo-hierarchy', 'todo-progressive-meta', 'point-expand', 'point-trace', 'src-photo-infocards', 'refs-tab', 'detail-backlink', 'history-flatten', 'src-tab-loop', 'export-sheet', 'filter', 'cancel-summary', 'setting-toggle', 'setting-v2-subpages', 'connect-default', 'capsule-nodata', 'scan-dyj-sorted', 'multi-hw-scan', 'rec-default-off', 'rec-switch', 'device-sheet', 'sheet-single-rows', 'battery-capsule', 'battery-row', 'clock-stable', 'row-inline-actions', 'rec-clock-tick', 'rel-sync', 'wifi-count', 'no-sim-labels', 'sync-now', 'sync-cooldown', 'live-card', 'auto-sync', 'live-hide-summary', 'dfu-rec-guard', 'two-stage-fw', 'fw-lock', 'wifi-setup', 'toc-float', 'tabs-sticky', 'pt-default-open', 'wide-two-pane', 'wide-list-stays', 'wide-crumb-off', 'pane-back', 'wide-flatten', 'fresh-from-list', 'session-restore', 'apple-watch-hardware-link', 'ble-scan-expiry', 'territory-checkin-map', 'sleep-hr-hrv-emotion', 'sunrise-ai-her-chat', 'membership-paywall', 'pro-agent-apps', 'no-overflow'] }, null, 2));
  await b.close();
})().catch(e => { console.error(e); process.exit(1) });
