// node --test scripts/tests/docs.test.js
'use strict';

const { test } = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const vm = require('node:vm');
const { spawnSync } = require('node:child_process');
const { ROOT, WIKI } = require('../docs-files');

function wikiFixture(t) {
  const root = fs.mkdtempSync(path.join(os.tmpdir(), 'fourier-wiki-'));
  t.after(() => fs.rmSync(root, { recursive: true, force: true }));
  const wiki = path.join(root, 'docs', 'agent_handoff');
  const scripts = path.join(root, 'scripts');
  fs.mkdirSync(scripts);
  for (const file of ['convert-docs.js', 'docs-files.js', 'docs-index.js', 'docs-check.js']) {
    fs.copyFileSync(path.join(ROOT, 'scripts', file), path.join(scripts, file));
  }
  fs.cpSync(path.join(WIKI, 'assets'), path.join(wiki, 'assets'), { recursive: true });
  fs.writeFileSync(path.join(wiki, 'assets/data/nav.js'), "window.WIKI_NAV = [{items:[{path:'index.html',home:true}]}];");
  function run(script, args = [], expected = 0) {
    const result = spawnSync(process.execPath, [path.join(scripts, script), ...args], { encoding: 'utf8' });
    assert.equal(result.status, expected, result.stderr);
    return result.stdout + result.stderr;
  }
  return { root, wiki, run };
}

test('迁移区分根 README、归档 README 与 Wiki 外部链接，检查器能识别错误的首页目标', t => {
  const { root, wiki, run } = wikiFixture(t);
  fs.mkdirSync(path.join(wiki, 'archive'));
  fs.writeFileSync(path.join(root, 'NOTICE.md'), 'Notice');
  fs.writeFileSync(path.join(wiki, 'archive/README.md'), '# Archive');
  fs.writeFileSync(path.join(wiki, 'archive/page.md'), [
    '# Page', '[home](../README.md#start)', '[local](README.md#archive)', '[outside](../../../NOTICE.md)',
  ].join('\n'));
  assert.match(run('convert-docs.js', ['--root']), /done\. pages: 2/);
  const page = fs.readFileSync(path.join(wiki, 'archive/page.html'), 'utf8');
  assert.ok(page.includes('[home](../../../index.html#start)'));
  assert.ok(page.includes('[local](../archive/README.html#archive)'));
  assert.ok(page.includes('[outside](../../../NOTICE.md)'));
  assert.doesNotMatch(page, /theme-icon-light/);
  fs.writeFileSync(path.join(wiki, 'home.md'), '# Start\n[self](README.md)\n[page](archive/page.md)');
  assert.match(run('convert-docs.js', ['--root']), /done\. pages: 3/);
  assert.ok(fs.readFileSync(path.join(root, 'index.html'), 'utf8').includes('[self](index.html)'));
  run('docs-index.js');
  assert.match(run('docs-check.js'), /搜索目标 9 个/);
  const index = path.join(wiki, 'assets/data/search-index.js');
  fs.writeFileSync(index, fs.readFileSync(index, 'utf8').replace('"home": true', '"home": false'));
  assert.match(run('docs-check.js', [], 1), /搜索目标错误/);
});

test('中文同页和跨页锚点按渲染后的 ID 校验，仍能识别不存在的目标', t => {
  const { wiki, run } = wikiFixture(t);
  const home = path.join(wiki, 'home.md');
  fs.writeFileSync(path.join(wiki, 'page.md'), '# 文章\n\n## 保存图片');
  fs.writeFileSync(home, '# 首页\n\n[本页](#目录) [跨页](page.md#保存图片)\n\n## 目录');
  run('convert-docs.js', ['--root']);
  run('docs-index.js');
  run('docs-check.js');
  fs.appendFileSync(home, '\n\n[缺失](#其他目录) [缺失](page.md#不存在)\n');
  run('convert-docs.js', ['--root']);
  run('docs-index.js');
  const errors = run('docs-check.js', [], 1);
  assert.match(errors, /同页锚点缺失/);
  assert.match(errors, /跨页锚点缺失/);
  assert.match(errors, /2 errors/);
});

// 仅提供离线脚本用到的元素、事件和对话框接口，不依赖浏览器或外部 npm 包。
function runtime() {
  class Element {
    constructor(tag) {
      this.tagName = tag.toUpperCase();
      this.children = [];
      this.style = { setProperty() {} };
      this.attrs = new Map();
      this.events = {};
      const classes = new Set();
      this.classList = {
        add: c => classes.add(c), remove: c => classes.delete(c), contains: c => classes.has(c),
        toggle: (c, state) => state ? classes.add(c) : classes.delete(c),
      };
    }
    set innerHTML(html) { this.html = html; this.children = []; }
    getAttribute(key) { return this.attrs.get(key); }
    setAttribute(key, value) { this.attrs.set(key, value); }
    addEventListener(type, listener) { this.events[type] = listener; }
    key(key, options = {}) { this.events.keydown({ key, target: this, preventDefault() {}, ...options }); }
    typeText(value) { this.value = value; this.events.input(); }
    click() { return this.events.click(); }
    focus() {}
    blur() {}
    showModal() { this.open = true; }
    close() { this.open = false; }
    getBoundingClientRect() { return { left: 0, width: 100 }; }
    appendChild(child) { this.children.push(child); child.parentElement = this; }
    remove() { this.parentElement.children.splice(this.parentElement.children.indexOf(this), 1); }
    select() {}
    querySelector(selector) { return this.children.find(el => el.tagName === selector.toUpperCase()); }
    querySelectorAll(selector) {
      assert.equal(selector, 'a, .cmd-item');
      return this.children.filter(el => el.tagName === 'A' || el.className === 'cmd-item');
    }
  }
  const input = new Element('input'), panel = new Element('div');
  const cmd = new Element('input'), list = new Element('div'), dialog = new Element('dialog');
  const theme = new Element('button');
  const article = new Element('article'), pre = new Element('pre');
  article.querySelectorAll = selector => selector === 'pre' ? [pre] : [];
  pre.appendChild(Object.assign(new Element('code'), { textContent: 'example' }));
  panel.hidden = true;
  const nodes = {
    'meta[name="wiki-base"]': { getAttribute: () => '..' },
    'meta[name="repo-root"]': { getAttribute: () => '../../..' },
    '#wiki-rendered': article,
    '#wiki-search-input': input, '#search-results': panel, '#theme-toggle': theme,
    '#cmd-input': cmd, '#cmd-results': list, '#cmd-palette': dialog,
  };
  const document = Object.assign(new Element('document'), {
    documentElement: new Element('html'), body: new Element('body'),
    createElement: tag => new Element(tag), querySelector: selector => nodes[selector],
  });
  const window = {
    document, navigator: {}, WikiCommon: require('../../docs/agent_handoff/assets/wiki-common'),
    addEventListener() {}, scrollTo: p => { window.top = p.top; },
  };
  vm.runInNewContext(fs.readFileSync(path.join(WIKI, 'assets/app.js'), 'utf8'), {
    document, window, navigator: window.navigator, setTimeout() {}, clearTimeout() {}, requestAnimationFrame() {},
  });
  return { input, panel, cmd, list, dialog, theme, window, copy: pre.querySelector('button'),
    open: () => document.key('k', { ctrlKey: true }) };
}

test('筛选后的点击与回车执行同一动作，重新筛选和打开均清除旧选择，帮助保持可见', () => {
  const { cmd, list, dialog, theme, window, open } = runtime();
  const first = () => list.querySelectorAll('a, .cmd-item')[0];
  open();
  cmd.key('ArrowDown');
  cmd.typeText('返回顶部');
  cmd.key('Enter');
  assert.ok(dialog.open);
  cmd.key('ArrowDown');
  cmd.key('Enter', { isComposing: true });
  assert.ok(dialog.open);
  cmd.key('Enter');
  assert.equal(window.top, 0);
  assert.equal(dialog.open, false);
  open();
  cmd.key('Enter');
  assert.ok(dialog.open);
  assert.equal(theme.getAttribute('data-mode'), 'auto');
  cmd.typeText('快捷键帮助');
  first().click();
  assert.ok(dialog.open);
  assert.match(list.html, /cmd-help/);
});

test('两个搜索入口都保留模糊局部命中，分别限制 20 与 12 项，空结果可以关闭', () => {
  const { input, panel, cmd, list, window, open } = runtime();
  window.WIKI_SEARCH_INDEX = Array.from({ length: 25 }, (_, i) => ({
    path: i + '.html', title: i === 24 ? '设置' : '设备', headings: [], text: '',
  }));
  input.typeText('设置');
  assert.equal(panel.hidden, false);
  assert.equal(panel.children.length, 20);
  assert.equal(panel.children[0].href, '../24.html');
  open();
  cmd.typeText('设置');
  const links = list.children.filter(el => el.tagName === 'A');
  assert.deepEqual(links.map(a => a.href), panel.children.slice(0, 12).map(a => a.href));
  input.typeText('xyz');
  assert.equal(panel.children[0].className, 'sr-empty');
  input.key('Escape');
  assert.equal(panel.hidden, true);
  window.WIKI_SEARCH_INDEX = [{ home: true, path: 'index.html', title: '首页', headings: [], text: '' }];
  input.typeText('首页');
  cmd.typeText('首页');
  assert.equal(panel.children[0].href, '../../../index.html');
  assert.equal(list.querySelector('a').href, '../../../index.html');
});

test('本地存储不可用时主题模式依然依次切换', () => {
  const { theme } = runtime();
  for (const mode of ['light', 'dark', 'auto']) {
    theme.click();
    assert.equal(theme.getAttribute('data-mode'), mode);
  }
});

test('剪贴板 API 被拒绝或缺失时，复制提示反映实际结果并移除临时文本框', async () => {
  const { window, copy } = runtime();
  const { document } = window;
  window.navigator.clipboard = { writeText: async () => { throw Error('denied'); } };
  document.execCommand = () => true;
  await copy.click();
  assert.equal(copy.classList.contains('copied'), true);
  for (const fallback of [() => false, () => { throw Error('denied'); }]) {
    document.execCommand = fallback;
    await copy.click();
    assert.equal(copy.html, '复制失败');
    assert.equal(copy.classList.contains('copied'), false);
    assert.equal(document.body.querySelector('textarea'), undefined);
    delete window.navigator.clipboard;
  }
});
