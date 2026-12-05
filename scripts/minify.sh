#!/bin/sh
# 简单稳健的前端压缩工具
# 用法: ./minify.sh <src.js|src.css|src.html> <out>
# - JS: 去除 //... 行注释（保留 URL 内）+ /* ... */ 块注释 + 行尾空白
# - CSS: 去注释 + 压空白
# - HTML: 去 HTML 注释 + 去行首/行尾空白
#
# 故意保守：不重命名变量，不省略分号 — 避免破坏运行时

SRC="$1"
OUT="$2"
[ -z "$SRC" ] || [ -z "$OUT" ] && { echo "用法: $0 <src> <out>"; exit 1; }
[ ! -f "$SRC" ] && { echo "源文件不存在: $SRC"; exit 1; }

EXT="${SRC##*.}"
ORIG_SIZE=$(wc -c < "$SRC" | tr -d ' ')

case "$EXT" in
  js)
    # R114: perl 无状态正则对嵌套模板字面量必然错位（app.js 实测 66 处
    # `...${x ? `a` : `b`}...` 嵌套，backtick 配对从第一处起就串位）——
    # acorn AST 比对实测 20 个模板字面量的内容被"空行折叠/行尾空白清理"
    # 蚀进了字符串值；行首 // 删行规则同理是潜雷。node --check 只查语法，
    # 查不出字符串内容损伤。改用 minify-js.js 栈式词法分析器：字符串/
    # 模板（含 ${} 任意嵌套）/正则逐字节保留，注释与空白清理只作用于代码区；
    # 已用 acorn 对 app.js 全量字面量 + AST 结构比对全等验证。
    # node 缺失时不再冒险 — 原样拷贝（LAN 面板 +21KB 无感，正确性优先）。
    if command -v node >/dev/null 2>&1; then
      node "$(dirname "$0")/minify-js.js" "$SRC" > "$OUT" || { echo "minify-js.js 失败: $SRC" >&2; exit 1; }
    else
      # R227: 兜底 cp 的退出码与工具路径同权看待 — ENOSPC 半写时 cp 留下截断
      # 产物且退 1，本脚本原来照走统计 exit 0（沙箱复现："28134 → 0 bytes
      # (-100%)" 全绿）；而 node 缺失时 deploy 的 node --check 复检门恰好也
      # 一并缺席，截断 app.js 一路打包上路由器。失败删残件诚实退出
      #（deploy set -e 就地中止），与 R226 工具失败分支同款语义。
      cp "$SRC" "$OUT" || { rm -f "$OUT"; echo "cp 失败: $SRC" >&2; exit 1; }
    fi
    ;;

  css)
    # CSS: 去 /* ... */ 注释、压缩空白
    # R226: perl 退出码原来无人看、也没有 perl 缺失兜底（js 分支两者都有）——
    # perl 不在 PATH 时 `> "$OUT"` 已由 shell 先建好 0 字节产物、127 被后续
    # wc 覆盖，本脚本照打统计 exit 0；deploy.sh 的 set -e 拦不到（node --check
    # 只查 app.js，第 7 步 curl / 只看 200），空 style.css/index.html 一路
    # 打包上路由器，面板白屏却打「✅ 部署完成」。perl 在但半途失败（ENOSPC）
    # 留半截产物同路径（沙箱两式复现：0 字节 -100% / 半截 exit 0）。
    # 与 js 分支同款语义：工具缺失 → 原样拷贝（正确性优先），工具失败 →
    # 删残件诚实退出（deploy set -e 就地中止）。
    if command -v perl >/dev/null 2>&1; then
      perl -0777 -pe '
          s{/\*.*?\*/}{}gs;
          s/\s+/ /g;
          s/\s*([{}:;,])\s*/$1/g;
          s/;\}/}/g;
      ' "$SRC" > "$OUT" || { rm -f "$OUT"; echo "perl minify 失败: $SRC" >&2; exit 1; }
    else
      # R227: 同 js 分支 — 兜底 cp 半写截断不再假成功
      cp "$SRC" "$OUT" || { rm -f "$OUT"; echo "cp 失败: $SRC" >&2; exit 1; }
    fi
    ;;

  html)
    # HTML: 去 <!-- ... --> 注释，压缩空白
    # R226: 同 css 分支 — perl 缺失原样拷贝 / 失败删残件退出
    if command -v perl >/dev/null 2>&1; then
      perl -0777 -pe '
          s{<!--.*?-->}{}gs;
          s/^\s+//gm;
          s/\n+/\n/g;
      ' "$SRC" > "$OUT" || { rm -f "$OUT"; echo "perl minify 失败: $SRC" >&2; exit 1; }
    else
      # R227: 同 js 分支 — 兜底 cp 半写截断不再假成功
      cp "$SRC" "$OUT" || { rm -f "$OUT"; echo "cp 失败: $SRC" >&2; exit 1; }
    fi
    ;;

  *)
    # 其他：原样复制（R227: 同款退出码守卫）
    cp "$SRC" "$OUT" || { rm -f "$OUT"; echo "cp 失败: $SRC" >&2; exit 1; }
    ;;
esac

NEW_SIZE=$(wc -c < "$OUT" | tr -d ' ')
SAVED=$((ORIG_SIZE - NEW_SIZE))
PCT=$((SAVED * 100 / ORIG_SIZE))
printf "  %s: %d → %d bytes (-%d%%)\n" "$(basename "$SRC")" "$ORIG_SIZE" "$NEW_SIZE" "$PCT"
