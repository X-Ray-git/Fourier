'use strict';

const fs = require('fs');
const path = require('path');

const ROOT = path.resolve(__dirname, '..');
const WIKI = path.join(ROOT, 'docs', 'agent_handoff');
const HOME = path.join(ROOT, 'index.html');

function wikiFiles(extension) {
  const files = [];
  function walk(dir) {
    for (const entry of fs.readdirSync(dir, { withFileTypes: true })) {
      if (entry.name === 'assets') continue;
      const file = path.join(dir, entry.name);
      if (entry.isDirectory()) walk(file);
      else if (entry.name.toLowerCase().endsWith(extension)) files.push(file);
    }
  }
  if (fs.existsSync(WIKI)) walk(WIKI);
  return files.sort();
}

// 索引生成与检查必须使用相同的摘要顺序，仓库根首页排在最后。
function wikiPages() {
  const files = wikiFiles('.html');
  if (fs.existsSync(HOME)) files.push(HOME);
  return files;
}

module.exports = { ROOT, WIKI, HOME, wikiFiles, wikiPages };
