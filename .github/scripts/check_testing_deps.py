#!/usr/bin/env python3
"""检查 ScribeCoreTesting 只被测试代码使用（AGENTS.md 第 1 节第 11 条）。

规则：
1. Package.swift：只有 `.testTarget(...)` 的 dependencies 可以引用 ScribeCoreTesting；
   `.target` / `.executableTarget` / `.macro` / `.plugin` 引用时报错。
   例外：ScribeCore 包内定义 ScribeCoreTesting 本身的 `.target(name: "ScribeCoreTesting", ...)`
   以及 `.library(name: "ScribeCoreTesting", ...)` product。
2. Swift 源码：`import ScribeCoreTesting` 只允许出现在
   - 任意 `Tests/` 目录下；
   - `Packages/ScribeCore/Sources/ScribeCoreTesting/` 本身；
   - App 的 Preview 专用文件：位于 `Preview Content/` 目录，或文件名以 `Previews.swift` 结尾，
     且 import 被 `#if DEBUG` 包裹（发布构建不会编译进去）。

用法：
    python3 .github/scripts/check_testing_deps.py [repo_root]
    python3 .github/scripts/check_testing_deps.py --self-test
退出码：0 通过，1 发现违规。
"""
from __future__ import annotations

import re
import sys
from pathlib import Path

MODULE = "ScribeCoreTesting"
SKIP_DIRS = {".build", ".swiftpm", ".git", "DerivedData", "node_modules"}
TARGET_RE = re.compile(r"\.(testTarget|target|executableTarget|macro|plugin|library)\s*\(")


def _target_blocks(text: str):
    """依次返回 (kind, block_text, start_line)。按括号配对截取每个 target/product 调用。"""
    for m in TARGET_RE.finditer(text):
        kind = m.group(1)
        i = m.end()  # 位于 '(' 之后
        depth = 1
        in_str = False
        while i < len(text) and depth:
            c = text[i]
            if in_str:
                if c == "\\":
                    i += 1
                elif c == '"':
                    in_str = False
            elif c == '"':
                in_str = True
            elif c == "(":
                depth += 1
            elif c == ")":
                depth -= 1
            i += 1
        yield kind, text[m.start():i], text.count("\n", 0, m.start()) + 1


def check_package_text(text: str, label: str) -> list[str]:
    errors = []
    for kind, block, line in _target_blocks(text):
        if MODULE not in block or kind == "testTarget":
            continue
        name = re.search(r'name\s*:\s*"([^"]+)"', block)
        name = name.group(1) if name else "?"
        if name == MODULE and kind in ("target", "library"):
            continue  # ScribeCoreTesting 自身的定义
        errors.append(f"{label}:{line}: .{kind}(name: \"{name}\") 不得依赖 {MODULE}（只允许 .testTarget）")
    return errors


def _strip_comments(text: str) -> str:
    text = re.sub(r"/\*.*?\*/", "", text, flags=re.S)
    return re.sub(r"//[^\n]*", "", text)


def _is_preview_file(rel: str) -> bool:
    return "/Preview Content/" in f"/{rel}" or rel.endswith("Previews.swift")


def check_swift_text(text: str, rel: str) -> list[str]:
    code = _strip_comments(text)
    if not re.search(rf"^\s*(@testable\s+)?import\s+{MODULE}\b", code, re.M):
        return []
    parts = Path(rel).parts
    if "Tests" in parts or rel.startswith(f"Packages/ScribeCore/Sources/{MODULE}/"):
        return []
    if _is_preview_file(rel):
        # 要求 import 位于 #if DEBUG ... #endif 内
        depth_debug = 0
        stack: list[bool] = []
        for ln in code.splitlines():
            s = ln.strip()
            if s.startswith("#if"):
                stack.append(bool(re.match(r"#if\s+DEBUG\b", s)))
            elif s.startswith("#endif") and stack:
                stack.pop()
            elif re.match(rf"(@testable\s+)?import\s+{MODULE}\b", s):
                if not any(stack):
                    return [f"{rel}: Preview 文件中的 import {MODULE} 必须放在 #if DEBUG 内"]
        _ = depth_debug
        return []
    return [f"{rel}: 生产代码不得 import {MODULE}（只允许 Tests/ 目录或 #if DEBUG 的 Preview 文件）"]


def scan(root: Path) -> list[str]:
    errors: list[str] = []
    for p in sorted(root.rglob("*")):
        if any(part in SKIP_DIRS for part in p.parts) or not p.is_file():
            continue
        rel = p.relative_to(root).as_posix()
        if p.name == "Package.swift" or re.fullmatch(r"Package@swift-[\d.]+\.swift", p.name):
            errors += check_package_text(p.read_text(encoding="utf-8"), rel)
        elif p.suffix == ".swift":
            errors += check_swift_text(p.read_text(encoding="utf-8"), rel)
    return errors


def self_test() -> int:
    ok_pkg = '''
    products: [.library(name: "ScribeCoreTesting", targets: ["ScribeCoreTesting"])],
    targets: [
        .target(name: "ScribeCoreTesting", dependencies: ["ScribeCore"]),
        .testTarget(name: "XTests", dependencies: ["X", .product(name: "ScribeCoreTesting", package: "ScribeCore")]),
    ]'''
    bad_pkg = '''
    targets: [
        .target(name: "X", dependencies: [.product(name: "ScribeCoreTesting", package: "ScribeCore")]),
        .executableTarget(name: "Demo", dependencies: ["ScribeCoreTesting"]),
    ]'''
    cases = [
        (check_package_text(ok_pkg, "ok"), 0),
        (check_package_text(bad_pkg, "bad"), 2),
        (check_swift_text("import ScribeCoreTesting\n", "Packages/ScribeASR/Tests/ScribeASRTests/A.swift"), 0),
        (check_swift_text("import ScribeCoreTesting\n", "Packages/ScribeASR/Sources/ScribeASR/A.swift"), 1),
        (check_swift_text("// import ScribeCoreTesting\n", "App/Sources/A.swift"), 0),
        (check_swift_text("#if DEBUG\nimport ScribeCoreTesting\n#endif\n", "App/Scribe/MenuPreviews.swift"), 0),
        (check_swift_text("import ScribeCoreTesting\n", "App/Scribe/MenuPreviews.swift"), 1),
        (check_swift_text("import ScribeCoreTesting\n", "App/Scribe/MenuView.swift"), 1),
    ]
    failed = [i for i, (errs, want) in enumerate(cases) if len(errs) != want]
    for i in failed:
        print(f"self-test case {i} failed: {cases[i][0]}")
    print("self-test passed" if not failed else "self-test FAILED")
    return 1 if failed else 0


def main(argv: list[str]) -> int:
    if "--self-test" in argv:
        return self_test()
    root = Path(argv[1]) if len(argv) > 1 else Path.cwd()
    errors = scan(root)
    for e in errors:
        print(f"::error::{e}")
    print(f"{MODULE} 依赖检查：{'通过' if not errors else f'{len(errors)} 处违规'}")
    return 1 if errors else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
