"""清理文件里残留的 git 冲突标记。

合并之后如果只检查编译，冲突标记可能被漏掉——HTML 里留着
`<<<<<<< HEAD` 这类文本不会让 Dart 编译失败，但会被原样发布到线上，
页面上直接显示出一堆 `<<<<<<<`。

这个脚本的做法是保守的：只处理「两边内容完全相同」的冲突块，
遇到两边真的不同就报错停下，交给人看，不替人做决定。
"""

from __future__ import annotations

import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent

# 只看源码与文档，跳过构建产物
SKIP_DIRS = {"build", ".dart_tool", ".git", "dist", "node_modules"}
SUFFIXES = {".md", ".dart", ".yaml", ".yml", ".py", ".ps1", ".html", ".json", ".xml"}

# 一个完整的冲突块：<<<<<<< ... ======= ... >>>>>>> ...
BLOCK = re.compile(
    r"^<{7}[^\n]*\n(.*?)^={7}\n(.*?)^>{7}[^\n]*\n",
    re.MULTILINE | re.DOTALL,
)


def iter_files() -> list[Path]:
    out: list[Path] = []
    for path in ROOT.rglob("*"):
        if not path.is_file() or path.suffix not in SUFFIXES:
            continue
        if any(part in SKIP_DIRS for part in path.parts):
            continue
        # 这个脚本自己就含冲突标记的字面量，别扫描自己
        if path.resolve() == Path(__file__).resolve():
            continue
        out.append(path)
    return out


def main(argv: list[str]) -> int:
    check_only = "--check" in argv
    cleaned = 0
    unresolved: list[str] = []

    for path in iter_files():
        try:
            text = path.read_text(encoding="utf-8")
        except UnicodeDecodeError:
            continue
        if "<<<<<<<" not in text:
            continue

        def repl(match: re.Match[str]) -> str:
            ours, theirs = match.group(1), match.group(2)
            if ours.strip() == theirs.strip():
                # 两边一样：留哪边都行，这就是安全的自动合并
                return ours
            raise ValueError("两边内容不同")

        try:
            new_text = BLOCK.sub(repl, text)
        except ValueError:
            unresolved.append(str(path.relative_to(ROOT)))
            continue

        # 还有残留的标记说明有非标准形态，也报出来
        if "<<<<<<<" in new_text or ">>>>>>>" in new_text:
            unresolved.append(str(path.relative_to(ROOT)))
            continue

        if check_only:
            cleaned += 1
            print(f"待清理 {path.relative_to(ROOT)}")
            continue

        path.write_text(new_text, encoding="utf-8")
        cleaned += 1
        print(f"已清理 {path.relative_to(ROOT)}")

    if unresolved:
        print("\n需要人工处理（两边内容不同）：", file=sys.stderr)
        for name in unresolved:
            print(f"  {name}", file=sys.stderr)
        return 1

    print(f"\n{'待清理' if check_only else '已清理'} {cleaned} 个文件")
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv))
