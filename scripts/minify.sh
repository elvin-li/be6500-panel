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
ORIG_SIZE=$(( $(wc -c < "$SRC") ))

# 工具缺失或兜底分支：失败时删除半写产物并诚实退出
copy_fallback() {
  cp "$SRC" "$OUT" || { rm -f "$OUT"; echo "cp 失败: $SRC" >&2; exit 1; }
}

case "$EXT" in
  js)
    # 使用栈式词法分析器保留字符串、嵌套模板与正则字面量；缺失 node 时原样拷贝
    if command -v node >/dev/null 2>&1; then
      node "$(dirname "$0")/minify-js.js" "$SRC" > "$OUT" || { rm -f "$OUT"; echo "minify-js.js 失败: $SRC" >&2; exit 1; }
    else
      copy_fallback
    fi
    ;;

  css)
    # 使用 perl 去注释并压缩空白；缺失 perl 时原样拷贝，失败时清理半写产物并退出
    if command -v perl >/dev/null 2>&1; then
      perl -0777 -pe '
          s{/\*.*?\*/}{}gs;
          s/\s+/ /g;
          s/\s*([{}:;,])\s*/$1/g;
          s/;\}/}/g;
      ' "$SRC" > "$OUT" || { rm -f "$OUT"; echo "perl minify 失败: $SRC" >&2; exit 1; }
    else
      copy_fallback
    fi
    ;;

  html)
    # 使用 perl 去注释并压缩空白；缺失 perl 时原样拷贝，失败时清理半写产物并退出
    if command -v perl >/dev/null 2>&1; then
      perl -0777 -pe '
          s{<!--.*?-->}{}gs;
          s/^\s+//gm;
          s/\n+/\n/g;
      ' "$SRC" > "$OUT" || { rm -f "$OUT"; echo "perl minify 失败: $SRC" >&2; exit 1; }
    else
      copy_fallback
    fi
    ;;

  *)
    copy_fallback
    ;;
esac

NEW_SIZE=$(( $(wc -c < "$OUT") ))
SAVED=$((ORIG_SIZE - NEW_SIZE))
[ "$ORIG_SIZE" -gt 0 ] && PCT=$((SAVED * 100 / ORIG_SIZE)) || PCT=0
printf "  %s: %d → %d bytes (-%d%%)\n" "${SRC##*/}" "$ORIG_SIZE" "$NEW_SIZE" "$PCT"
