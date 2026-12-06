#!/usr/bin/env node
// 保守 JS 压缩（minify.sh 的 js 分支后端）
//
// 做的事（且只做这些）：
//   1. 删块注释 /* ... */（替换为单空格，防 a/**/b 粘连成 ab）
//   2. 删行注释 // ...（整行注释连行删；行尾注释留下的尾随空白由 3 清理）
//   3. 代码区去行尾空白、折叠连续空行
// 字符串 / 模板字面量（含 ${} 任意嵌套）/ 正则字面量逐字节保留。
//
// 模板字面量支持任意层级 `${...}` 嵌套，无状态正则无法正确配对反引号，
// 必须通过栈式词法分析区分代码区与字面量区，确保空白与注释清理只作用于代码区。
//
// 正则 vs 除法判定：标准启发式 —— 前一个有效 token 是标识符/数字/)/]/字面量
// 结尾时 `/` 是除法，否则（运算符、(、[、{、,、;、:、return 等关键字后）是
// 正则起点。字符类 [...] 内的 / 不终结正则。
'use strict';

const fs = require('fs');
const src = fs.readFileSync(process.argv[2], 'utf8');
const n = src.length;

// 输出分段：codeChunks 合并清理后推入 out，literal 直接切片保留
const out = [];
const codeChunks = [];
let codeStart = 0;

function flushCode(end) {
  if (end > codeStart) codeChunks.push(src.slice(codeStart, end));
  if (codeChunks.length) {
    out.push(codeChunks.join('').replace(/[ \t]+\n/g, '\n').replace(/\n{2,}/g, '\n'));
    codeChunks.length = 0;
  }
  codeStart = end;
}

function pushLit(text) {
  out.push(text);
  // 字面量结束后 `/` 一律按除法处理（"a"/2、`x`.length/2、/re/.source/2）
  setSig(')'); lastWord = ''; prevIdent = false;
}

// 这些关键字后面的 `/` 是正则而非除法（return /re/.test(x) 等）
const KW_BEFORE_REGEX = new Set([
  'return', 'typeof', 'instanceof', 'in', 'of', 'new', 'delete', 'void',
  'throw', 'case', 'do', 'else', 'yield', 'await',
]);

let lastSig = '';     // 代码区最后一个非空白字符
let prevSig = '';     // 倒数第二个（识别后缀 ++/--）
let lastWord = '';    // 最后一个完整标识符/关键字
let prevIdent = false;
let wordIsProp = false; // lastWord 前面是 `.`（属性名，不是关键字：x.return / 2 是除法）

function regexAllowed() {
  if (lastSig === '') return true;
  if (/[A-Za-z0-9_$]/.test(lastSig)) return !wordIsProp && KW_BEFORE_REGEX.has(lastWord);
  if (lastSig === ')' || lastSig === ']') return false;
  // 后缀 ++/-- 之后必是除法（前缀 ++ 后不可能跟正则，无歧义）
  if ((lastSig === '+' && prevSig === '+') || (lastSig === '-' && prevSig === '-')) return false;
  return true;
}
function setSig(c) { prevSig = lastSig; lastSig = c; }

// 模板字面量栈：每层 = 一个未闭合的反引号；inExpr 表示当前在它的 ${} 里，
// brace 是 ${} 内部的普通大括号深度（对象字面量等）
const tplStack = [];
let mode = 'code';    // 'code' | 'tpl'
let litStart = 0;     // tpl 模式下当前模板片段起点

let i = 0;
while (i < n) {
  const c = src[i];
  const d = i + 1 < n ? src[i + 1] : '';

  if (mode === 'tpl') {
    if (c === '\\') { i += 2; continue; }
    if (c === '`') {
      i++;
      tplStack.pop();
      pushLit(src.slice(litStart, i));
      mode = 'code';
      codeStart = i;
      continue;
    }
    if (c === '$' && d === '{') {
      i += 2;
      pushLit(src.slice(litStart, i));
      tplStack[tplStack.length - 1].inExpr = true;
      // ${ 后可直接跟正则（罕见但合法）
      setSig('('); lastWord = ''; prevIdent = false;
      mode = 'code';
      codeStart = i;
      continue;
    }
    i++;
    continue;
  }

  // ===== code 模式 =====

  if (c === '/' && d === '/') {           // 行注释：删到行尾（换行保留）
    if (i > codeStart) codeChunks.push(src.slice(codeStart, i));
    while (i < n && src[i] !== '\n') i++;
    codeStart = i;
    continue;
  }
  if (c === '/' && d === '*') {           // 块注释 → 单空格
    if (i > codeStart) codeChunks.push(src.slice(codeStart, i));
    const end = src.indexOf('*/', i + 2);
    i = end === -1 ? n : end + 2;
    codeChunks.push(' ');
    codeStart = i;
    continue;
  }

  if (c === '"' || c === "'") {           // 字符串字面量
    flushCode(i);
    let j = i + 1;
    while (j < n) {
      if (src[j] === '\\') { j += 2; continue; }
      if (src[j] === c) { j++; break; }
      j++;
    }
    pushLit(src.slice(i, j));
    i = j;
    codeStart = i;
    continue;
  }

  if (c === '`') {                        // 模板字面量开始（可能嵌套在 ${} 内）
    flushCode(i);
    tplStack.push({ inExpr: false, brace: 0 });
    litStart = i;
    i++;
    mode = 'tpl';
    continue;
  }

  if (c === '/' && regexAllowed()) {      // 正则字面量
    flushCode(i);
    let j = i + 1, inClass = false;
    while (j < n) {
      const ch = src[j];
      if (ch === '\\') { j += 2; continue; }
      if (ch === '\n') break;             // 未终结 — 交给 node --check 报错
      if (inClass) { if (ch === ']') inClass = false; }
      else if (ch === '[') inClass = true;
      else if (ch === '/') { j++; break; }
      j++;
    }
    while (j < n && /[a-z]/i.test(src[j])) j++;   // flags
    pushLit(src.slice(i, j));
    i = j;
    codeStart = i;
    continue;
  }

  const top = tplStack.length ? tplStack[tplStack.length - 1] : null;
  if (c === '{') {
    if (top && top.inExpr) top.brace++;
    setSig(c); lastWord = ''; prevIdent = false;
    i++;
    continue;
  }
  if (c === '}') {
    if (top && top.inExpr) {
      if (top.brace === 0) {              // 关闭 ${} → 回到模板文本
        flushCode(i);
        top.inExpr = false;
        litStart = i;
        i++;
        mode = 'tpl';
        continue;
      }
      top.brace--;
    }
    setSig(c); lastWord = ''; prevIdent = false;
    i++;
    continue;
  }

  if (/[A-Za-z0-9_$]/.test(c)) {
    if (!prevIdent) wordIsProp = lastSig === '.';
    lastWord = prevIdent ? lastWord + c : c;
    prevIdent = true; setSig(c);
    i++;
    continue;
  }
  if (/\s/.test(c)) {
    prevIdent = false;
    i++;
    continue;
  }
  prevIdent = false; setSig(c);
  i++;
}
if (mode === 'code') flushCode(n);

process.stdout.write(out.join('').replace(/^\s+/, ''));
